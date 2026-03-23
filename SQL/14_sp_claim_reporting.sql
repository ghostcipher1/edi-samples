/* =============================================================================
   File          : 14_sp_claim_reporting.sql
   Author        : Trent Adams
   Created       : 2026-03-23
   Target        : SQL Server 2019+
   Purpose       : Parameterized stored procedures that wrap the reporting
                   views in SQL/11-13 for callers (BI tool, scheduled email
                   exports, finance Excel pulls) that need a single typed
                   entry point rather than ad-hoc T-SQL.

   Dependencies
   ------------
   * 11_view_denial_analytics.sql
   * 12_view_ar_aging.sql
   * 13_view_payer_mix.sql

   Conventions
   -----------
   - All date parameters are inclusive on both ends.
   - All parameters have sensible defaults so an exploratory caller can
     `EXEC rpt.usp_ARAgingSummary` and get something useful back.
   - Result sets are stable in name, order, and type. Adding a column to
     any of these procs is a breaking change for downstream consumers and
     must be coordinated.

   Change log
   ----------
   2026-03-23  TA  Initial commit.
   ========================================================================= */

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* -----------------------------------------------------------------------------
   rpt.usp_ARAgingSummary
   -----------------------------------------------------------------------------
   Returns the standard 5-bucket aging summary by payer.

   @AsOfDate          Treats the snapshot as if "today" were this date.
                      Default = current UTC date.
   @PayerCategory     Optional filter on ref.Payer.PayerCategory.
                      Default = NULL (all categories).
   @BillingProviderNpi Optional filter on the rendering / billing provider.
                      Default = NULL (all providers).
----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_ARAgingSummary
    @AsOfDate            DATE        = NULL,
    @PayerCategory       VARCHAR(20) = NULL,
    @BillingProviderNpi  CHAR(10)    = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SET @AsOfDate = ISNULL(@AsOfDate, CAST(SYSUTCDATETIME() AS DATE));

    /* The view computes "now" from SYSUTCDATETIME(); we recompute the bucket
       here so the caller can request a historical snapshot. The view is
       still the source of truth for the WorkflowStatus / outstanding math. */
    ;WITH BucketAtAsOf AS
    (
        SELECT
            a.ClaimId,
            a.PayerId,
            a.PayerName,
            a.PayerName     AS CanonicalPayerName,           -- payer mix resolves canonicalization; see usp_PayerMix
            a.BillingProviderNpi,
            a.OutstandingAmount,
            DATEDIFF(DAY, a.SubmittedAtUtc, @AsOfDate)  AS AgeInDays,
            CASE
                WHEN DATEDIFF(DAY, a.SubmittedAtUtc, @AsOfDate) BETWEEN 0   AND 30  THEN '0-30'
                WHEN DATEDIFF(DAY, a.SubmittedAtUtc, @AsOfDate) BETWEEN 31  AND 60  THEN '31-60'
                WHEN DATEDIFF(DAY, a.SubmittedAtUtc, @AsOfDate) BETWEEN 61  AND 90  THEN '61-90'
                WHEN DATEDIFF(DAY, a.SubmittedAtUtc, @AsOfDate) BETWEEN 91  AND 120 THEN '91-120'
                ELSE '121+'
            END AS AgingBucket
        FROM rpt.v_ARAging AS a
        WHERE (@BillingProviderNpi IS NULL OR a.BillingProviderNpi = @BillingProviderNpi)
    )
    SELECT
        b.PayerName,
        b.AgingBucket,
        COUNT(*)                       AS ClaimCount,
        SUM(b.OutstandingAmount)       AS OutstandingDollars
    FROM BucketAtAsOf AS b
    LEFT JOIN [ref].PayerAlias AS pa ON pa.AliasPayerId = b.PayerId
    LEFT JOIN [ref].Payer      AS p  ON p.PayerKey = pa.PayerKey
    WHERE (@PayerCategory IS NULL OR p.PayerCategory = @PayerCategory)
    GROUP BY b.PayerName, b.AgingBucket
    ORDER BY b.PayerName,
             CASE b.AgingBucket
                  WHEN '0-30'   THEN 1
                  WHEN '31-60'  THEN 2
                  WHEN '61-90'  THEN 3
                  WHEN '91-120' THEN 4
                  ELSE 5 END;
END
GO


