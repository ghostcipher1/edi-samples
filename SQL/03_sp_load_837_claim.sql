/* =============================================================================
   File          : 03_sp_load_837_claim.sql
   Author        : Trent Adams
   Created       : 2025-03-24
   Target        : SQL Server 2019+
   Purpose       : Load a parsed 837 claim (already shredded out of the X12
                   text by the upstream parser) into edi.Claim, edi.ClaimDiagnosis,
                   and edi.ServiceLine in a single atomic transaction.

   Why this is a stored proc, not an INSERT INTO ... SELECT
   --------------------------------------------------------
   The parser is a .NET service that prefers to call a single typed entry point.
   Pushing the multi-statement transaction + validation + idempotency logic into
   T-SQL keeps the proc the one-and-only place that decides whether a claim
   is loaded or rejected. The previous design (parser issued raw inserts) had
   no way to enforce the "all-or-nothing per claim" invariant during partial
   network failures.

   Idempotency
   -----------
   The proc computes a row hash over the inbound claim payload. If a row with
   the same hash already exists for the same patient/payer, the call is a
   no-op and returns the existing ClaimId. This lets the parser safely retry
   without producing duplicates.

   Dependencies
   ------------
   * 02_create_x12_837_tables.sql

   Inputs
   ------
   Three TVPs are passed in:
   * @ClaimHeader        -- always one row
   * @Diagnoses          -- 0..N rows
   * @ServiceLines       -- 1..N rows

   Output
   ------
   * @ClaimId OUTPUT     -- the resulting ClaimId (existing or new)
   * Return code         -- 0 on success, 1 if duplicate (already loaded),
                            anything else indicates the row was not loaded
                            and the parser should log/raise.

   Change log
   ----------
   2025-03-24  TA  Initial commit.
   ========================================================================= */

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* TVP type for the claim header. Defined once so callers and the proc share
   a strongly-typed contract. */
IF TYPE_ID(N'edi.ClaimHeaderTvp') IS NULL
BEGIN
    CREATE TYPE edi.ClaimHeaderTvp AS TABLE
    (
        TransactionSetId         BIGINT         NOT NULL,
        ClaimType                CHAR(1)        NOT NULL,
        PatientControlNumber     VARCHAR(38)    NOT NULL,
        TotalChargeAmount        DECIMAL(11,2)  NOT NULL,
        PlaceOfServiceCode       CHAR(2)        NULL,
        FacilityCodeQualifier    CHAR(1)        NULL,
        ClaimFrequencyCode       CHAR(1)        NULL,
        ProviderSignatureInd     CHAR(1)        NULL,
        AssignmentParticipation  CHAR(1)        NULL,
        BenefitsAssignmentInd    CHAR(1)        NULL,
        ReleaseOfInformationCode CHAR(1)        NULL,
        ServiceStartDate         DATE           NULL,
        ServiceEndDate           DATE           NULL,
        BillingProviderName      NVARCHAR(120)  NOT NULL,
        BillingProviderNpi       CHAR(10)       NOT NULL,
        BillingProviderTaxId     VARCHAR(15)    NULL,
        SubscriberFirstName      NVARCHAR(60)   NULL,
        SubscriberLastName       NVARCHAR(60)   NULL,
        SubscriberMemberId       VARCHAR(50)    NULL,
        PatientFirstName         NVARCHAR(60)   NULL,
        PatientLastName          NVARCHAR(60)   NULL,
        PatientDob               DATE           NULL,
        PatientGender            CHAR(1)        NULL,
        PayerName                NVARCHAR(120)  NOT NULL,
        PayerId                  VARCHAR(50)    NOT NULL,
        RowHash                  CHAR(64)       NOT NULL
    );
END
GO

IF TYPE_ID(N'edi.ClaimDiagnosisTvp') IS NULL
BEGIN
    CREATE TYPE edi.ClaimDiagnosisTvp AS TABLE
    (
        Position           TINYINT     NOT NULL,
        CodeQualifier      VARCHAR(3)  NOT NULL,
        DiagnosisCode      VARCHAR(15) NOT NULL,
        PresentOnAdmission CHAR(1)     NULL
    );
END
GO

IF TYPE_ID(N'edi.ServiceLineTvp') IS NULL
BEGIN
    CREATE TYPE edi.ServiceLineTvp AS TABLE
    (
        LineNumber             INT            NOT NULL,
        ServiceDateStart       DATE           NULL,
        ServiceDateEnd         DATE           NULL,
        ProcedureCodeQualifier VARCHAR(3)     NOT NULL,
        ProcedureCode          VARCHAR(15)    NOT NULL,
        Modifier1              VARCHAR(2)     NULL,
        Modifier2              VARCHAR(2)     NULL,
        Modifier3              VARCHAR(2)     NULL,
        Modifier4              VARCHAR(2)     NULL,
        RevenueCode            VARCHAR(4)     NULL,
        ChargedAmount          DECIMAL(11,2)  NOT NULL,
        Units                  DECIMAL(11,3)  NOT NULL,
        UnitsBasis             CHAR(2)        NOT NULL,
        DiagnosisPointers      VARCHAR(30)    NULL,
        RenderingProviderNpi   CHAR(10)       NULL
    );
END
GO

