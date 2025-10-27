/* =============================================================================
   File          : 11_view_denial_analytics.sql
   Author        : Trent Adams
   Created       : 2025-10-27
   Target        : SQL Server 2019+
   Purpose       : Reporting views that turn the parsed 835 + CAS rows into
                   the denial dashboards consumed by the revenue-cycle team.

   Dependencies
   ------------
   * 02_create_x12_837_tables.sql
   * 04_create_x12_835_tables.sql
   * 10_reference_carc_rarc_codes.sql

   Views provided
   --------------
   * rpt.v_DenialDetail        Row per denied service line (or denied claim
                               with no line-level breakdown). Drill-down grain.
   * rpt.v_DenialRateByPayer   Monthly denial rate (count + $) by payer.
   * rpt.v_TopDenialReasons    CARC code ranking by dollars and counts in the
                               last 90 days. The "what's hurting us right now"
                               view.

   Note on the "denial" definition
   -------------------------------
   We deliberately treat patient-responsibility adjustments (Group=PR) as
   NOT denials. They reduce payment but are expected post-adjudication
   results, not workflow failures. A CO/PI/OA adjustment IS a denial-style
   adjustment for our purposes. CARC code 23 (other payer's adjudication)
   is also excluded; it represents a coordination event, not a denial.

   Change log
   ----------
   2025-10-27  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
GO

CREATE OR ALTER VIEW rpt.v_DenialDetail
AS
SELECT
    ra.RemittanceAdviceId,
    ra.PayerName,
    ra.PayerId,
    ra.EffectivePaymentDate,
    rc.RemittanceClaimId,
    rc.ClaimId,
    rc.PatientControlNumber,
    rc.PayerClaimControlNumber,
    rc.ClaimStatusCode,
    rc.TotalSubmittedCharge,
    rc.TotalPaymentAmount,
    rsl.RemittanceServiceLineId,
    rsl.LineNumber,
    rsl.AdjudicatedProcedureCode,
    rsl.SubmittedChargeAmount      AS LineCharge,
    rsl.PaidAmount                 AS LinePaid,
    ca.AdjustmentGroupCode,
    ca.AdjustmentReasonCode,
    arc.Description                AS AdjustmentReasonDescription,
    arc.AdjustmentCategory,
    ca.AdjustmentAmount,
    ca.RemarkCode,
    rrc.Description                AS RemarkDescription
FROM edi.ClaimAdjustment      AS ca
LEFT JOIN edi.RemittanceServiceLine AS rsl ON rsl.RemittanceServiceLineId = ca.RemittanceServiceLineId
INNER JOIN edi.RemittanceClaim AS rc
       ON rc.RemittanceClaimId = COALESCE(ca.RemittanceClaimId, rsl.RemittanceClaimId)
INNER JOIN edi.RemittanceAdvice AS ra ON ra.RemittanceAdviceId = rc.RemittanceAdviceId
LEFT JOIN  [ref].AdjustmentReasonCode AS arc ON arc.AdjustmentReasonCode = ca.AdjustmentReasonCode
LEFT JOIN  [ref].RemarkCode           AS rrc ON rrc.RemarkCode = ca.RemarkCode
WHERE ca.AdjustmentGroupCode IN ('CO','PI','OA')
  AND ca.AdjustmentReasonCode <> '23';
GO


CREATE OR ALTER VIEW rpt.v_DenialRateByPayer
AS
WITH ClaimsByMonth AS
(
    SELECT
        DATEFROMPARTS(YEAR(ra.EffectivePaymentDate), MONTH(ra.EffectivePaymentDate), 1) AS MonthStart,
        ra.PayerName,
        ra.PayerId,
        COUNT(DISTINCT rc.RemittanceClaimId)                                 AS ClaimsAdjudicated,
        SUM(rc.TotalSubmittedCharge)                                         AS TotalChargedAmount,
        SUM(CASE WHEN rc.ClaimStatusCode IN ('4','22','23')
                 THEN 1 ELSE 0 END)                                          AS ClaimsDenied,
        SUM(CASE WHEN rc.ClaimStatusCode IN ('4','22','23')
                 THEN rc.TotalSubmittedCharge ELSE 0 END)                    AS DeniedChargedAmount
    FROM edi.RemittanceAdvice AS ra
    INNER JOIN edi.RemittanceClaim AS rc ON rc.RemittanceAdviceId = ra.RemittanceAdviceId
    GROUP BY DATEFROMPARTS(YEAR(ra.EffectivePaymentDate), MONTH(ra.EffectivePaymentDate), 1),
             ra.PayerName, ra.PayerId
)
SELECT
    MonthStart,
    PayerName,
    PayerId,
    ClaimsAdjudicated,
    TotalChargedAmount,
    ClaimsDenied,
    DeniedChargedAmount,
    CASE WHEN ClaimsAdjudicated = 0 THEN NULL
         ELSE CAST(ClaimsDenied * 1.0 / ClaimsAdjudicated AS DECIMAL(6,4)) END  AS DenialRateClaims,
    CASE WHEN TotalChargedAmount = 0 THEN NULL
         ELSE CAST(DeniedChargedAmount / TotalChargedAmount AS DECIMAL(6,4)) END AS DenialRateDollars
FROM ClaimsByMonth;
GO


CREATE OR ALTER VIEW rpt.v_TopDenialReasons
AS
SELECT TOP (500)
    d.AdjustmentReasonCode,
    arc.Description,
    arc.AdjustmentCategory,
    COUNT(*)                       AS OccurrenceCount,
    SUM(d.AdjustmentAmount)        AS TotalDeniedDollars,
    SUM(d.AdjustmentAmount) /
        NULLIF(COUNT(*), 0)        AS AverageDollarsPerOccurrence
FROM rpt.v_DenialDetail AS d
LEFT JOIN [ref].AdjustmentReasonCode AS arc
       ON arc.AdjustmentReasonCode = d.AdjustmentReasonCode
WHERE d.EffectivePaymentDate >= DATEADD(DAY, -90, CAST(SYSUTCDATETIME() AS DATE))
GROUP BY d.AdjustmentReasonCode, arc.Description, arc.AdjustmentCategory
ORDER BY SUM(d.AdjustmentAmount) DESC;
GO

PRINT 'Denial analytics views installed.';
GO
