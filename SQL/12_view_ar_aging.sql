/* =============================================================================
   File          : 12_view_ar_aging.sql
   Author        : Trent Adams
   Created       : 2025-08-25
   Target        : SQL Server 2019+
   Purpose       : Accounts Receivable aging report. One row per submitted
                   claim that has not been fully resolved (paid in full or
                   denied terminally). Bucketed into the standard 0-30 / 31-60
                   / 61-90 / 91-120 / 121+ day buckets used by finance.

   Dependencies
   ------------
   * 02_create_x12_837_tables.sql
   * 04_create_x12_835_tables.sql
   * 09_reference_payer_master.sql      (optional; payer canonicalization)

   "Aging" definition
   ------------------
   AgeInDays = today - claim submission date. We considered using "today -
   date of service" but most payers will not adjudicate before submission,
   and from an A/R perspective the meaningful clock starts when we billed.

   A claim is considered "open" if either:
     (a) we have not received any 835 for it, OR
     (b) we received an 835 and the status is pending/secondary (CLP02 in
         ('19','20','21')), OR
     (c) the 835 reported a partial payment with non-PR balance due.
   Fully paid (status '1' with zero non-PR adjustment balance) and terminal
   denials (status '4' with no expected appeal) drop off automatically.

   Change log
   ----------
   2025-08-25  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
GO

CREATE OR ALTER VIEW rpt.v_ARAging
AS
WITH RemitSummary AS
(
    /* For each claim, the latest known adjudication state plus the sum of
       non-patient-responsibility adjustments. Aggregating in a CTE keeps
       the outer query single-pass over edi.Claim. */
    SELECT
        rc.ClaimId,
        MAX(rc.ClaimStatusCode)                       AS LastClaimStatusCode,
        MAX(ra.EffectivePaymentDate)                  AS LastPaymentDate,
        SUM(rc.TotalPaymentAmount)                    AS TotalPaid,
        SUM(CASE WHEN ca.AdjustmentGroupCode IN ('CO','PI','OA')
                 THEN ca.AdjustmentAmount ELSE 0 END) AS NonPRAdjustments
    FROM edi.RemittanceClaim AS rc
    INNER JOIN edi.RemittanceAdvice AS ra ON ra.RemittanceAdviceId = rc.RemittanceAdviceId
    LEFT JOIN  edi.ClaimAdjustment  AS ca ON ca.RemittanceClaimId = rc.RemittanceClaimId
    WHERE rc.ClaimId IS NOT NULL
    GROUP BY rc.ClaimId
),
ClaimsWithStatus AS
(
    SELECT
        c.ClaimId,
        c.PatientControlNumber,
        c.BillingProviderNpi,
        c.PayerId,
        c.PayerName,
        c.TotalChargeAmount,
        c.SubmittedAtUtc,
        DATEDIFF(DAY, c.SubmittedAtUtc, SYSUTCDATETIME())   AS AgeInDays,
        ISNULL(r.TotalPaid, 0)                              AS TotalPaid,
        ISNULL(r.NonPRAdjustments, 0)                       AS NonPRAdjustments,
        r.LastClaimStatusCode,
        r.LastPaymentDate,
        /* Outstanding = charged - paid - non-PR adjustments. PR is patient
           responsibility and belongs to a different aging bucket (statement
           aging, not insurance A/R). */
        c.TotalChargeAmount - ISNULL(r.TotalPaid, 0) - ISNULL(r.NonPRAdjustments, 0)
                                                            AS OutstandingAmount,
        CASE
            WHEN r.LastClaimStatusCode IS NULL THEN 'Submitted-NoRemit'
            WHEN r.LastClaimStatusCode IN ('19','20','21') THEN 'Pending'
            WHEN r.LastClaimStatusCode = '1' AND
                 (c.TotalChargeAmount - ISNULL(r.TotalPaid, 0) - ISNULL(r.NonPRAdjustments, 0)) <= 0.01
                THEN 'PaidInFull'
            WHEN r.LastClaimStatusCode = '4' THEN 'Denied'
            ELSE 'PartiallyPaid'
        END                                                 AS WorkflowStatus
    FROM edi.Claim AS c
    LEFT JOIN RemitSummary AS r ON r.ClaimId = c.ClaimId
)
SELECT
    ClaimId,
    PatientControlNumber,
    BillingProviderNpi,
    PayerId,
    PayerName,
    TotalChargeAmount,
    SubmittedAtUtc,
    AgeInDays,
    TotalPaid,
    NonPRAdjustments,
    OutstandingAmount,
    WorkflowStatus,
    CASE
        WHEN AgeInDays BETWEEN 0   AND 30  THEN '0-30'
        WHEN AgeInDays BETWEEN 31  AND 60  THEN '31-60'
        WHEN AgeInDays BETWEEN 61  AND 90  THEN '61-90'
        WHEN AgeInDays BETWEEN 91  AND 120 THEN '91-120'
        ELSE '121+'
    END AS AgingBucket
FROM ClaimsWithStatus
WHERE WorkflowStatus <> 'PaidInFull'
  AND OutstandingAmount > 0.01;
GO

PRINT 'rpt.v_ARAging installed.';
GO
