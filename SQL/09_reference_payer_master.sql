/* =============================================================================
   File          : 09_reference_payer_master.sql
   Author        : Trent Adams
   Created       : 2026-02-09
   Target        : SQL Server 2019+
   Purpose       : Reference table mapping payer identifiers (the strings that
                   show up in ISA08 / GS03 / NM1*PR on inbound EDI) to a
                   stable internal payer key with a human-readable name, claim
                   filing indicator hint, and routing notes.

   Why this exists
   ---------------
   Payer IDs in the wild are messy. The "BCBS of Texas" payer ID is BCBSTX001
   on some clearinghouses, 84980 on Availity, and SB840 in the legacy WPS
   feed. Codifying the equivalence in source-control makes the EDI loaders
   deterministic and lets analytics roll up by canonical payer.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql

   Maintenance
   -----------
   This table is the source of truth for payer routing; add a row before
   onboarding a new payer rather than relying on the loader to "discover"
   one. The MERGE block at the bottom is the idempotent seed.

   Change log
   ----------
   2026-02-09  TA  Initial commit. Seeded with ~25 most common US payers
                   plus the clearinghouse aliases we currently route.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

IF OBJECT_ID(N'ref.Payer', N'U') IS NULL
BEGIN
    CREATE TABLE [ref].Payer
    (
        PayerKey               INT             IDENTITY(1,1) NOT NULL,
        CanonicalPayerName     NVARCHAR(120)   NOT NULL,
        PayerCategory          VARCHAR(20)     NOT NULL,    -- 'Commercial','BCBS','Medicare','Medicaid','TRICARE','VA','Workers Comp','Dental','Vision'
        ClaimFilingIndicator   VARCHAR(2)      NOT NULL,    -- maps to CLP06 expected value
        StateOfDomicile        CHAR(2)         NULL,
        IsActive               BIT             NOT NULL CONSTRAINT DF_Payer_IsActive DEFAULT 1,
        Notes                  NVARCHAR(400)   NULL,
        EffectiveFrom          DATE            NOT NULL CONSTRAINT DF_Payer_EffectiveFrom DEFAULT '1900-01-01',
        EffectiveTo            DATE            NOT NULL CONSTRAINT DF_Payer_EffectiveTo DEFAULT '9999-12-31',
        CONSTRAINT PK_Payer PRIMARY KEY CLUSTERED (PayerKey),
        CONSTRAINT UQ_Payer_CanonicalName UNIQUE (CanonicalPayerName),
        CONSTRAINT CK_Payer_FilingIndicator CHECK
            (ClaimFilingIndicator IN ('09','10','11','12','13','14','15','16','17','AM','BL','CH','CI','DS','FI','HM','LM','MA','MB','MC','OF','TV','VA','WC','ZZ'))
    );

    CREATE INDEX IX_Payer_Category ON [ref].Payer (PayerCategory) INCLUDE (CanonicalPayerName);
END
GO

IF OBJECT_ID(N'ref.PayerAlias', N'U') IS NULL
BEGIN
    CREATE TABLE [ref].PayerAlias
    (
        PayerAliasId     INT            IDENTITY(1,1) NOT NULL,
        PayerKey         INT            NOT NULL,
        AliasPayerId     VARCHAR(50)    NOT NULL,    -- value as it appears in inbound EDI (ISA08, NM1*PR-09, etc.)
        AliasSource      VARCHAR(40)    NOT NULL,    -- clearinghouse / partner that uses this alias
        AliasTransaction VARCHAR(8)     NULL,        -- '837','835','270', or NULL for any
        CONSTRAINT PK_PayerAlias PRIMARY KEY CLUSTERED (PayerAliasId),
        CONSTRAINT FK_PayerAlias_Payer FOREIGN KEY (PayerKey)
            REFERENCES [ref].Payer (PayerKey),
        CONSTRAINT UQ_PayerAlias_Lookup UNIQUE (AliasPayerId, AliasSource, AliasTransaction)
    );

    CREATE INDEX IX_PayerAlias_AliasPayerId ON [ref].PayerAlias (AliasPayerId);
END
GO

/* -----------------------------------------------------------------------------
   Seed the canonical payer list. MERGE is idempotent and preserves PayerKey
   identity values across re-runs (important: PayerKey is referenced as a
   foreign key in downstream warehouse tables).
----------------------------------------------------------------------------- */
;WITH CanonicalPayers (CanonicalPayerName, PayerCategory, ClaimFilingIndicator, StateOfDomicile, Notes) AS
(
    SELECT v.CanonicalPayerName, v.PayerCategory, v.ClaimFilingIndicator, v.StateOfDomicile, v.Notes
    FROM (VALUES
        (N'Aetna',                                'Commercial', 'CI', NULL, N'Submit through Availity for fastest adjudication.'),
        (N'Anthem BCBS',                          'BCBS',       'BL', NULL, N'Multi-state BCBS plan.'),
        (N'Blue Cross Blue Shield of Texas',      'BCBS',       'BL', 'TX', N'HCSC family.'),
        (N'Blue Cross Blue Shield of Illinois',   'BCBS',       'BL', 'IL', N'HCSC family.'),
        (N'Blue Shield of California',            'BCBS',       'BL', 'CA', NULL),
        (N'CareSource',                           'Medicaid',   'MC', 'OH', NULL),
        (N'Centene / Ambetter',                   'Commercial', 'CI', NULL, N'Multi-state exchange plan.'),
        (N'Cigna',                                'Commercial', 'CI', NULL, NULL),
        (N'CMS Medicare Part A',                  'Medicare',   'MA', NULL, N'Submitted through Fiscal Intermediary (FI/MAC).'),
        (N'CMS Medicare Part B',                  'Medicare',   'MB', NULL, N'Submitted through Part B MAC.'),
        (N'Delta Dental of Texas',                'Dental',     'CI', 'TX', NULL),
        (N'Delta Dental of California',           'Dental',     'CI', 'CA', NULL),
        (N'Humana',                               'Commercial', 'CI', NULL, NULL),
        (N'Humana Medicare Advantage',            'Medicare',   '16', NULL, N'CLP06 = 16 (HMO Medicare Risk).'),
        (N'Kaiser Permanente',                    'Commercial', 'HM', 'CA', NULL),
        (N'Medi-Cal',                             'Medicaid',   'MC', 'CA', NULL),
        (N'Molina Healthcare',                    'Medicaid',   'MC', NULL, N'Multi-state Medicaid managed care.'),
        (N'Optum / UnitedHealthcare',             'Commercial', 'CI', NULL, NULL),
        (N'Texas Medicaid (TMHP)',                'Medicaid',   'MC', 'TX', NULL),
        (N'TRICARE West',                         'TRICARE',    'CH', NULL, N'Administered by HealthNet.'),
        (N'United Healthcare Community Plan',     'Medicaid',   'MC', NULL, NULL),
        (N'United Healthcare Commercial',         'Commercial', 'CI', NULL, NULL),
        (N'VSP',                                  'Vision',     'CI', NULL, NULL),
        (N'Wellpoint / Anthem',                   'Commercial', 'BL', NULL, NULL),
        (N'Veterans Affairs (CCN)',               'VA',         'VA', NULL, N'Community Care Network. 837P only.')
    ) AS v(CanonicalPayerName, PayerCategory, ClaimFilingIndicator, StateOfDomicile, Notes)
)
MERGE [ref].Payer AS target
USING CanonicalPayers AS source
   ON target.CanonicalPayerName = source.CanonicalPayerName