CREATE OR ALTER PROCEDURE edi.usp_Load837Claim
    @ClaimHeader   edi.ClaimHeaderTvp     READONLY,
    @Diagnoses     edi.ClaimDiagnosisTvp  READONLY,
    @ServiceLines  edi.ServiceLineTvp     READONLY,
    @LoadBatchId   BIGINT,
    @ClaimId       BIGINT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RowHash CHAR(64);
    SELECT TOP (1) @RowHash = RowHash FROM @ClaimHeader;

    /* --- Idempotency check ------------------------------------------------ */
    /* If a claim with the same hash + member already exists we treat the call
       as a successful no-op. The parser will retry on transient failure, and
       this is what prevents the retry from creating phantom duplicates. */
    SELECT TOP (1) @ClaimId = c.ClaimId
    FROM edi.Claim AS c
    INNER JOIN @ClaimHeader AS h ON h.RowHash = c.RowHash
        AND ISNULL(h.SubscriberMemberId, '') = ISNULL(c.SubscriberMemberId, '');

    IF @ClaimId IS NOT NULL
    BEGIN
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message, SegmentRef)
        SELECT @LoadBatchId, 'Info', 'usp_Load837Claim',
               CONCAT('Duplicate claim ignored (existing ClaimId=', @ClaimId, ')'),
               h.PatientControlNumber
        FROM @ClaimHeader AS h;
        RETURN 1;
    END

    /* --- Pre-flight validation ------------------------------------------- */
    IF NOT EXISTS (SELECT 1 FROM @ServiceLines)
    BEGIN
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message)
        VALUES (@LoadBatchId, 'Error', 'usp_Load837Claim',
                '837 claim rejected: at least one service line is required.');
        RAISERROR (N'837 claim has zero service lines.', 16, 1);
        RETURN 50001;
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        INSERT INTO edi.Claim
        (
            TransactionSetId, ClaimType, PatientControlNumber, TotalChargeAmount,
            PlaceOfServiceCode, FacilityCodeQualifier, ClaimFrequencyCode,
            ProviderSignatureInd, AssignmentParticipation, BenefitsAssignmentInd,
            ReleaseOfInformationCode, ServiceStartDate, ServiceEndDate,
            BillingProviderName, BillingProviderNpi, BillingProviderTaxId,
            SubscriberFirstName, SubscriberLastName, SubscriberMemberId,
            PatientFirstName, PatientLastName, PatientDob, PatientGender,
            PayerName, PayerId, RowHash
        )
        SELECT
            TransactionSetId, ClaimType, PatientControlNumber, TotalChargeAmount,
            PlaceOfServiceCode, FacilityCodeQualifier, ClaimFrequencyCode,
            ProviderSignatureInd, AssignmentParticipation, BenefitsAssignmentInd,
            ReleaseOfInformationCode, ServiceStartDate, ServiceEndDate,
            BillingProviderName, BillingProviderNpi, BillingProviderTaxId,
            SubscriberFirstName, SubscriberLastName, SubscriberMemberId,
            PatientFirstName, PatientLastName, PatientDob, PatientGender,
            PayerName, PayerId, RowHash
        FROM @ClaimHeader;

        SET @ClaimId = SCOPE_IDENTITY();

        INSERT INTO edi.ClaimDiagnosis (ClaimId, Position, CodeQualifier, DiagnosisCode, PresentOnAdmission)
        SELECT @ClaimId, Position, CodeQualifier, DiagnosisCode, PresentOnAdmission
        FROM @Diagnoses;

        INSERT INTO edi.ServiceLine
        (
            ClaimId, LineNumber, ServiceDateStart, ServiceDateEnd,
            ProcedureCodeQualifier, ProcedureCode,
            Modifier1, Modifier2, Modifier3, Modifier4, RevenueCode,
            ChargedAmount, Units, UnitsBasis, DiagnosisPointers, RenderingProviderNpi
        )
        SELECT
            @ClaimId, LineNumber, ServiceDateStart, ServiceDateEnd,
            ProcedureCodeQualifier, ProcedureCode,
            Modifier1, Modifier2, Modifier3, Modifier4, RevenueCode,
            ChargedAmount, Units, UnitsBasis, DiagnosisPointers, RenderingProviderNpi
        FROM @ServiceLines;

        /* Sanity check: the sum of line charges should match CLM02 within
           one cent. If it does not, we log a Warn rather than fail -- some
           payers/clearinghouses round inconsistently and rejecting on this
           would block otherwise-valid claims. */
        DECLARE @LineTotal DECIMAL(11,2), @ClaimTotal DECIMAL(11,2);
        SELECT @LineTotal = SUM(ChargedAmount) FROM @ServiceLines;
        SELECT @ClaimTotal = TotalChargeAmount FROM @ClaimHeader;
        IF ABS(@LineTotal - @ClaimTotal) > 0.01
        BEGIN
            INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message, SegmentRef)
            SELECT @LoadBatchId, 'Warn', 'usp_Load837Claim',
                   CONCAT('Line total ', @LineTotal,
                          ' differs from CLM02 total ', @ClaimTotal),
                   h.PatientControlNumber
            FROM @ClaimHeader AS h;
        END

        UPDATE edi.LoadBatch
            SET RowsLoaded = RowsLoaded + 1
          WHERE LoadBatchId = @LoadBatchId;

        COMMIT TRANSACTION;
        RETURN 0;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;

        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message)
        VALUES (@LoadBatchId, 'Error', 'usp_Load837Claim',
                CONCAT(N'Load failed: ', ERROR_MESSAGE()));

        THROW;
    END CATCH
END
GO

PRINT 'edi.usp_Load837Claim and TVP types installed.';
GO
