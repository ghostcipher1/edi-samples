/* =============================================================================
   File          : 08_hl7_audit_dedup.sql
   Author        : Trent Adams
   Created       : 2025-09-29
   Target        : SQL Server 2019+
   Purpose       : (1) Field-shredding proc that explodes hl7.Segment rows into
                   hl7.Field rows after a message is persisted, and
                   (2) audit + dedup utilities used by the listener service to
                   make replay safe.

   Dependencies
   ------------
   * 07_hl7_message_ingestion.sql

   Design notes
   ------------
   We intentionally do not re-implement an HL7 parser inside T-SQL. The
   listener service (.NET) is the source of truth for parsing -- this script
   does the cheap, lossless decomposition only. Anything that requires real
   v2 grammar awareness (escape sequences, batch envelopes, custom Z-segments)
   stays in the listener and is written via the typed proc above.

   Change log
   ----------
   2025-09-29  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

/* -----------------------------------------------------------------------------
   hl7.usp_ShredFieldsForMessage
   -----------------------------------------------------------------------------
   Explodes each segment of a single message into hl7.Field rows. Idempotent:
   re-running for the same MessageId is a no-op (existing fields are not
   touched and no duplicate rows are inserted).

   Field separator handling
   ------------------------
   The field separator is whatever character appears at position 4 of MSH
   (always '|' in practice but the spec permits anything). We read it from
   hl7.Message rather than hard-coding so that a sender using an alternate
   separator does not break us. Repetition separator is read from MSH-2
   (the encoding-characters field). MSH itself is special-cased: MSH-1 is
   the field separator itself, MSH-2 is the encoding characters, then MSH-3
   onward are normal fields.
----------------------------------------------------------------------------- */
CREATE OR ALTER PROCEDURE hl7.usp_ShredFieldsForMessage
    @MessageId BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* Already shredded? Bail out cleanly. */
    IF EXISTS
    (
        SELECT 1
        FROM hl7.Field AS f
        INNER JOIN hl7.Segment AS s ON s.SegmentId = f.SegmentId
        WHERE s.MessageId = @MessageId
    )
    BEGIN
        RETURN 0;
    END

    DECLARE @FieldSeparator NCHAR(1), @RepetitionChar NCHAR(1);
    SELECT
        @FieldSeparator = FieldSeparator,
        /* Repetition separator is encoding-characters position 2 (index 1, zero-based). */
        @RepetitionChar = SUBSTRING(EncodingCharacters, 2, 1)
    FROM hl7.Message
    WHERE MessageId = @MessageId;

    BEGIN TRY
        BEGIN TRANSACTION;

        /* For MSH, the first two fields are special. We synthesize them
           explicitly so consumers can always read MSH-1 and MSH-2 from the
           same Field rows as any other segment. */
        INSERT INTO hl7.Field (SegmentId, FieldPosition, Repetition, Value)
        SELECT s.SegmentId, 1, 0, @FieldSeparator
        FROM hl7.Segment AS s
        WHERE s.MessageId = @MessageId AND s.SegmentCode = 'MSH';

        INSERT INTO hl7.Field (SegmentId, FieldPosition, Repetition, Value)
        SELECT s.SegmentId, 2, 0, m.EncodingCharacters
        FROM hl7.Segment AS s
        INNER JOIN hl7.Message AS m ON m.MessageId = s.MessageId
        WHERE s.MessageId = @MessageId AND s.SegmentCode = 'MSH';

        /* Normal segments: split on the field separator. For MSH, we start
           at position 3 (the spec-numbered MSH-3) because MSH-1 / MSH-2
           were synthesized above. For all other segments we start at
           position 1 (after the segment ID), which the split returns at
           ordinal index 2. */
        ;WITH RawFields AS
        (
            SELECT
                s.SegmentId,
                s.SegmentCode,
                ROW_NUMBER() OVER (PARTITION BY s.SegmentId ORDER BY (SELECT 1))
                                                                 AS SplitOrdinal,
                f.value                                          AS RawFieldValue
            FROM hl7.Segment AS s
            CROSS APPLY STRING_SPLIT(s.RawSegment, @FieldSeparator) AS f
            WHERE s.MessageId = @MessageId
        ),
        WithPosition AS
        (
            SELECT
                SegmentId,
                CASE WHEN SegmentCode = 'MSH'
                     THEN SplitOrdinal     /* MSH: split index 1 = 'MSH', skip; index 2 = MSH-2 already inserted -> need position - 0 */
                     ELSE SplitOrdinal - 1 /* others: split index 1 = segment ID, so position = split - 1 */
                END AS FieldPosition,
                RawFieldValue
            FROM RawFields
        )
        INSERT INTO hl7.Field (SegmentId, FieldPosition, Repetition, Value)
        SELECT
            wp.SegmentId,
            wp.FieldPosition,
            rep.Repetition,
            rep.Value
        FROM WithPosition AS wp
        CROSS APPLY
        (
            /* Repeating fields are separated by the repetition char (usually ~).
               Index in the split is the repetition number (0-based). */
            SELECT
                ROW_NUMBER() OVER (ORDER BY (SELECT 1)) - 1 AS Repetition,
                r.value                                     AS Value
            FROM STRING_SPLIT(wp.RawFieldValue, @RepetitionChar) AS r
        ) AS rep
        WHERE wp.FieldPosition >= 3   /* MSH-1/MSH-2 handled above; non-MSH starts at 1 anyway */
           OR wp.FieldPosition <= 0;  /* (no-op guard, kept for clarity) */

        COMMIT TRANSACTION;
        RETURN 0;
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0 ROLLBACK TRANSACTION;
        INSERT INTO edi.IngestionLog (LoadBatchId, Severity, Component, Message)
        SELECT m.LoadBatchId, 'Error', 'hl7.usp_ShredFieldsForMessage',
               CONCAT(N'Field shred failed for MessageId ', @MessageId, ': ', ERROR_MESSAGE())
          FROM hl7.Message AS m WHERE m.MessageId = @MessageId;
        THROW;
    END CATCH
