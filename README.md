# edi-samples

Reference repository of HIPAA X12 EDI and HL7 v2.x sample messages, plus
companion T-SQL scripts for staging, loading, and reporting on the parsed data.

Intended as a learning / interview-prep / onboarding reference. All identifiers,
names, NPIs, member IDs, and dollar amounts in the sample messages are
fabricated.

## Layout

```
X12/    HIPAA X12 transaction samples (270/271, 276/277, 278, 820, 834, 835, 837P/I/D, 999, TA1)
HL7/    HL7 v2.x message samples (ADT, ORM, ORU, SIU, MDM, ACK, MFN)
SQL/    T-SQL scripts: staging schema, load procs, indexes, reference data, analytics views
```

## Conventions

- X12 samples use the `~` segment terminator, `*` element separator, and `:`
  component separator. Each file ends with a newline for readability.
- HL7 samples are pipe-delimited per the v2.x standard (`|^~\&`) and use
  `<CR>` segment terminators when consumed by interface engines. Sample files
  here use newline terminators so they're easy to inspect in an editor.
- T-SQL scripts target SQL Server 2019+. Each script is idempotent where
  practical (`IF NOT EXISTS` / `CREATE OR ALTER`).
