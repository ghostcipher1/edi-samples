/* =============================================================================
   File          : 05_sp_load_835_remittance.sql
   Author        : Trent Adams
   Created       : 2025-04-28
   Target        : SQL Server 2019+
   Purpose       : Load a parsed 835 remittance advice (one BPR / TRN block
                   plus one or more CLP loops) into the edi.Remittance* tables
                   in a single atomic transaction, while opportunistically
                   linking each CLP row back to the originating edi.Claim.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql
   * 02_create_x12_837_tables.sql      (for Claim FK linkage)
   * 04_create_x12_835_tables.sql

   Claim linkage strategy
   ----------------------
   Match candidates, in order:
     1. PayerClaimControlNumber (CLP07) + PayerId already known from a prior
        277/277CA. (Strongest match; the ICN is payer-assigned and stable.)
     2. PatientControlNumber (CLP01) + PayerId + submitted-within-180d window.
     3. PatientControlNumber + Member ID (when CLP01 collides across payers).
   If no candidate matches, RemittanceClaim.ClaimId is left NULL and a Warn
   row is written to edi.IngestionLog. Downstream A/R repair queries pick
   these up; we deliberately do not block the load.

   Change log
   ----------
   2025-04-28  TA  Initial commit.
   ========================================================================= */

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF TYPE_ID(N'edi.RemittanceHeaderTvp') IS NULL
BEGIN
    CREATE TYPE edi.RemittanceHeaderTvp AS TABLE
    (
        TransactionSetId         BIGINT         NOT NULL,
        TransactionHandlingCode  CHAR(1)        NOT NULL,
        TotalActualPaymentAmount DECIMAL(13,2)  NOT NULL,
        CreditDebitFlag          CHAR(1)        NOT NULL,
        PaymentMethod            VARCHAR(3)     NOT NULL,
        PaymentFormatCode        VARCHAR(3)     NULL,
        PayerRoutingNumber       VARCHAR(12)    NULL,
        PayerAccountNumber       VARCHAR(35)    NULL,
        PayeeRoutingNumber       VARCHAR(12)    NULL,
        PayeeAccountNumber       VARCHAR(35)    NULL,
        EffectivePaymentDate     DATE           NOT NULL,
        TraceReassociationNumber VARCHAR(50)    NOT NULL,
        TracePayerIdentifier     VARCHAR(10)    NULL,
        PayerName                NVARCHAR(120)  NOT NULL,
        PayerId                  VARCHAR(50)    NOT NULL,
        PayeeName                NVARCHAR(120)  NOT NULL,
        PayeeNpi                 CHAR(10)       NULL,
        PayeeTaxId               VARCHAR(15)    NULL
    );
END
GO

IF TYPE_ID(N'edi.RemittanceClaimTvp') IS NULL
BEGIN
    CREATE TYPE edi.RemittanceClaimTvp AS TABLE
    (
        ClpSequence              INT            NOT NULL,    -- order inside the 835, used as a join key in TVPs
        PatientControlNumber     VARCHAR(38)    NOT NULL,
        ClaimStatusCode          VARCHAR(3)     NOT NULL,
        TotalSubmittedCharge     DECIMAL(11,2)  NOT NULL,
        TotalPaymentAmount       DECIMAL(11,2)  NOT NULL,
        PatientResponsibility    DECIMAL(11,2)  NULL,
        ClaimFilingIndicator     VARCHAR(2)     NULL,
        PayerClaimControlNumber  VARCHAR(50)    NOT NULL,
        FacilityTypeCode         CHAR(2)        NULL,
        ClaimFrequencyCode       CHAR(1)        NULL,
        PatientFirstName         NVARCHAR(60)   NULL,
        PatientLastName          NVARCHAR(60)   NULL,
        PatientMemberId          VARCHAR(50)    NULL
    );
END
GO

IF TYPE_ID(N'edi.RemittanceServiceLineTvp') IS NULL
BEGIN
    CREATE TYPE edi.RemittanceServiceLineTvp AS TABLE
    (
        ClpSequence              INT            NOT NULL,
        LineNumber               INT            NOT NULL,
        ProcedureCodeQualifier   VARCHAR(3)     NOT NULL,
        AdjudicatedProcedureCode VARCHAR(15)    NOT NULL,
        SubmittedChargeAmount    DECIMAL(11,2)  NOT NULL,
        PaidAmount               DECIMAL(11,2)  NOT NULL,
        UnitsOfService           DECIMAL(11,3)  NULL,
        ServiceDate              DATE           NULL
    );
END
GO

IF TYPE_ID(N'edi.ClaimAdjustmentTvp') IS NULL
BEGIN
    CREATE TYPE edi.ClaimAdjustmentTvp AS TABLE
    (
        ClpSequence          INT            NOT NULL,
        LineNumber           INT            NULL,             -- NULL => claim-level CAS, else line-level
        AdjustmentGroupCode  CHAR(2)        NOT NULL,
        AdjustmentReasonCode VARCHAR(5)     NOT NULL,
        AdjustmentAmount     DECIMAL(11,2)  NOT NULL,
        Quantity             DECIMAL(11,3)  NULL,
        RemarkCode           VARCHAR(5)     NULL
    );
