/* =============================================================================
   File          : 06_indexes_constraints.sql
   Author        : Trent Adams
   Created       : 2025-05-27
   Target        : SQL Server 2019+
   Purpose       : Performance-oriented additions: covering indexes, filtered
                   indexes, and statistics that became necessary after the
                   first six weeks of production traffic against the staging
                   tables created in scripts 01-04.

   Why a separate script
   ---------------------
   Indexes that "feel obvious" at design time are not always the indexes the
   workload actually wants. Splitting these out into 06_*.sql lets us iterate
   on them without rewriting 02_/04_ (and without the merge noise that adding
   indexes inline would cause).

   How to apply
   ------------
   This script is incremental. Every DDL is guarded by an existence check so
   it is safe to re-run after a refresh from a backup.

   Change log
   ----------
   2025-05-27  TA  Initial commit. Indexes added in response to slow A/R
                   aging and denial-rate queries.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* -----------------------------------------------------------------------------
   Covering index for the A/R aging view (SQL/12).
   Query pattern: filter by SubmittedAtUtc >= cutoff, project PayerId / total.
----------------------------------------------------------------------------- */
IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
     WHERE name = N'IX_Claim_Submitted_Payer_Covering'
       AND object_id = OBJECT_ID(N'edi.Claim')
)
BEGIN
    CREATE INDEX IX_Claim_Submitted_Payer_Covering
        ON edi.Claim (SubmittedAtUtc, PayerId)
        INCLUDE (TotalChargeAmount, ClaimType, BillingProviderNpi);
END
GO

/* -----------------------------------------------------------------------------
   Filtered index: only denied / pending CLP rows. The denial-analytics view
   touches < 15% of the table; a filtered index keeps it small and hot.
   Status codes per X12: 4=denied, 22=reversal of previous payment.
----------------------------------------------------------------------------- */
IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
     WHERE name = N'IX_RemittanceClaim_DeniedOnly'
       AND object_id = OBJECT_ID(N'edi.RemittanceClaim')
)
BEGIN
    CREATE INDEX IX_RemittanceClaim_DeniedOnly
        ON edi.RemittanceClaim (ClaimStatusCode, RemittanceAdviceId)
        INCLUDE (PayerClaimControlNumber, TotalSubmittedCharge, TotalPaymentAmount, ClaimId)
        WHERE ClaimStatusCode IN ('4','22','23');
END
GO

/* -----------------------------------------------------------------------------
   The CARC/RARC pair is the natural index for "show me denials by reason".
   A composite over (Group, Reason, Amount) lets us aggregate by reason
   without touching the table.
----------------------------------------------------------------------------- */
IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
     WHERE name = N'IX_ClaimAdjustment_GroupReason_Amount'
       AND object_id = OBJECT_ID(N'edi.ClaimAdjustment')
)
BEGIN
    CREATE INDEX IX_ClaimAdjustment_GroupReason_Amount
        ON edi.ClaimAdjustment (AdjustmentGroupCode, AdjustmentReasonCode)
        INCLUDE (AdjustmentAmount, RemarkCode);
END
GO

/* -----------------------------------------------------------------------------
   IngestionLog: we routinely query the latest N errors. A descending index
   on LoggedAtUtc + filtered on Error severity gives O(log N) lookups for
   the oncall dashboard.
----------------------------------------------------------------------------- */
IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
     WHERE name = N'IX_IngestionLog_Errors_RecentFirst'
       AND object_id = OBJECT_ID(N'edi.IngestionLog')
)
BEGIN
    CREATE INDEX IX_IngestionLog_Errors_RecentFirst
        ON edi.IngestionLog (LoggedAtUtc DESC)
        INCLUDE (LoadBatchId, Component, Message)
        WHERE Severity = 'Error';
END
GO

/* -----------------------------------------------------------------------------
   Cross-walk: payer-level matching of CLP07 -> Claim.PatientControlNumber.
   The loader's OUTER APPLY (see SQL/05) is the hot path; the existing
   IX_Claim_PatientControlNumber is non-covering for PayerId, which forced
   a key lookup. This filtered + composite index removes that lookup.
----------------------------------------------------------------------------- */
IF NOT EXISTS
(
    SELECT 1 FROM sys.indexes
     WHERE name = N'IX_Claim_PayerId_PatCtrl_SubmittedAt'
       AND object_id = OBJECT_ID(N'edi.Claim')
)
BEGIN
    CREATE INDEX IX_Claim_PayerId_PatCtrl_SubmittedAt
        ON edi.Claim (PayerId, PatientControlNumber, SubmittedAtUtc DESC)
        INCLUDE (ClaimId, SubscriberMemberId);
END
GO

/* -----------------------------------------------------------------------------
   Auto-create statistics that the optimizer keeps asking for. Listing them
   explicitly makes the intent visible in source control (and makes it
   trivial to drop them in lockstep if a column is removed).
----------------------------------------------------------------------------- */
IF NOT EXISTS (SELECT 1 FROM sys.stats WHERE name = N'ST_Claim_BillingProviderNpi_ClaimType' AND object_id = OBJECT_ID(N'edi.Claim'))
    CREATE STATISTICS ST_Claim_BillingProviderNpi_ClaimType ON edi.Claim (BillingProviderNpi, ClaimType);
GO

IF NOT EXISTS (SELECT 1 FROM sys.stats WHERE name = N'ST_RemittanceClaim_FilingIndicator' AND object_id = OBJECT_ID(N'edi.RemittanceClaim'))
    CREATE STATISTICS ST_RemittanceClaim_FilingIndicator ON edi.RemittanceClaim (ClaimFilingIndicator);
GO

PRINT 'Performance indexes and statistics installed.';
GO
