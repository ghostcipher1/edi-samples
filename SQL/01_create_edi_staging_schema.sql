/* =============================================================================
   File          : 01_create_edi_staging_schema.sql
   Author        : Trent Adams
   Created       : 2025-01-22
   Target        : SQL Server 2019+ (also compatible with Azure SQL DB)
   Purpose       : Bootstrap the database schemas, envelope-level tables, and
                   ingestion audit log used by every downstream EDI loader in
                   this repository.

   Scope
   -----
   This script is intentionally lightweight and dependency-free. It must run
   cleanly on an empty database and must be safe to re-run (idempotent). Other
   scripts in the SQL/ directory assume the objects created here already exist.

   Schemas
   -------
   edi   Staging / parsed EDI artifacts (ISA, GS, ST envelopes; parsed claims).
   ref   Reference / lookup data (payer master, CARC/RARC codes, etc).
   rpt   Reporting views and procs consumed by BI / downstream readers.

   Conventions
   -----------
   * Primary keys are BIGINT IDENTITY columns named `<TableName>Id`.
   * Every table carries `LoadBatchId`, `SourceFileName`, `IngestedAtUtc`, and
     `RowHash` columns so that re-ingestion is idempotent and traceable.
   * Foreign keys are named `FK_<child>_<parent>` and indexed on the child.
   * All datetime columns store UTC. The `_Utc` suffix is mandatory.

   Change log
   ----------
   2025-01-22  TA  Initial commit. Schemas + envelope + audit log.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* ---- Schemas ------------------------------------------------------------- */
IF SCHEMA_ID(N'edi') IS NULL EXEC(N'CREATE SCHEMA edi AUTHORIZATION dbo;');
IF SCHEMA_ID(N'ref') IS NULL EXEC(N'CREATE SCHEMA [ref] AUTHORIZATION dbo;');
IF SCHEMA_ID(N'rpt') IS NULL EXEC(N'CREATE SCHEMA rpt AUTHORIZATION dbo;');
GO

