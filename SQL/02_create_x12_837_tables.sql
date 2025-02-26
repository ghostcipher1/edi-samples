/* =============================================================================
   File          : 02_create_x12_837_tables.sql
   Author        : Trent Adams
   Created       : 2025-02-26
   Target        : SQL Server 2019+
   Purpose       : Define the parsed-claim shape for X12 837 Professional /
                   Institutional / Dental transactions. A single set of tables
                   covers all three flavors; the `ClaimType` column on
                   edi.Claim differentiates them.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql (edi schema + envelope tables)

   Design notes
   ------------
   - The 837 loop structure (HL hierarchies + 2300 claim loop + 2400 service
     line loop) is flattened to three concrete tables: Claim, ClaimDiagnosis,
     and ServiceLine. The HL graph is preserved via BillingProvider /
     Subscriber / Patient sub-records keyed by ClaimId, not loop indexes.
   - All monetary amounts use DECIMAL(11,2). The 11-digit width is the X12
     ceiling for AMT/CLM02 fields; nothing larger has been observed in the
     wild but it is theoretically possible. If a claim does exceed it the
     loader must error rather than truncate -- see CK constraints below.
   - Diagnosis codes are stored as plain VARCHAR. Validation against the
     ICD-10 master list is intentionally a downstream concern (a denial
     reason, not a load failure) so that bad codes do not block the file.

   Change log
   ----------
   2025-02-26  TA  Initial commit. Claim header + lines + diagnoses.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* -----------------------------------------------------------------------------
   edi.Claim
   -----------------------------------------------------------------------------
   One row per CLM segment. The grain is one submitted claim. Re-submissions
   (CLM05-3 in (6,7,8)) create a new row -- we never overwrite a prior claim.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.Claim', N'U') IS NULL
BEGIN
    CREATE TABLE edi.Claim
    (
        ClaimId                  BIGINT         IDENTITY(1,1) NOT NULL,
        TransactionSetId         BIGINT         NOT NULL,
        ClaimType                CHAR(1)        NOT NULL,        -- 'P'rofessional, 'I'nstitutional, 'D'ental
        PatientControlNumber     VARCHAR(38)    NOT NULL,        -- CLM01
        TotalChargeAmount        DECIMAL(11,2)  NOT NULL,        -- CLM02
        PlaceOfServiceCode       CHAR(2)        NULL,            -- CLM05-1
        FacilityCodeQualifier    CHAR(1)        NULL,            -- CLM05-2
        ClaimFrequencyCode       CHAR(1)        NULL,            -- CLM05-3: 1=Orig, 7=Replacement, 8=Void
        ProviderSignatureInd     CHAR(1)        NULL,
        AssignmentParticipation  CHAR(1)        NULL,
        BenefitsAssignmentInd    CHAR(1)        NULL,
        ReleaseOfInformationCode CHAR(1)        NULL,
        ServiceStartDate         DATE           NULL,            -- DTP*434 (institutional) or earliest SV1 DTP*472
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
        SubmittedAtUtc           DATETIME2(3)   NOT NULL CONSTRAINT DF_Claim_SubmittedAtUtc DEFAULT SYSUTCDATETIME(),
        RowHash                  CHAR(64)       NOT NULL,         -- SHA-256 over CLM segment + sub-records, used for dedup
        CONSTRAINT PK_Claim PRIMARY KEY CLUSTERED (ClaimId),
        CONSTRAINT FK_Claim_TransactionSet FOREIGN KEY (TransactionSetId)
            REFERENCES edi.TransactionSet (TransactionSetId),
        CONSTRAINT CK_Claim_ClaimType  CHECK (ClaimType IN ('P','I','D')),
        CONSTRAINT CK_Claim_ChargeAmt  CHECK (TotalChargeAmount BETWEEN 0 AND 99999999.99),
        CONSTRAINT CK_Claim_Gender     CHECK (PatientGender IS NULL OR PatientGender IN ('M','F','U'))
    );

    CREATE INDEX IX_Claim_TransactionSetId      ON edi.Claim (TransactionSetId);
    CREATE INDEX IX_Claim_PatientControlNumber  ON edi.Claim (PatientControlNumber);
    CREATE INDEX IX_Claim_BillingProviderNpi    ON edi.Claim (BillingProviderNpi);
    CREATE INDEX IX_Claim_SubscriberMemberId    ON edi.Claim (SubscriberMemberId) WHERE SubscriberMemberId IS NOT NULL;
    CREATE INDEX IX_Claim_RowHash               ON edi.Claim (RowHash);
END
GO

/* -----------------------------------------------------------------------------
   edi.ClaimDiagnosis
   -----------------------------------------------------------------------------
   Diagnoses from HI segments. Position 1 is the principal/admitting diagnosis;
   higher positions are additional diagnoses in submission order. We do NOT
   reorder them -- payer adjudication can be sensitive to position.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.ClaimDiagnosis', N'U') IS NULL
BEGIN
    CREATE TABLE edi.ClaimDiagnosis
    (
        ClaimDiagnosisId    BIGINT       IDENTITY(1,1) NOT NULL,
        ClaimId             BIGINT       NOT NULL,
        Position            TINYINT      NOT NULL,        -- 1..12 (837P) or 1..25 (837I)
        CodeQualifier       VARCHAR(3)   NOT NULL,        -- 'ABK','ABF','BK','BF' etc.
        DiagnosisCode       VARCHAR(15)  NOT NULL,
        PresentOnAdmission  CHAR(1)      NULL,            -- 837I only: Y/N/U/W/1
        CONSTRAINT PK_ClaimDiagnosis PRIMARY KEY CLUSTERED (ClaimDiagnosisId),
        CONSTRAINT FK_ClaimDiagnosis_Claim FOREIGN KEY (ClaimId)
            REFERENCES edi.Claim (ClaimId) ON DELETE CASCADE,
        CONSTRAINT UQ_ClaimDiagnosis_Position UNIQUE (ClaimId, Position)
    );

    CREATE INDEX IX_ClaimDiagnosis_Code ON edi.ClaimDiagnosis (DiagnosisCode);
END
GO

/* -----------------------------------------------------------------------------
   edi.ServiceLine
   -----------------------------------------------------------------------------
   One row per LX/SV1 (professional, dental) or LX/SV2 (institutional) line.
   Modifier columns 1-4 are denormalized for fast filtering -- the alternative
   is a child table that is almost never queried independently.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.ServiceLine', N'U') IS NULL
BEGIN
    CREATE TABLE edi.ServiceLine
    (
        ServiceLineId         BIGINT         IDENTITY(1,1) NOT NULL,
        ClaimId               BIGINT         NOT NULL,
        LineNumber            INT            NOT NULL,         -- LX01
        ServiceDateStart      DATE           NULL,
        ServiceDateEnd        DATE           NULL,
        ProcedureCodeQualifier VARCHAR(3)    NOT NULL,         -- 'HC' (CPT/HCPCS), 'AD' (ADA), 'IV' (HIPPS) etc.
        ProcedureCode         VARCHAR(15)    NOT NULL,
        Modifier1             VARCHAR(2)     NULL,
        Modifier2             VARCHAR(2)     NULL,
        Modifier3             VARCHAR(2)     NULL,
        Modifier4             VARCHAR(2)     NULL,
        RevenueCode           VARCHAR(4)     NULL,             -- 837I only (SV201)
        ChargedAmount         DECIMAL(11,2)  NOT NULL,
        Units                 DECIMAL(11,3)  NOT NULL CONSTRAINT DF_ServiceLine_Units DEFAULT 1,
        UnitsBasis            CHAR(2)        NOT NULL CONSTRAINT DF_ServiceLine_UnitsBasis DEFAULT 'UN',  -- 'UN' units, 'MJ' minutes, etc.
        DiagnosisPointers     VARCHAR(30)    NULL,             -- e.g. '1:2' or '1:2:3:4'
        RenderingProviderNpi  CHAR(10)       NULL,
        CONSTRAINT PK_ServiceLine PRIMARY KEY CLUSTERED (ServiceLineId),
        CONSTRAINT FK_ServiceLine_Claim FOREIGN KEY (ClaimId)
            REFERENCES edi.Claim (ClaimId) ON DELETE CASCADE,
        CONSTRAINT UQ_ServiceLine_LineNumber UNIQUE (ClaimId, LineNumber),
        CONSTRAINT CK_ServiceLine_Charge CHECK (ChargedAmount >= 0),
        CONSTRAINT CK_ServiceLine_Units  CHECK (Units > 0)
    );

    CREATE INDEX IX_ServiceLine_ClaimId          ON edi.ServiceLine (ClaimId);
    CREATE INDEX IX_ServiceLine_ProcedureCode    ON edi.ServiceLine (ProcedureCode);
    CREATE INDEX IX_ServiceLine_ServiceDateStart ON edi.ServiceLine (ServiceDateStart);
END
GO

PRINT 'edi.Claim, edi.ClaimDiagnosis, edi.ServiceLine installed.';
GO