WHEN MATCHED AND
     ( target.PayerCategory <> source.PayerCategory
       OR target.ClaimFilingIndicator <> source.ClaimFilingIndicator
       OR ISNULL(target.StateOfDomicile,'') <> ISNULL(source.StateOfDomicile,'')
       OR ISNULL(target.Notes,'') <> ISNULL(source.Notes,'') )
THEN UPDATE SET
       PayerCategory        = source.PayerCategory,
       ClaimFilingIndicator = source.ClaimFilingIndicator,
       StateOfDomicile      = source.StateOfDomicile,
       Notes                = source.Notes
WHEN NOT MATCHED BY TARGET
THEN INSERT (CanonicalPayerName, PayerCategory, ClaimFilingIndicator, StateOfDomicile, Notes)
     VALUES (source.CanonicalPayerName, source.PayerCategory, source.ClaimFilingIndicator,
             source.StateOfDomicile, source.Notes);
GO

/* Seed the most common clearinghouse aliases. */
;WITH Aliases (CanonicalPayerName, AliasPayerId, AliasSource, AliasTransaction) AS
(
    SELECT v.CanonicalPayerName, v.AliasPayerId, v.AliasSource, v.AliasTransaction
    FROM (VALUES
        (N'Blue Cross Blue Shield of Texas',  'BCBSTX001', 'Direct',   NULL),
        (N'Blue Cross Blue Shield of Texas',  '84980',     'Availity', NULL),
        (N'Blue Cross Blue Shield of Texas',  'SB840',     'WPS',      NULL),
        (N'Blue Cross Blue Shield of Illinois','621',      'Availity', NULL),
        (N'Aetna',                            '60054',     'Availity', NULL),
        (N'Aetna',                            'AETNA00',   'Direct',   NULL),
        (N'Cigna',                            '62308',     'Availity', NULL),
        (N'United Healthcare Commercial',     '87726',     'Optum',    NULL),
        (N'United Healthcare Commercial',     'UHC001',    'Direct',   NULL),
        (N'CMS Medicare Part B',              'NMP-PARTB', 'Novitas',  '837'),
        (N'CMS Medicare Part B',              'NMP-PARTB-ERA','Novitas','835'),
        (N'Delta Dental of Texas',            'DENTALDX01','Direct',   NULL),
        (N'Texas Medicaid (TMHP)',            'TMHP001',   'Direct',   NULL),
        (N'Humana',                           '61101',     'Availity', NULL),
        (N'Kaiser Permanente',                'KAIPERM',   'Direct',   'CA')
    ) AS v(CanonicalPayerName, AliasPayerId, AliasSource, AliasTransaction)
)
MERGE [ref].PayerAlias AS target
USING (
    SELECT a.CanonicalPayerName, a.AliasPayerId, a.AliasSource, a.AliasTransaction, p.PayerKey
      FROM Aliases AS a
      INNER JOIN [ref].Payer AS p ON p.CanonicalPayerName = a.CanonicalPayerName
) AS source
   ON target.AliasPayerId = source.AliasPayerId
  AND target.AliasSource  = source.AliasSource
  AND ISNULL(target.AliasTransaction,'_') = ISNULL(source.AliasTransaction,'_')
WHEN NOT MATCHED BY TARGET
THEN INSERT (PayerKey, AliasPayerId, AliasSource, AliasTransaction)
     VALUES (source.PayerKey, source.AliasPayerId, source.AliasSource, source.AliasTransaction);
GO

PRINT 'ref.Payer + ref.PayerAlias installed and seeded.';
GO