/* -----------------------------------------------------------------------------
   edi.LoadBatch
   -----------------------------------------------------------------------------
   One row per inbound file. Acts as the parent for every parsed envelope and
   transaction row so we can trace any record back to the file (and SFTP drop)
   it came from. Status transitions: Received -> Parsing -> Loaded | Failed.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.LoadBatch', N'U') IS NULL
BEGIN
    CREATE TABLE edi.LoadBatch
    (
        LoadBatchId       BIGINT          IDENTITY(1,1) NOT NULL,
        SourceFileName    NVARCHAR(260)   NOT NULL,
        SourceFileSha256  CHAR(64)        NOT NULL,
        TransactionFamily VARCHAR(8)      NOT NULL,           -- '837P','835','270','HL7-ADT', etc.
        ReceivedAtUtc     DATETIME2(3)    NOT NULL CONSTRAINT DF_LoadBatch_ReceivedAtUtc DEFAULT SYSUTCDATETIME(),
        StartedAtUtc      DATETIME2(3)    NULL,
        CompletedAtUtc    DATETIME2(3)    NULL,
        Status            VARCHAR(16)     NOT NULL CONSTRAINT DF_LoadBatch_Status DEFAULT 'Received',
        ErrorMessage      NVARCHAR(2000)  NULL,
        RowsLoaded        INT             NOT NULL CONSTRAINT DF_LoadBatch_RowsLoaded DEFAULT 0,
        CONSTRAINT PK_LoadBatch PRIMARY KEY CLUSTERED (LoadBatchId),
        CONSTRAINT UQ_LoadBatch_FileSha UNIQUE (SourceFileSha256),
        CONSTRAINT CK_LoadBatch_Status CHECK (Status IN ('Received','Parsing','Loaded','Failed','Skipped'))
    );

    CREATE INDEX IX_LoadBatch_ReceivedAtUtc ON edi.LoadBatch (ReceivedAtUtc DESC) INCLUDE (Status, TransactionFamily);
END
GO

/* -----------------------------------------------------------------------------
   edi.Interchange (ISA / IEA)
   -----------------------------------------------------------------------------
   One row per X12 ISA envelope inside a LoadBatch. A single file may contain
   multiple ISA envelopes (rare in healthcare but legal), which is why this is
   a child of LoadBatch rather than 1:1 with it.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.Interchange', N'U') IS NULL
BEGIN
    CREATE TABLE edi.Interchange
    (
        InterchangeId            BIGINT        IDENTITY(1,1) NOT NULL,
        LoadBatchId              BIGINT        NOT NULL,
        SenderQualifier          CHAR(2)       NOT NULL,
        SenderId                 CHAR(15)      NOT NULL,
        ReceiverQualifier        CHAR(2)       NOT NULL,
        ReceiverId               CHAR(15)      NOT NULL,
        InterchangeDate          DATE          NOT NULL,
        InterchangeTime          TIME(0)       NOT NULL,
        InterchangeControlNumber CHAR(9)       NOT NULL,
        UsageIndicator           CHAR(1)       NOT NULL,      -- 'P' production, 'T' test
        VersionRelease           CHAR(5)       NOT NULL,      -- '00501'
        IngestedAtUtc            DATETIME2(3)  NOT NULL CONSTRAINT DF_Interchange_IngestedAtUtc DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_Interchange PRIMARY KEY CLUSTERED (InterchangeId),
        CONSTRAINT FK_Interchange_LoadBatch FOREIGN KEY (LoadBatchId)
            REFERENCES edi.LoadBatch (LoadBatchId),
        CONSTRAINT CK_Interchange_Usage CHECK (UsageIndicator IN ('P','T'))
    );

    CREATE INDEX IX_Interchange_LoadBatchId ON edi.Interchange (LoadBatchId);
    CREATE INDEX IX_Interchange_Sender_Date ON edi.Interchange (SenderId, InterchangeDate);
END
GO

/* -----------------------------------------------------------------------------
   edi.FunctionalGroup (GS / GE)
   -----------------------------------------------------------------------------
   One per GS envelope. A GS group bundles transactions of the same functional
   identifier (HC = health care claim, HP = payment, HB = benefit response).
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.FunctionalGroup', N'U') IS NULL
BEGIN
    CREATE TABLE edi.FunctionalGroup
    (
        FunctionalGroupId      BIGINT        IDENTITY(1,1) NOT NULL,
        InterchangeId          BIGINT        NOT NULL,
        FunctionalIdCode       CHAR(2)       NOT NULL,       -- 'HC','HP','HB','HR','HN','HI','HS','BE','RA','FA'
        ApplicationSenderCode  VARCHAR(15)   NOT NULL,
        ApplicationReceiverCode VARCHAR(15)  NOT NULL,
        GroupDate              DATE          NOT NULL,
        GroupTime              TIME(0)       NOT NULL,
        GroupControlNumber     INT           NOT NULL,
        VersionReleaseIndustry VARCHAR(12)   NOT NULL,        -- '005010X222A1'
        CONSTRAINT PK_FunctionalGroup PRIMARY KEY CLUSTERED (FunctionalGroupId),
        CONSTRAINT FK_FunctionalGroup_Interchange FOREIGN KEY (InterchangeId)
            REFERENCES edi.Interchange (InterchangeId)
    );

    CREATE INDEX IX_FunctionalGroup_InterchangeId ON edi.FunctionalGroup (InterchangeId);
END
GO

/* -----------------------------------------------------------------------------
   edi.TransactionSet (ST / SE)
   -----------------------------------------------------------------------------
   One per ST envelope. This is the natural grain for "one claim file", "one
   ERA", etc. Downstream tables (Claim, RemittanceAdvice, EligibilityRequest)
   all reference a TransactionSetId here.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.TransactionSet', N'U') IS NULL
BEGIN
    CREATE TABLE edi.TransactionSet
    (
        TransactionSetId          BIGINT        IDENTITY(1,1) NOT NULL,
        FunctionalGroupId         BIGINT        NOT NULL,
        TransactionSetIdentifier  CHAR(3)       NOT NULL,    -- '837','835','270','271','276','277','278','820','834','999'
        TransactionSetControlNum  CHAR(9)       NOT NULL,
        ImplementationConvention  VARCHAR(20)   NULL,         -- '005010X222A1' (per ST03)
        SegmentCount              INT           NULL,
        IngestedAtUtc             DATETIME2(3)  NOT NULL CONSTRAINT DF_TransactionSet_IngestedAtUtc DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_TransactionSet PRIMARY KEY CLUSTERED (TransactionSetId),
        CONSTRAINT FK_TransactionSet_FunctionalGroup FOREIGN KEY (FunctionalGroupId)
            REFERENCES edi.FunctionalGroup (FunctionalGroupId)
    );

    CREATE INDEX IX_TransactionSet_FunctionalGroupId ON edi.TransactionSet (FunctionalGroupId);
    CREATE INDEX IX_TransactionSet_Identifier ON edi.TransactionSet (TransactionSetIdentifier);
END
GO

/* -----------------------------------------------------------------------------
   edi.IngestionLog
   -----------------------------------------------------------------------------
   Append-only structured log written by every loader. Severity is one of
   'Info','Warn','Error'. Loaders should write Warn rows for recoverable
   issues (unknown payer ID, missing optional segment) and Error rows for
   anything that aborts the load.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'edi.IngestionLog', N'U') IS NULL
BEGIN
    CREATE TABLE edi.IngestionLog
    (
        IngestionLogId  BIGINT        IDENTITY(1,1) NOT NULL,
        LoadBatchId     BIGINT        NULL,
        Severity        VARCHAR(8)    NOT NULL,
        Component       VARCHAR(64)   NOT NULL,    -- e.g. 'usp_Load837Claim', 'usp_Load835Remit'
        Message         NVARCHAR(2000) NOT NULL,
        SegmentRef      VARCHAR(64)   NULL,        -- e.g. 'CLM*PAT250605' for traceability
        LoggedAtUtc     DATETIME2(3)  NOT NULL CONSTRAINT DF_IngestionLog_LoggedAtUtc DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_IngestionLog PRIMARY KEY CLUSTERED (IngestionLogId),
        CONSTRAINT FK_IngestionLog_LoadBatch FOREIGN KEY (LoadBatchId)
            REFERENCES edi.LoadBatch (LoadBatchId),
        CONSTRAINT CK_IngestionLog_Severity CHECK (Severity IN ('Info','Warn','Error'))
    );

    CREATE INDEX IX_IngestionLog_LoadBatchId_Severity
        ON edi.IngestionLog (LoadBatchId, Severity)
        INCLUDE (LoggedAtUtc, Component);
END
GO

PRINT 'edi/ref/rpt schemas and envelope tables installed.';
GO