END
GO

/* -----------------------------------------------------------------------------
   hl7.v_DuplicateMessages
   -----------------------------------------------------------------------------
   Surfaces messages that arrived with the same SHA-256 hash as an earlier
   message. The unique constraint on (sender, controlId) already blocks
   strict re-deliveries; this view catches the more interesting case where
   a sender re-emits the same content with a different control ID
   (typically due to a downstream retry loop misconfigured on their side).
----------------------------------------------------------------------------- */
CREATE OR ALTER VIEW hl7.v_DuplicateMessages
AS
WITH HashCounts AS
(
    SELECT RowHash, COUNT(*) AS Occurrences, MIN(MessageId) AS FirstMessageId
      FROM hl7.Message
     GROUP BY RowHash
    HAVING COUNT(*) > 1
)
SELECT
    m.MessageId,
    h.FirstMessageId,
    h.Occurrences,
    m.SendingApplication,
    m.SendingFacility,
    m.MessageControlId,
    m.MessageType,
    m.TriggerEvent,
    m.ReceivedAtUtc
FROM hl7.Message    AS m
INNER JOIN HashCounts AS h ON h.RowHash = m.RowHash
WHERE m.MessageId <> h.FirstMessageId;
GO

/* -----------------------------------------------------------------------------
   hl7.AuditEvent
   -----------------------------------------------------------------------------
   Append-only audit trail for any non-trivial action taken against a stored
   HL7 message (acknowledged, re-broadcast, exported to PHI store, purged).
   Required by our HIPAA retention policy -- the table is configured for
   7-year retention via a separate maintenance job (not in source control).
----------------------------------------------------------------------------- */
IF OBJECT_ID(N'hl7.AuditEvent', N'U') IS NULL
BEGIN
    CREATE TABLE hl7.AuditEvent
    (
        AuditEventId   BIGINT          IDENTITY(1,1) NOT NULL,
        MessageId      BIGINT          NOT NULL,
        EventCode      VARCHAR(32)     NOT NULL,
        EventActor     NVARCHAR(128)   NOT NULL,           -- service principal or windows account
        Detail         NVARCHAR(MAX)   NULL,
        OccurredAtUtc  DATETIME2(3)    NOT NULL CONSTRAINT DF_HL7AuditEvent_OccurredAtUtc DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_HL7AuditEvent PRIMARY KEY CLUSTERED (AuditEventId),
        CONSTRAINT FK_HL7AuditEvent_Message FOREIGN KEY (MessageId)
            REFERENCES hl7.Message (MessageId)
    );

    CREATE INDEX IX_HL7AuditEvent_MessageId ON hl7.AuditEvent (MessageId);
    CREATE INDEX IX_HL7AuditEvent_OccurredAtUtc ON hl7.AuditEvent (OccurredAtUtc DESC) INCLUDE (EventCode, EventActor);
END
GO

PRINT 'HL7 dedup view and audit table installed.';
GO
