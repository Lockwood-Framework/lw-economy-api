

Config = {}

Config.DevMode = false

-- ---------------------------------------------------------------------------
-- Currency type definitions
--
-- These are the canonical currency types tracked by the economy. This list
-- is the source of truth — on boot, the resource reconciles the EAV holdings
-- table against it: unknown keys are pruned, missing keys are registered.
--
-- ADDING a currency:    add an entry here and restart. Holdings table gains
--                       a new registered key. All existing entities start at 0.
--
-- REMOVING a currency:  remove the entry here and restart. ALL holdings data
--                       for that key is permanently deleted. This is destructive
--                       and irreversible. You have been warned.
--
-- Fields:
--   label          Display name shown in UI and logs
--   symbol         Short display symbol (e.g. '$', 'Au')
--   is_dirty       Flagged as illegal proceeds. The flag lives here;
--                  legal risk and detection are lw-crime's problem.
--   is_physical    Can be held on-person in a wallet (character entity)
--   is_depositable Can be deposited into a bank account. Accounts only
--                  accept depositable currencies.
-- ---------------------------------------------------------------------------
Config.Currencies = {
    cash = {
        label          = 'Cash',
        symbol         = '$',
        is_dirty       = false,
        is_physical    = true,
        is_depositable = true,
    },
    gold_coin = {
        label          = 'Gold Coin',
        symbol         = 'Au',
        is_dirty       = false,
        is_physical    = true,
        is_depositable = false,
    },
    dirty_money = {
        label          = 'Dirty Money',
        symbol         = '$',
        is_dirty       = true,
        is_physical    = true,
        is_depositable = false,
    },
}

-- ---------------------------------------------------------------------------
-- Archival configuration
--
-- Raw transaction rows are the full-detail ledger. They are expensive to
-- retain indefinitely. The tiered archival system rolls them up progressively
-- into summary buckets and drops the underlying rows once subsumed.
--
-- Tier creation is bucket-based — a daily covers one calendar day, a weekly
-- covers one ISO week, a monthly covers one calendar month, etc. The archival
-- job checks for complete, unsummarised periods and creates summaries for them.
--
-- Cleanup order per run (always strictly sequential — never reorder):
--   1. Finalise any complete weekly buckets from daily summaries
--   2. Finalise any complete monthly buckets, drop constituent dailies
--   3. Finalise any complete quarterly buckets, drop constituent weeklies
--   4. Finalise any complete annual buckets, drop constituent monthlies
--      and quarterlies for that year
--   5. Drop raw transactions older than RawRetentionDays
-- ---------------------------------------------------------------------------
Config.Archival = {
    -- How often the archival job runs, in real hours.
    -- Lower = smaller raw table, more frequent DB work. 6 is a sensible default.
    Interval = 6,

    -- Raw transaction rows older than this are dropped.
    -- Rows are always aggregated into daily summaries before being dropped —
    -- no data is lost, only granularity. Minimum sensible value is 7.
    RawRetentionDays = 30,

    -- Daily summary buckets are dropped once a monthly summary subsumes them.
    -- This value is a safety cap: dailies older than this are dropped regardless,
    -- in case a monthly failed to generate cleanly.
    DailyMaxAgeDays = 45,

    -- Weekly summary buckets are dropped once a quarterly summary subsumes them.
    -- Safety cap: weeklies older than this are dropped regardless.
    WeeklyMaxAgeDays = 120,

    -- Monthly summary buckets are dropped once an annual summary subsumes them.
    -- Safety cap: monthlies older than this are dropped regardless.
    MonthlyMaxAgeDays = 400,

    -- Quarterly summary buckets are dropped once an annual summary subsumes them.
    -- Safety cap: quarterlies older than this are dropped regardless.
    QuarterlyMaxAgeDays = 400,

    -- Annual summaries are the terminal tier. nil = keep indefinitely.
    -- Set to a positive integer to cap retention in years.
    AnnualRetentionYears = nil,
}