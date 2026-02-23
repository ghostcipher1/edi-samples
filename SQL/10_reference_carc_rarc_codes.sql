/* =============================================================================
   File          : 10_reference_carc_rarc_codes.sql
   Author        : Trent Adams
   Created       : 2026-02-23
   Target        : SQL Server 2019+
   Purpose       : Reference data for Claim Adjustment Reason Codes (CARC,
                   maintained by X12) and Remittance Advice Remark Codes
                   (RARC, maintained by CMS). Both code sets are referenced
                   by edi.ClaimAdjustment and are required for any human-
                   readable denial reporting.

   Dependencies
   ------------
   * 01_create_edi_staging_schema.sql

   Maintenance
   -----------
   CARC: refreshed by X12 three times per year (Jan/Jun/Nov). RARC: refreshed
   by CMS quarterly. Both are downloadable from x12.org and wpc-edi.com,
   respectively. The seed below contains the high-frequency subset that
   covers ~90% of denials we see in practice; the rest are loaded from a
   nightly job (not in source control).

   Change log
   ----------
   2026-02-23  TA  Initial commit.
   ========================================================================= */

SET NOCOUNT ON;
SET XACT_ABORT ON;
GO

IF OBJECT_ID(N'ref.AdjustmentReasonCode', N'U') IS NULL
BEGIN
    CREATE TABLE [ref].AdjustmentReasonCode
    (
        AdjustmentReasonCode  VARCHAR(5)     NOT NULL,
        Description           NVARCHAR(400)  NOT NULL,
        AdjustmentCategory    VARCHAR(30)    NOT NULL,   -- 'Coding','Coverage','Bundling','Coordination','Patient','Documentation','Pricing','Authorization','Other'
        IsDenial              BIT            NOT NULL,
        EffectiveFrom         DATE           NOT NULL CONSTRAINT DF_CARC_EffectiveFrom DEFAULT '1900-01-01',
        EffectiveTo           DATE           NOT NULL CONSTRAINT DF_CARC_EffectiveTo DEFAULT '9999-12-31',
        CONSTRAINT PK_AdjustmentReasonCode PRIMARY KEY CLUSTERED (AdjustmentReasonCode)
    );
END
GO

IF OBJECT_ID(N'ref.RemarkCode', N'U') IS NULL
BEGIN
    CREATE TABLE [ref].RemarkCode
    (
        RemarkCode       VARCHAR(5)     NOT NULL,
        Description      NVARCHAR(400)  NOT NULL,
        EffectiveFrom    DATE           NOT NULL CONSTRAINT DF_RARC_EffectiveFrom DEFAULT '1900-01-01',
        EffectiveTo      DATE           NOT NULL CONSTRAINT DF_RARC_EffectiveTo DEFAULT '9999-12-31',
        CONSTRAINT PK_RemarkCode PRIMARY KEY CLUSTERED (RemarkCode)
    );
END
GO

;WITH CARC (Code, Descr, Cat, IsDenial) AS
(
    SELECT v.Code, v.Descr, v.Cat, v.IsDenial
    FROM (VALUES
        ('1',   N'Deductible amount.',                                                                 'Patient',       0),
        ('2',   N'Coinsurance amount.',                                                                'Patient',       0),
        ('3',   N'Co-payment amount.',                                                                 'Patient',       0),
        ('16',  N'Claim/service lacks information or has submission/billing error(s).',                'Documentation', 1),
        ('18',  N'Exact duplicate claim/service.',                                                     'Coding',        1),
        ('22',  N'This care may be covered by another payer per coordination of benefits.',           'Coordination',  1),
        ('23',  N'The impact of prior payer(s) adjudication including payments and/or adjustments.',  'Coordination',  0),
        ('27',  N'Expenses incurred after coverage terminated.',                                       'Coverage',      1),
        ('29',  N'The time limit for filing has expired.',                                             'Coding',        1),
        ('45',  N'Charge exceeds fee schedule/maximum allowable.',                                     'Pricing',       0),
        ('50',  N'These are non-covered services because this is not deemed medical necessity.',       'Coverage',      1),
        ('96',  N'Non-covered charge(s).',                                                             'Coverage',      1),
        ('97',  N'The benefit for this service is included in the payment/allowance for another.',     'Bundling',      1),
        ('109', N'Claim/service not covered by this payer/contractor.',                                'Coverage',      1),
        ('119', N'Benefit maximum for this time period or occurrence has been reached.',               'Coverage',      1),
        ('167', N'This (these) diagnosis(es) is (are) not covered.',                                   'Coverage',      1),
        ('197', N'Precertification/authorization/notification/pre-treatment absent.',                  'Authorization', 1),
        ('204', N'This service/equipment/drug is not covered under the patients current benefit plan.','Coverage',      1)
    ) AS v(Code, Descr, Cat, IsDenial)
)
MERGE [ref].AdjustmentReasonCode AS t
USING CARC AS s ON t.AdjustmentReasonCode = s.Code
WHEN MATCHED AND (t.Description <> s.Descr OR t.AdjustmentCategory <> s.Cat OR t.IsDenial <> s.IsDenial)
THEN UPDATE SET Description = s.Descr, AdjustmentCategory = s.Cat, IsDenial = s.IsDenial
WHEN NOT MATCHED BY TARGET
THEN INSERT (AdjustmentReasonCode, Description, AdjustmentCategory, IsDenial)
     VALUES (s.Code, s.Descr, s.Cat, s.IsDenial);
GO

;WITH RARC (Code, Descr) AS
(
    SELECT v.Code, v.Descr FROM (VALUES
        ('M127', N'Missing patient medical record for this service.'),
        ('M62',  N'Missing/incomplete/invalid treatment authorization code.'),
        ('M86',  N'Service denied because payment already made for same/similar procedure within set time frame.'),
        ('N115', N'This decision was based on a Local Coverage Determination (LCD).'),
        ('N130', N'Consult plan benefit documents/guidelines for information about restrictions for this service.'),
        ('N179', N'Additional information has been requested from the member.'),
        ('N382', N'Missing/incomplete/invalid patient identifier.'),
        ('N428', N'Not covered when performed in this place of service.'),
        ('N4',   N'Missing/incomplete/invalid prior insurance carrier EOB.')
    ) AS v(Code, Descr)
)
MERGE [ref].RemarkCode AS t
USING RARC AS s ON t.RemarkCode = s.Code
WHEN MATCHED AND t.Description <> s.Descr THEN UPDATE SET Description = s.Descr
WHEN NOT MATCHED BY TARGET THEN INSERT (RemarkCode, Description) VALUES (s.Code, s.Descr);
GO

PRINT 'ref.AdjustmentReasonCode + ref.RemarkCode installed and seeded.';
GO
