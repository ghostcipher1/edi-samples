/* =============================================================================
   File          : 04_create_x12_835_tables.sql
   Author        : Trent Adams
   Created       : 2025-04-07
   Target        : SQL Server 2019+
   Purpose       : Parsed-data shape for X12 835 Health Care Claim Payment /
                   Advice transactions (ERAs). Designed to be reconciled
                   against edi.Claim by ClaimControlNumber + Payer.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql

   Design notes
   ------------
   - The 835 ties payment to a claim via CLP01 (Patient Control Number). In a
     well-behaved revenue cycle this equals our edi.Claim.PatientControlNumber.
     Reality: payers occasionally normalize/strip characters. We therefore
     store CLP01 as submitted AND link via PayerClaimControlNumber (CLP07,
     the ICN) which payers do not modify.
   - PLB adjustments are stored as separate rows on edi.PaymentAdjustment.
     They are NOT tied to a claim -- a PLB is payer-level (refunds, withholds,
     interest) and applies to the entire 835.

   Change log
   ----------
   2025-04-07  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* -----------------------------------------------------------------------------
   edi.RemittanceAdvice
   -----------------------------------------------------------------------------
   One per 835 ST envelope. The BPR / TRN header info lives here.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.RemittanceAdvice', N'U') IS NULL
BEGIN
    CREATE TABLE edi.RemittanceAdvice
    (
        RemittanceAdviceId        BIGINT         IDENTITY(1,1) NOT NULL,
        TransactionSetId          BIGINT         NOT NULL,
        TransactionHandlingCode   CHAR(1)        NOT NULL,    -- BPR01: I=Remit advice only, C=Check+remit, H=ACH+remit, etc.
        TotalActualPaymentAmount  DECIMAL(13,2)  NOT NULL,    -- BPR02
        CreditDebitFlag           CHAR(1)        NOT NULL,    -- BPR03: C/D
        PaymentMethod             VARCHAR(3)     NOT NULL,    -- BPR04: ACH, BOP, CHK, FWT, NON
        PaymentFormatCode         VARCHAR(3)     NULL,        -- BPR05: CCP, CTX
        PayerRoutingNumber        VARCHAR(12)    NULL,        -- BPR07
        PayerAccountNumber        VARCHAR(35)    NULL,        -- BPR09
        PayeeRoutingNumber        VARCHAR(12)    NULL,        -- BPR13
        PayeeAccountNumber        VARCHAR(35)    NULL,        -- BPR15
        EffectivePaymentDate      DATE           NOT NULL,    -- BPR16
        TraceReassociationNumber  VARCHAR(50)    NOT NULL,    -- TRN02 (the "EFT number"; key for matching to bank)
        TracePayerIdentifier      VARCHAR(10)    NULL,        -- TRN03
        PayerName                 NVARCHAR(120)  NOT NULL,
        PayerId                   VARCHAR(50)    NOT NULL,
        PayeeName                 NVARCHAR(120)  NOT NULL,
        PayeeNpi                  CHAR(10)       NULL,
        PayeeTaxId                VARCHAR(15)    NULL,
        IngestedAtUtc             DATETIME2(3)   NOT NULL CONSTRAINT DF_RemittanceAdvice_IngestedAtUtc DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_RemittanceAdvice PRIMARY KEY CLUSTERED (RemittanceAdviceId),
        CONSTRAINT FK_RemittanceAdvice_TransactionSet FOREIGN KEY (TransactionSetId)
            REFERENCES edi.TransactionSet (TransactionSetId),
        CONSTRAINT CK_RemittanceAdvice_CreditDebit CHECK (CreditDebitFlag IN ('C','D')),
        CONSTRAINT UQ_RemittanceAdvice_TraceNumber UNIQUE (PayerId, TraceReassociationNumber)
    );

    CREATE INDEX IX_RemittanceAdvice_TransactionSetId ON edi.RemittanceAdvice (TransactionSetId);
    CREATE INDEX IX_RemittanceAdvice_EffectiveDate    ON edi.RemittanceAdvice (EffectivePaymentDate);
    CREATE INDEX IX_RemittanceAdvice_PayerId          ON edi.RemittanceAdvice (PayerId);
END
GO

/* -----------------------------------------------------------------------------
   edi.RemittanceClaim
   -----------------------------------------------------------------------------
   One row per CLP segment in an 835. Each CLP corresponds to a single billed
   claim and carries the adjudication summary (status, billed, paid, patient
   responsibility, payer ICN).
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.RemittanceClaim', N'U') IS NULL
BEGIN
    CREATE TABLE edi.RemittanceClaim
    (
        RemittanceClaimId        BIGINT         IDENTITY(1,1) NOT NULL,
        RemittanceAdviceId       BIGINT         NOT NULL,
        ClaimId                  BIGINT         NULL,         -- best-effort match to edi.Claim
        PatientControlNumber     VARCHAR(38)    NOT NULL,     -- CLP01 as submitted
        ClaimStatusCode          VARCHAR(3)     NOT NULL,     -- CLP02: 1=Processed as primary,2=Sec,3=Tert,4=Denied,19,20,21,22,23,...
        TotalSubmittedCharge     DECIMAL(11,2)  NOT NULL,     -- CLP03
        TotalPaymentAmount       DECIMAL(11,2)  NOT NULL,     -- CLP04
        PatientResponsibility    DECIMAL(11,2)  NULL,         -- CLP05 (may be NULL)
        ClaimFilingIndicator     VARCHAR(2)     NULL,         -- CLP06 (12=PPO,13=POS,14=EPO,15=Indemnity,16=HMO,17=DMO,MA=Medicare Part A, etc.)
        PayerClaimControlNumber  VARCHAR(50)    NOT NULL,     -- CLP07 (ICN -- never changes after payer assigns it)
        FacilityTypeCode         CHAR(2)        NULL,         -- CLP08
        ClaimFrequencyCode       CHAR(1)        NULL,         -- CLP09
        PatientFirstName         NVARCHAR(60)   NULL,
        PatientLastName          NVARCHAR(60)   NULL,
        PatientMemberId          VARCHAR(50)    NULL,
        CONSTRAINT PK_RemittanceClaim PRIMARY KEY CLUSTERED (RemittanceClaimId),
        CONSTRAINT FK_RemittanceClaim_RemittanceAdvice FOREIGN KEY (RemittanceAdviceId)
            REFERENCES edi.RemittanceAdvice (RemittanceAdviceId) ON DELETE CASCADE,
        CONSTRAINT FK_RemittanceClaim_Claim FOREIGN KEY (ClaimId)
            REFERENCES edi.Claim (ClaimId)
    );

    CREATE INDEX IX_RemittanceClaim_RemittanceAdviceId  ON edi.RemittanceClaim (RemittanceAdviceId);
    CREATE INDEX IX_RemittanceClaim_ClaimId             ON edi.RemittanceClaim (ClaimId);
    CREATE INDEX IX_RemittanceClaim_PayerClaimCtrlNum   ON edi.RemittanceClaim (PayerClaimControlNumber);
    CREATE INDEX IX_RemittanceClaim_PatCtrlNum          ON edi.RemittanceClaim (PatientControlNumber);
    CREATE INDEX IX_RemittanceClaim_StatusCode          ON edi.RemittanceClaim (ClaimStatusCode);
END
GO

/* -----------------------------------------------------------------------------
   edi.RemittanceServiceLine
   -----------------------------------------------------------------------------
   One row per SVC segment inside a CLP loop. Line-level adjudication detail.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.RemittanceServiceLine', N'U') IS NULL
BEGIN
    CREATE TABLE edi.RemittanceServiceLine
    (
        RemittanceServiceLineId   BIGINT         IDENTITY(1,1) NOT NULL,
        RemittanceClaimId         BIGINT         NOT NULL,
        LineNumber                INT            NOT NULL,
        ProcedureCodeQualifier    VARCHAR(3)     NOT NULL,    -- HC, AD, IV, etc.
        AdjudicatedProcedureCode  VARCHAR(15)    NOT NULL,
        SubmittedChargeAmount     DECIMAL(11,2)  NOT NULL,
        PaidAmount                DECIMAL(11,2)  NOT NULL,
        UnitsOfService            DECIMAL(11,3)  NULL,
        ServiceDate               DATE           NULL,
        CONSTRAINT PK_RemittanceServiceLine PRIMARY KEY CLUSTERED (RemittanceServiceLineId),
        CONSTRAINT FK_RemittanceServiceLine_RemittanceClaim FOREIGN KEY (RemittanceClaimId)
            REFERENCES edi.RemittanceClaim (RemittanceClaimId) ON DELETE CASCADE,
        CONSTRAINT CK_RemittanceServiceLine_Charge CHECK (SubmittedChargeAmount >= 0),
        CONSTRAINT CK_RemittanceServiceLine_Paid   CHECK (PaidAmount >= 0)
    );

    CREATE INDEX IX_RemittanceServiceLine_RemittanceClaimId
        ON edi.RemittanceServiceLine (RemittanceClaimId);
END
GO

/* -----------------------------------------------------------------------------
   edi.ClaimAdjustment
   -----------------------------------------------------------------------------
   One row per CAS detail (a CAS segment may carry up to 6 reason/amount/qty
   triplets; the parser explodes them into one row each). The link target is
   either RemittanceClaim (claim-level CAS) or RemittanceServiceLine
   (line-level CAS) -- exactly one of the two FK columns is non-NULL.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.ClaimAdjustment', N'U') IS NULL
BEGIN
    CREATE TABLE edi.ClaimAdjustment
    (
        ClaimAdjustmentId         BIGINT         IDENTITY(1,1) NOT NULL,
        RemittanceClaimId         BIGINT         NULL,
        RemittanceServiceLineId   BIGINT         NULL,
        AdjustmentGroupCode       CHAR(2)        NOT NULL,    -- 'CO','CR','OA','PI','PR'
        AdjustmentReasonCode      VARCHAR(5)     NOT NULL,    -- CARC code
        AdjustmentAmount          DECIMAL(11,2)  NOT NULL,
        Quantity                  DECIMAL(11,3)  NULL,
        RemarkCode                VARCHAR(5)     NULL,        -- RARC code (from LQ/HE segment)
        CONSTRAINT PK_ClaimAdjustment PRIMARY KEY CLUSTERED (ClaimAdjustmentId),
        CONSTRAINT FK_ClaimAdjustment_RemittanceClaim FOREIGN KEY (RemittanceClaimId)
            REFERENCES edi.RemittanceClaim (RemittanceClaimId) ON DELETE CASCADE,
        CONSTRAINT FK_ClaimAdjustment_RemittanceServiceLine FOREIGN KEY (RemittanceServiceLineId)
            REFERENCES edi.RemittanceServiceLine (RemittanceServiceLineId) ON DELETE CASCADE,
        CONSTRAINT CK_ClaimAdjustment_GroupCode CHECK (AdjustmentGroupCode IN ('CO','CR','OA','PI','PR')),
        CONSTRAINT CK_ClaimAdjustment_TargetXor CHECK
        (
            (RemittanceClaimId IS NOT NULL AND RemittanceServiceLineId IS NULL)
            OR
            (RemittanceClaimId IS NULL AND RemittanceServiceLineId IS NOT NULL)
        )
    );

    CREATE INDEX IX_ClaimAdjustment_RemittanceClaimId
        ON edi.ClaimAdjustment (RemittanceClaimId) WHERE RemittanceClaimId IS NOT NULL;
    CREATE INDEX IX_ClaimAdjustment_RemittanceServiceLineId
        ON edi.ClaimAdjustment (RemittanceServiceLineId) WHERE RemittanceServiceLineId IS NOT NULL;
    CREATE INDEX IX_ClaimAdjustment_GroupReason
        ON edi.ClaimAdjustment (AdjustmentGroupCode, AdjustmentReasonCode);
END
GO

/* -----------------------------------------------------------------------------
   edi.PaymentAdjustment
   -----------------------------------------------------------------------------
   PLB-level adjustments (provider-level: withholds, refunds, interest, etc.).
   These are not claim-specific and DO NOT have a RemittanceClaim parent.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.PaymentAdjustment', N'U') IS NULL
BEGIN
    CREATE TABLE edi.PaymentAdjustment
    (
        PaymentAdjustmentId   BIGINT         IDENTITY(1,1) NOT NULL,
        RemittanceAdviceId    BIGINT         NOT NULL,
        ProviderNpi           CHAR(10)       NOT NULL,
        FiscalPeriodDate      DATE           NOT NULL,
        AdjustmentReasonCode  VARCHAR(8)     NOT NULL,   -- 'WO','FB','J1','IR','BD','L6', etc.
        ReferenceIdentifier   VARCHAR(50)    NULL,
        AdjustmentAmount      DECIMAL(11,2)  NOT NULL,
        CONSTRAINT PK_PaymentAdjustment PRIMARY KEY CLUSTERED (PaymentAdjustmentId),
        CONSTRAINT FK_PaymentAdjustment_RemittanceAdvice FOREIGN KEY (RemittanceAdviceId)
            REFERENCES edi.RemittanceAdvice (RemittanceAdviceId) ON DELETE CASCADE
    );

    CREATE INDEX IX_PaymentAdjustment_RemittanceAdviceId ON edi.PaymentAdjustment (RemittanceAdviceId);
END
GO

PRINT '835 staging tables installed.';
GO
