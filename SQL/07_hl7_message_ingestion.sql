/* =============================================================================
   File          : 07_hl7_message_ingestion.sql
   Author        : Trent Adams
   Created       : 2025-07-14
   Target        : SQL Server 2019+
   Purpose       : Persist HL7 v2.x messages received from upstream interface
                   engines. The schema is intentionally generic over message
                   type (ADT, ORM, ORU, SIU, MDM, MFN, ACK) -- domain-specific
                   projections (Patient, Encounter, Order, Result) are
                   produced downstream.

   Why generic, not per-segment tables
   -----------------------------------
   Per-segment tables (PID, PV1, OBR, OBX, ...) look attractive on a
   whiteboard but in practice they cement v2.5.1 assumptions into the
   database. Hospitals send a mix of 2.3, 2.3.1, 2.4, 2.5, and 2.5.1; field
   counts and component depths drift. The generic shape used here:
     * stores the raw message text (lossless) for legal/audit retention,
     * stores each segment as a row with the segment ID and ordinal position,
     * stores each field of each segment as its raw delimited text.
   Downstream projections do the typed parsing and tolerate version drift.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql

   Change log
   ----------
   2025-07-14  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

IF SCHEMA_ID(N'hl7') IS NULL EXEC(N'CREATE SCHEMA hl7 AUTHORIZATION dbo;');
GO

/* -----------------------------------------------------------------------------
   hl7.Message
   -----------------------------------------------------------------------------
   One row per inbound HL7 message. RawMessage stores the original payload as
   it was received from the sending application (including non-printable
   characters where the engine forwarded them). This is the legal-of-record
   row -- everything else can be rebuilt from it.
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'hl7.Message', N'U') IS NULL
BEGIN
    CREATE TABLE hl7.Message
    (
        MessageId           BIGINT          IDENTITY(1,1) NOT NULL,
        LoadBatchId         BIGINT          NULL,
        SendingApplication  NVARCHAR(180)   NOT NULL,    -- MSH-3
        SendingFacility     NVARCHAR(180)   NOT NULL,    -- MSH-4
        ReceivingApplication NVARCHAR(180)  NOT NULL,    -- MSH-5
        ReceivingFacility   NVARCHAR(180)   NOT NULL,    -- MSH-6
        MessageTimestamp    DATETIME2(0)    NOT NULL,    -- MSH-7
        MessageType         VARCHAR(10)     NOT NULL,    -- e.g. 'ADT'
        TriggerEvent        VARCHAR(10)     NOT NULL,    -- e.g. 'A01'
        MessageStructure    VARCHAR(30)     NULL,        -- e.g. 'ADT_A01'
        MessageControlId    VARCHAR(199)    NOT NULL,    -- MSH-10 (idempotency key per sender)
        ProcessingId        CHAR(1)         NOT NULL,    -- 'P','T','D'
        VersionId           VARCHAR(8)      NOT NULL,    -- '2.3','2.5.1', etc.
        FieldSeparator      CHAR(1)         NOT NULL CONSTRAINT DF_HL7Message_FieldSeparator DEFAULT '|',
        EncodingCharacters  CHAR(4)         NOT NULL CONSTRAINT DF_HL7Message_EncodingChars DEFAULT '^~\&',
        RawMessage          NVARCHAR(MAX)   NOT NULL,
        RowHash             CHAR(64)        NOT NULL,    -- SHA-256 of RawMessage
        ReceivedAtUtc       DATETIME2(3)    NOT NULL CONSTRAINT DF_HL7Message_ReceivedAtUtc DEFAULT SYSUTCDATETIME(),
        AcknowledgedAtUtc   DATETIME2(3)    NULL,
        CONSTRAINT PK_HL7Message PRIMARY KEY CLUSTERED (MessageId),
        CONSTRAINT FK_HL7Message_LoadBatch FOREIGN KEY (LoadBatchId)
            REFERENCES edi.LoadBatch (LoadBatchId),
        CONSTRAINT UQ_HL7Message_Dedup UNIQUE (SendingApplication, SendingFacility, MessageControlId)
    );

    CREATE INDEX IX_HL7Message_TypeEvent      ON hl7.Message (MessageType, TriggerEvent);
    CREATE INDEX IX_HL7Message_MsgTs          ON hl7.Message (MessageTimestamp DESC);
    CREATE INDEX IX_HL7Message_ReceivedAtUtc  ON hl7.Message (ReceivedAtUtc DESC);
    CREATE INDEX IX_HL7Message_RowHash        ON hl7.Message (RowHash);
END
GO

/* -----------------------------------------------------------------------------
   hl7.Segment
   -----------------------------------------------------------------------------
   One row per segment line within a message. Ordinal preserves wire order;
   the parser writes segments as it sees them (do not rely on segment ID
   alone -- repeating segments like NK1, DG1, OBX share IDs).
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'hl7.Segment', N'U') IS NULL
BEGIN
    CREATE TABLE hl7.Segment
    (
        SegmentId   BIGINT         IDENTITY(1,1) NOT NULL,
        MessageId   BIGINT         NOT NULL,
        Ordinal     INT            NOT NULL,
        SegmentCode CHAR(3)        NOT NULL,    -- 'MSH','EVN','PID','PV1','OBX',...
        RawSegment  NVARCHAR(MAX)  NOT NULL,
        CONSTRAINT PK_HL7Segment PRIMARY KEY CLUSTERED (SegmentId),
        CONSTRAINT FK_HL7Segment_Message FOREIGN KEY (MessageId)
            REFERENCES hl7.Message (MessageId) ON DELETE CASCADE,
        CONSTRAINT UQ_HL7Segment_Ordinal UNIQUE (MessageId, Ordinal)
    );

    CREATE INDEX IX_HL7Segment_MessageId_SegCode
        ON hl7.Segment (MessageId, SegmentCode);
END
GO

/* -----------------------------------------------------------------------------
   hl7.Field
   -----------------------------------------------------------------------------
   One row per non-empty field within a segment. Stored as raw text so the
   component / subcomponent / repetition delimiters from the message header
   apply transparently. Field 0 is the segment ID; field 1 is the first
   data field. (HL7 numbers MSH fields starting at 1 with MSH-1 being the
   field separator itself; this table follows that convention.)
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'hl7.Field', N'U') IS NULL
BEGIN
    CREATE TABLE hl7.Field
    (
        FieldId        BIGINT         IDENTITY(1,1) NOT NULL,
        SegmentId      BIGINT         NOT NULL,
        FieldPosition  SMALLINT       NOT NULL,
        Repetition     SMALLINT       NOT NULL CONSTRAINT DF_HL7Field_Repetition DEFAULT 0,
        Value          NVARCHAR(MAX)  NOT NULL,
        CONSTRAINT PK_HL7Field PRIMARY KEY CLUSTERED (FieldId),
        CONSTRAINT FK_HL7Field_Segment FOREIGN KEY (SegmentId)
            REFERENCES hl7.Segment (SegmentId) ON DELETE CASCADE,
        CONSTRAINT UQ_HL7Field_Position UNIQUE (SegmentId, FieldPosition, Repetition)
    );
END
GO

/* -----------------------------------------------------------------------------
   hl7.usp_PersistMessage
   -----------------------------------------------------------------------------
   Single entry point for the listener service. Accepts the parsed header +
   the raw payload and inserts everything in a single transaction. The
   segment and field rows are produced via STRING_SPLIT on the raw payload
   using the carriage-return segment terminator, which is what HL7 v2 LLP
   actually puts on the wire (we normalize CR/LF to CR in the listener
   before calling).
----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hl7.usp_PersistMessage
    @LoadBatchId          BIGINT,
    @SendingApplication   NVARCHAR(180),
    @SendingFacility      NVARCHAR(180),
    @ReceivingApplication NVARCHAR(180),
    @ReceivingFacility    NVARCHAR(180),
    @MessageTimestamp     DATETIME2(0),
    @MessageType          VARCHAR(10),
    @TriggerEvent         VARCHAR(10),
    @MessageStructure     VARCHAR(30),
    @MessageControlId     VARCHAR(199),
    @ProcessingId         CHAR(1),
    @VersionId            VARCHAR(8),
    @RawMessage           NVARCHAR(MAX),
    @MessageId            BIGINT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* HL7 v2 uses ASCII 13 (CR) as the segment terminator. Some senders are
       sloppy and use CRLF; the listener normalizes to CR before calling us.
       If a sender ever forwards bare LF we want to fail loudly here, not
       silently treat the whole message as one segment. */
    IF CHARINDEX(NCHAR(13), @RawMessage) = 0 AND CHARINDEX(NCHAR(10), @RawMessage) > 0
    BEGIN
        RAISERROR (N'HL7 payload contains LF but no CR; listener normalization failed.', 16, 1);
        RETURN 50101;
    END

    DECLARE @RowHash CHAR(64) =
        CONVERT(CHAR(64), HASHBYTES('SHA2_256', @RawMessage), 2);

    /* Dedup: same control ID from the same sender = same message. */
    SELECT @MessageId = MessageId
    FROM hl7.Message
    WHERE SendingApplication = @SendingApplication
      AND SendingFacility = @SendingFacility
      AND MessageControlId = @MessageControlId;

    IF @MessageId IS NOT NULL
    BEGIN
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message, SegmentRef)
        VALUES (@LoadBatchId, 'Info', 'hl7.usp_PersistMessage',
                CONCAT('Duplicate HL7 message ignored (existing MessageId=', @MessageId, ')'),
                @MessageControlId);
        RETURN 1;
    END

    BEGIN TRY
        BEGIN TRANSACTION;

        INSERT INTO hl7.Message
        (
            LoadBatchId, SendingApplication, SendingFacility,
            ReceivingApplication, ReceivingFacility,
            MessageTimestamp, MessageType, TriggerEvent, MessageStructure,
            MessageControlId, ProcessingId, VersionId,
            RawMessage, RowHash
        )
        VALUES
        (
            @LoadBatchId, @SendingApplication, @SendingFacility,
            @ReceivingApplication, @ReceivingFacility,
            @MessageTimestamp, @MessageType, @TriggerEvent, @MessageStructure,
            @MessageControlId, @ProcessingId, @VersionId,
            @RawMessage, @RowHash
        );

        SET @MessageId = SCOPE_IDENTITY();

        ;WITH SegmentsCte AS
        (
            SELECT
                ROW_NUMBER() OVER (ORDER BY (SELECT 1))      AS Ordinal,
                LEFT(s.value, 3)                             AS SegmentCode,
                s.value                                      AS RawSegment
            FROM STRING_SPLIT(@RawMessage, NCHAR(13))        AS s
            WHERE LEN(s.value) >= 3
        )
        INSERT INTO hl7.Segment (MessageId, Ordinal, SegmentCode, RawSegment)
        SELECT @MessageId, Ordinal, SegmentCode, RawSegment FROM SegmentsCte;

        /* Field shredding deferred to a separate proc to keep this short --
           see hl7.usp_ShredFieldsForMessage in script 08. */

        COMMIT TRANSACTION;
        RETURN 0;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message)
        VALUES (@LoadBatchId, 'Error', 'hl7.usp_PersistMessage',
                CONCAT(N'Persist failed: ', ERROR_MESSAGE()));
        THROW;
    END CATCH
END
GO

PRINT 'HL7 ingestion schema installed.';
GO
