/* =============================================================================
   File          : 13_view_payer_mix.sql
   Author        : Trent Adams
   Created       : 2026-03-09
   Target        : SQL Server 2019+
   Purpose       : Payer-mix reporting view, grouped by canonical payer
                   (resolved through ref.PayerAlias). Used by the practice
                   leadership monthly review.

   Dependencies
   ------------
   * 02_create_x12_837_tables.sql
   * 04_create_x12_835_tables.sql
   * 09_reference_payer_master.sql

   Why a view, not a stored proc
   -----------------------------
   The dashboard tool slices by month, payer category, and billing-provider
   NPI. A view lets the BI layer add WHERE clauses without round-tripping
   through a procedural interface. Performance is acceptable because the
   underlying tables already carry the indexes added in 06_*.sql.

   Change log
   ----------
   2026-03-09  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
GO

CREATE OR ALTER VIEW rpt.v_PayerMix
AS
WITH ResolvedPayer AS
(
    /* Each Claim resolves to a canonical payer via ref.PayerAlias, falling
       back to the raw PayerId/PayerName captured on the claim when the
       alias is unknown. The COALESCE keeps the unknowns visible -- they
       are a signal that the payer master needs a new alias row. */
    SELECT
        c.ClaimId,
        c.BillingProviderNpi,
        c.SubmittedAtUtc,
        c.TotalChargeAmount,
        c.ClaimType,
        COALESCE(p.CanonicalPayerName, c.PayerName, '(Unknown payer)')   AS CanonicalPayerName,
        COALESCE(p.PayerCategory, 'Unmapped')                            AS PayerCategory
    FROM edi.Claim AS c
    LEFT JOIN [ref].PayerAlias AS pa ON pa.AliasPayerId = c.PayerId
    LEFT JOIN [ref].Payer      AS p  ON p.PayerKey = pa.PayerKey
),
PaidByClaim AS
(
    SELECT rc.ClaimId, SUM(rc.TotalPaymentAmount) AS TotalPaid
    FROM edi.RemittanceClaim AS rc
    WHERE rc.ClaimId IS NOT NULL
    GROUP BY rc.ClaimId
)
SELECT
    DATEFROMPARTS(YEAR(rp.SubmittedAtUtc), MONTH(rp.SubmittedAtUtc), 1)  AS MonthStart,
    rp.BillingProviderNpi,
    rp.CanonicalPayerName,
    rp.PayerCategory,
    rp.ClaimType,
    COUNT(*)                                                             AS ClaimCount,
    SUM(rp.TotalChargeAmount)                                            AS ChargedAmount,
    SUM(ISNULL(pbc.TotalPaid, 0))                                        AS PaidAmount,
    CASE WHEN SUM(rp.TotalChargeAmount) = 0 THEN NULL
         ELSE CAST(SUM(ISNULL(pbc.TotalPaid, 0)) / SUM(rp.TotalChargeAmount) AS DECIMAL(6,4))
    END                                                                  AS NetCollectionRatio
FROM ResolvedPayer AS rp
LEFT JOIN PaidByClaim AS pbc ON pbc.ClaimId = rp.ClaimId
GROUP BY
    DATEFROMPARTS(YEAR(rp.SubmittedAtUtc), MONTH(rp.SubmittedAtUtc), 1),
    rp.BillingProviderNpi,
    rp.CanonicalPayerName,
    rp.PayerCategory,
    rp.ClaimType;
GO

PRINT 'rpt.v_PayerMix installed.';
GO