/* -----------------------------------------------------------------------------
   rpt.usp_DenialReport
   -----------------------------------------------------------------------------
   Returns denial detail or a top-reasons summary depending on @Mode.

   @StartDate / @EndDate     Inclusive payment-date window.
                             Default = trailing 30 days.
   @Mode                     'detail'  -> every denied line in the window
                             'summary' -> CARC ranking by dollars
   @PayerId                  Optional payer filter (matches PayerId on the
                             claim's EDI). NULL = all payers.
----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_DenialReport
    @StartDate DATE        = NULL,
    @EndDate   DATE        = NULL,
    @Mode      VARCHAR(8)  = 'summary',
    @PayerId   VARCHAR(50) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    SET @EndDate   = ISNULL(@EndDate,   CAST(SYSUTCDATETIME() AS DATE));
    SET @StartDate = ISNULL(@StartDate, DATEADD(DAY, -30, @EndDate));

    IF @Mode NOT IN ('detail','summary')
    BEGIN
        RAISERROR (N'@Mode must be ''detail'' or ''summary''.', 16, 1);
        RETURN 50201;
    END

    IF @Mode = 'detail'
    BEGIN
        SELECT
            d.EffectivePaymentDate,
            d.PayerName,
            d.PayerId,
            d.PatientControlNumber,
            d.PayerClaimControlNumber,
            d.LineNumber,
            d.AdjudicatedProcedureCode,
            d.LineCharge,
            d.LinePaid,
            d.AdjustmentGroupCode,
            d.AdjustmentReasonCode,
            d.AdjustmentReasonDescription,
            d.AdjustmentCategory,
            d.AdjustmentAmount,
            d.RemarkCode,
            d.RemarkDescription
        FROM rpt.v_DenialDetail AS d
        WHERE d.EffectivePaymentDate BETWEEN @StartDate AND @EndDate
          AND (@PayerId IS NULL OR d.PayerId = @PayerId)
        ORDER BY d.EffectivePaymentDate DESC, d.PayerName, d.PatientControlNumber, d.LineNumber;
        RETURN 0;
    END

    SELECT
        d.AdjustmentReasonCode,
        arc.Description,
        arc.AdjustmentCategory,
        COUNT(*)                            AS OccurrenceCount,
        SUM(d.AdjustmentAmount)             AS TotalDeniedDollars,
        SUM(d.AdjustmentAmount) / NULLIF(COUNT(*), 0)
                                            AS AverageDollarsPerOccurrence
    FROM rpt.v_DenialDetail AS d
    LEFT JOIN [ref].AdjustmentReasonCode AS arc
           ON arc.AdjustmentReasonCode = d.AdjustmentReasonCode
    WHERE d.EffectivePaymentDate BETWEEN @StartDate AND @EndDate
      AND (@PayerId IS NULL OR d.PayerId = @PayerId)
    GROUP BY d.AdjustmentReasonCode, arc.Description, arc.AdjustmentCategory
    ORDER BY SUM(d.AdjustmentAmount) DESC;
END
GO


/* -----------------------------------------------------------------------------
   rpt.usp_PayerMix
   -----------------------------------------------------------------------------
   Monthly payer-mix rollup for the requested date range.

   @StartMonth / @EndMonth   First-of-month dates, inclusive on both ends.
                             Default = trailing 12 full months.
----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE rpt.usp_PayerMix
    @StartMonth DATE = NULL,
    @EndMonth   DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @TodayMonth DATE = DATEFROMPARTS(YEAR(SYSUTCDATETIME()), MONTH(SYSUTCDATETIME()), 1);
    SET @EndMonth   = ISNULL(@EndMonth,   DATEADD(MONTH, -1,  @TodayMonth));
    SET @StartMonth = ISNULL(@StartMonth, DATEADD(MONTH, -12, @EndMonth));

    SELECT
        MonthStart,
        PayerCategory,
        CanonicalPayerName,
        ClaimType,
        SUM(ClaimCount)                            AS ClaimCount,
        SUM(ChargedAmount)                         AS ChargedAmount,
        SUM(PaidAmount)                            AS PaidAmount,
        CASE WHEN SUM(ChargedAmount) = 0 THEN NULL
             ELSE CAST(SUM(PaidAmount) / SUM(ChargedAmount) AS DECIMAL(6,4))
        END                                        AS NetCollectionRatio
    FROM rpt.v_PayerMix
    WHERE MonthStart BETWEEN @StartMonth AND @EndMonth
    GROUP BY MonthStart, PayerCategory, CanonicalPayerName, ClaimType
    ORDER BY MonthStart, PayerCategory, CanonicalPayerName;
END
GO

PRINT 'Reporting stored procedures installed.';
GO