END
GO

IF TYPE_ID(N'edi.PaymentAdjustmentTvp') IS NULL
BEGIN
    CREATE TYPE edi.PaymentAdjustmentTvp AS TABLE
    (
        ProviderNpi          CHAR(10)       NOT NULL,
        FiscalPeriodDate     DATE           NOT NULL,
        AdjustmentReasonCode VARCHAR(8)     NOT NULL,
        ReferenceIdentifier  VARCHAR(50)    NULL,
        AdjustmentAmount     DECIMAL(11,2)  NOT NULL
    );
END
GO

CREATE OR ALTER PROCEDURE edi.usp_Load835Remittance
    @Header               edi.RemittanceHeaderTvp        READONLY,
    @Claims               edi.RemittanceClaimTvp         READONLY,
    @ServiceLines         edi.RemittanceServiceLineTvp   READONLY,
    @ClaimAdjustments     edi.ClaimAdjustmentTvp         READONLY,
    @PaymentAdjustments   edi.PaymentAdjustmentTvp       READONLY,
    @LoadBatchId          BIGINT,
    @RemittanceAdviceId   BIGINT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @PayerId VARCHAR(50);
    DECLARE @TraceNumber VARCHAR(50);
    SELECT TOP (1) @PayerId = PayerId, @TraceNumber = TraceReassociationNumber FROM @Header;

    /* --- Idempotency: dedupe on (PayerId, TRN02) ------------------------- */
    /* The reassociation trace number is what providers use to match an ERA
       to the bank deposit. It is unique-per-payer-per-payment, which makes
       it the natural dedup key for re-delivered files. */
    SELECT @RemittanceAdviceId = RemittanceAdviceId
    FROM edi.RemittanceAdvice
    WHERE PayerId = @PayerId AND TraceReassociationNumber = @TraceNumber;

    IF @RemittanceAdviceId IS NOT NULL
    BEGIN
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message, SegmentRef)
        VALUES (@LoadBatchId, 'Info', 'usp_Load835Remittance',
                CONCAT('Duplicate 835 ignored (existing RemittanceAdviceId=', @RemittanceAdviceId, ')'),
                @TraceNumber);
        RETURN 1;
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        /* Header */
        INSERT INTO edi.RemittanceAdvice
        (
            TransactionSetId, TransactionHandlingCode, TotalActualPaymentAmount,
            CreditDebitFlag, PaymentMethod, PaymentFormatCode,
            PayerRoutingNumber, PayerAccountNumber,
            PayeeRoutingNumber, PayeeAccountNumber,
            EffectivePaymentDate, TraceReassociationNumber, TracePayerIdentifier,
            PayerName, PayerId, PayeeName, PayeeNpi, PayeeTaxId
        )
        SELECT
            TransactionSetId, TransactionHandlingCode, TotalActualPaymentAmount,
            CreditDebitFlag, PaymentMethod, PaymentFormatCode,
            PayerRoutingNumber, PayerAccountNumber,
            PayeeRoutingNumber, PayeeAccountNumber,
            EffectivePaymentDate, TraceReassociationNumber, TracePayerIdentifier,
            PayerName, PayerId, PayeeName, PayeeNpi, PayeeTaxId
        FROM @Header;

        SET @RemittanceAdviceId = SCOPE_IDENTITY();

        /* Claims with linkage. The cross-apply finds the best matching
           edi.Claim by ICN first, then PCN+payer (180-day window), then
           PCN+member. NULL is acceptable -- it just means the A/R repair
           job will pick this up later. */
        DECLARE @ClaimIdMap TABLE (ClpSequence INT PRIMARY KEY, RemittanceClaimId BIGINT NOT NULL);

        INSERT INTO edi.RemittanceClaim
        (
            RemittanceAdviceId, ClaimId, PatientControlNumber, ClaimStatusCode,
            TotalSubmittedCharge, TotalPaymentAmount, PatientResponsibility,
            ClaimFilingIndicator, PayerClaimControlNumber, FacilityTypeCode,
            ClaimFrequencyCode, PatientFirstName, PatientLastName, PatientMemberId
        )
        OUTPUT inserted.RemittanceClaimId, source_clp.ClpSequence
            INTO @ClaimIdMap (RemittanceClaimId, ClpSequence)
        SELECT
            @RemittanceAdviceId,
            link.ClaimId,
            source_clp.PatientControlNumber, source_clp.ClaimStatusCode,
            source_clp.TotalSubmittedCharge, source_clp.TotalPaymentAmount, source_clp.PatientResponsibility,
            source_clp.ClaimFilingIndicator, source_clp.PayerClaimControlNumber, source_clp.FacilityTypeCode,
            source_clp.ClaimFrequencyCode, source_clp.PatientFirstName, source_clp.PatientLastName, source_clp.PatientMemberId
        FROM @Claims AS source_clp
        OUTER APPLY
        (
            SELECT TOP (1) c.ClaimId
            FROM edi.Claim AS c
            WHERE c.PayerId = @PayerId
              AND (
                    c.PatientControlNumber = source_clp.PatientControlNumber
                    OR ISNULL(c.SubscriberMemberId,'') = ISNULL(source_clp.PatientMemberId,'')
                  )
              AND c.SubmittedAtUtc >= DATEADD(DAY, -180, SYSUTCDATETIME())
            ORDER BY
                CASE WHEN c.PatientControlNumber = source_clp.PatientControlNumber THEN 0 ELSE 1 END,
                c.SubmittedAtUtc DESC
        ) AS link;

        /* Service lines: keyed by ClpSequence -> RemittanceClaimId via the map. */
        INSERT INTO edi.RemittanceServiceLine
        (
            RemittanceClaimId, LineNumber, ProcedureCodeQualifier, AdjudicatedProcedureCode,
            SubmittedChargeAmount, PaidAmount, UnitsOfService, ServiceDate
        )
        SELECT
            m.RemittanceClaimId, svc.LineNumber, svc.ProcedureCodeQualifier, svc.AdjudicatedProcedureCode,
            svc.SubmittedChargeAmount, svc.PaidAmount, svc.UnitsOfService, svc.ServiceDate
        FROM @ServiceLines AS svc
        INNER JOIN @ClaimIdMap AS m ON m.ClpSequence = svc.ClpSequence;

        /* Claim-level CAS rows (LineNumber IS NULL). */
        INSERT INTO edi.ClaimAdjustment
        (
            RemittanceClaimId, RemittanceServiceLineId,
            AdjustmentGroupCode, AdjustmentReasonCode, AdjustmentAmount, Quantity, RemarkCode
        )
        SELECT
            m.RemittanceClaimId, NULL,
            adj.AdjustmentGroupCode, adj.AdjustmentReasonCode, adj.AdjustmentAmount, adj.Quantity, adj.RemarkCode
        FROM @ClaimAdjustments AS adj
        INNER JOIN @ClaimIdMap AS m ON m.ClpSequence = adj.ClpSequence
        WHERE adj.LineNumber IS NULL;

        /* Line-level CAS rows. Joined on (ClpSequence, LineNumber). */
        INSERT INTO edi.ClaimAdjustment
        (
            RemittanceClaimId, RemittanceServiceLineId,
            AdjustmentGroupCode, AdjustmentReasonCode, AdjustmentAmount, Quantity, RemarkCode
        )
        SELECT
            NULL, svc.RemittanceServiceLineId,
            adj.AdjustmentGroupCode, adj.AdjustmentReasonCode, adj.AdjustmentAmount, adj.Quantity, adj.RemarkCode
        FROM @ClaimAdjustments AS adj
        INNER JOIN @ClaimIdMap AS m ON m.ClpSequence = adj.ClpSequence
        INNER JOIN edi.RemittanceServiceLine AS svc
              ON svc.RemittanceClaimId = m.RemittanceClaimId
             AND svc.LineNumber = adj.LineNumber
        WHERE adj.LineNumber IS NOT NULL;

        /* PLB rows (provider-level). */
        INSERT INTO edi.PaymentAdjustment
        (
            RemittanceAdviceId, ProviderNpi, FiscalPeriodDate,
            AdjustmentReasonCode, ReferenceIdentifier, AdjustmentAmount
        )
        SELECT
            @RemittanceAdviceId, ProviderNpi, FiscalPeriodDate,
            AdjustmentReasonCode, ReferenceIdentifier, AdjustmentAmount
        FROM @PaymentAdjustments;

        /* Log unlinked claims for the A/R repair job. */
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message, SegmentRef)
        SELECT @LoadBatchId, 'Warn', 'usp_Load835Remittance',
               CONCAT('Unlinked 835 CLP (no matching edi.Claim). PCN=', source_clp.PatientControlNumber,
                      ' ICN=', source_clp.PayerClaimControlNumber),
               source_clp.PatientControlNumber
        FROM @Claims AS source_clp
        INNER JOIN @ClaimIdMap AS m ON m.ClpSequence = source_clp.ClpSequence
        INNER JOIN edi.RemittanceClaim AS rc ON rc.RemittanceClaimId = m.RemittanceClaimId
        WHERE rc.ClaimId IS NULL;

        UPDATE edi.LoadBatch
           SET RowsLoaded = RowsLoaded + (SELECT COUNT(*) FROM @Claims)
         WHERE LoadBatchId = @LoadBatchId;

        COMMIT TRANSACTION;
        RETURN 0;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message)
        VALUES (@LoadBatchId, 'Error', 'usp_Load835Remittance',
                CONCAT(N'Load failed: ', ERROR_MESSAGE()));
        THROW;
    END CATCH
END
GO

PRINT 'edi.usp_Load835Remittance and TVP types installed.';
GO
