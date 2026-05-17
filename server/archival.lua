

-- Tiered archival system. Steps must always run in the declared order —
-- later steps depend on earlier steps having already promoted or dropped rows.
--
-- Step 0: Roll raw transactions → daily summaries
-- Step 1: Roll complete weeks of daily summaries → weekly summaries
-- Step 2: Roll complete months of daily summaries → monthly summaries, drop dailies
-- Step 3: Roll complete quarters of weekly summaries → quarterly summaries, drop weeklies
-- Step 4: Roll complete years of monthly+quarterly summaries → annual, drop both
-- Step 5: Apply safety caps (orphaned summaries beyond their max age)
-- Step 6: Drop raw transactions older than Config.Archival.RawRetentionDays

Archival = {}

local DB
local _lastRun = 0

-- ---------------------------------------------------------------------------
-- Date helpers
-- ---------------------------------------------------------------------------

-- 'YYYY-MM-DD' string from an os.time() value.
local function _dateStr(t)
    return os.date('%Y-%m-%d', t)
end

-- os.time() for midnight on a given 'YYYY-MM-DD' string.
local function _dateMidnight(dateStr)
    local y, m, d = dateStr:match('(%d+)-(%d+)-(%d+)')
    return os.time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 0, min = 0, sec = 0 })
end

-- os.time() for midnight today.
local function _todayMidnight()
    local t = os.date('*t')
    t.hour, t.min, t.sec = 0, 0, 0
    return os.time(t)
end

-- 'YYYY-MM-DD' string for the Monday of the ISO week containing t.
local function _isoWeekStart(t)
    local d      = os.date('*t', t)
    -- wday: 1=Sun … 7=Sat. Monday offset from Mon=0 baseline.
    local offset = (d.wday == 1) and 6 or (d.wday - 2)
    return _dateStr(t - offset * 86400)
end

-- 'YYYY-MM-01' for the first day of a given quarter (1–4).
local function _quarterStart(year, q)
    return ('%04d-%02d-01'):format(year, (q - 1) * 3 + 1)
end

-- 'YYYY-MM-DD' for the last day of a given quarter (1–4).
local function _quarterEnd(year, q)
    if q == 4 then
        return ('%04d-12-31'):format(year)
    end
    -- First day of next quarter minus one day.
    local nextQStartT = _dateMidnight(('%04d-%02d-01'):format(year, q * 3 + 1))
    return _dateStr(nextQStartT - 86400)
end

-- ---------------------------------------------------------------------------
-- Shared SQL: aggregate source summaries into a higher tier
-- ---------------------------------------------------------------------------

-- Inserts aggregated rows from an existing bucket tier into a new tier bucket.
-- Uses ON DUPLICATE KEY UPDATE so re-runs are safe (idempotent via UNIQUE KEY).
local function _rollSummaries(sourceType, targetType, dateFrom, dateTo, targetDate)
    DB.update([[
        INSERT INTO `lw_transaction_summaries`
            (`entity_id`, `entity_type`, `currency_key`,
             `bucket_type`, `bucket_date`,
             `total_credits`, `total_debits`, `transaction_count`)
        SELECT
            `entity_id`, `entity_type`, `currency_key`,
            ?, ?,
            SUM(`total_credits`), SUM(`total_debits`), SUM(`transaction_count`)
        FROM `lw_transaction_summaries`
        WHERE `bucket_type` = ?
            AND `bucket_date` >= ?
            AND `bucket_date` <= ?
        GROUP BY `entity_id`, `entity_type`, `currency_key`
        ON DUPLICATE KEY UPDATE
            `total_credits`     = `total_credits`     + VALUES(`total_credits`),
            `total_debits`      = `total_debits`      + VALUES(`total_debits`),
            `transaction_count` = `transaction_count` + VALUES(`transaction_count`)
    ]], { targetType, targetDate, sourceType, dateFrom, dateTo })
end

-- ---------------------------------------------------------------------------
-- Step 0 — raw transactions → daily summaries
-- ---------------------------------------------------------------------------

local function _rollRawToDaily()
    -- Find all complete past days not yet in the daily tier.
    local dates = DB.query([[
        SELECT DISTINCT DATE(`created_at`) as d
        FROM `lw_transactions`
        WHERE DATE(`created_at`) < CURDATE()
            AND DATE(`created_at`) NOT IN (
                SELECT DISTINCT `bucket_date`
                FROM `lw_transaction_summaries`
                WHERE `bucket_type` = 'daily'
            )
        ORDER BY d ASC
    ]])

    if #dates == 0 then return end

    -- Each transaction contributes a credit row to the receiver and a debit
    -- row to the sender. System is excluded — only tracked entities are summarised.
    for _, row in ipairs(dates) do
        local d = tostring(row.d)

        -- Credits: money received by non-system entities
        DB.update([[
            INSERT INTO `lw_transaction_summaries`
                (`entity_id`, `entity_type`, `currency_key`,
                 `bucket_type`, `bucket_date`,
                 `total_credits`, `total_debits`, `transaction_count`)
            SELECT
                `to_entity_id`, `to_entity_type`, `currency_key`,
                'daily', ?,
                SUM(`amount`), 0, COUNT(*)
            FROM `lw_transactions`
            WHERE DATE(`created_at`) = ?
                AND `to_entity_id`   IS NOT NULL
                AND `to_entity_type` != 'system'
            GROUP BY `to_entity_id`, `to_entity_type`, `currency_key`
            ON DUPLICATE KEY UPDATE
                `total_credits`     = `total_credits`     + VALUES(`total_credits`),
                `transaction_count` = `transaction_count` + VALUES(`transaction_count`)
        ]], { d, d })

        -- Debits: money sent by non-system entities
        DB.update([[
            INSERT INTO `lw_transaction_summaries`
                (`entity_id`, `entity_type`, `currency_key`,
                 `bucket_type`, `bucket_date`,
                 `total_credits`, `total_debits`, `transaction_count`)
            SELECT
                `from_entity_id`, `from_entity_type`, `currency_key`,
                'daily', ?,
                0, SUM(`amount`), COUNT(*)
            FROM `lw_transactions`
            WHERE DATE(`created_at`) = ?
                AND `from_entity_id`   IS NOT NULL
                AND `from_entity_type` != 'system'
            GROUP BY `from_entity_id`, `from_entity_type`, `currency_key`
            ON DUPLICATE KEY UPDATE
                `total_debits`      = `total_debits`      + VALUES(`total_debits`),
                `transaction_count` = `transaction_count` + VALUES(`transaction_count`)
        ]], { d, d })
    end

    print(('^3[lw-economy-api] Archival: rolled %d day(s) into daily summaries.^7'):format(#dates))
end

-- ---------------------------------------------------------------------------
-- Step 1 — daily summaries → weekly summaries
-- Dailies are NOT dropped here. Monthly creation (step 2) owns that deletion.
-- ---------------------------------------------------------------------------

local function _rollDailyToWeekly()
    -- Only consider daily summaries old enough that their whole ISO week has ended.
    -- A daily bucket older than 7 days is guaranteed to be in a completed week.
    local rows = DB.query([[
        SELECT DISTINCT `bucket_date` as d
        FROM `lw_transaction_summaries`
        WHERE `bucket_type` = 'daily'
            AND `bucket_date` < DATE_SUB(CURDATE(), INTERVAL 7 DAY)
        ORDER BY d ASC
    ]])

    if #rows == 0 then return end

    -- Group daily dates by their ISO week start (Monday).
    local weeks     = {}
    local weekOrder = {}
    for _, row in ipairs(rows) do
        local d      = tostring(row.d)
        local t      = _dateMidnight(d)
        local wStart = _isoWeekStart(t)
        local wEnd   = _dateStr(_dateMidnight(wStart) + 6 * 86400)

        if not weeks[wStart] then
            weeks[wStart] = { wEnd = wEnd }
            weekOrder[#weekOrder + 1] = wStart
        end
    end

    -- Load already-created weekly bucket dates for deduplication.
    local existingRows = DB.query(
        "SELECT `bucket_date` FROM `lw_transaction_summaries` WHERE `bucket_type` = 'weekly'"
    )
    local existing = {}
    for _, row in ipairs(existingRows) do
        existing[tostring(row.bucket_date)] = true
    end

    local count = 0
    for _, wStart in ipairs(weekOrder) do
        if not existing[wStart] then
            _rollSummaries('daily', 'weekly', wStart, weeks[wStart].wEnd, wStart)
            count = count + 1
        end
    end

    if count > 0 then
        print(('^3[lw-economy-api] Archival: created %d weekly summary bucket(s).^7'):format(count))
    end
end

-- ---------------------------------------------------------------------------
-- Step 2 — daily summaries → monthly summaries; drops constituent dailies
-- ---------------------------------------------------------------------------

local function _rollDailyToMonthly()
    -- Complete months: LAST_DAY of the bucket's month is before today.
    local rows = DB.query([[
        SELECT
            YEAR(`bucket_date`)  AS yr,
            MONTH(`bucket_date`) AS mo,
            MIN(`bucket_date`)   AS first_day,
            MAX(`bucket_date`)   AS last_day
        FROM `lw_transaction_summaries`
        WHERE `bucket_type` = 'daily'
            AND LAST_DAY(`bucket_date`) < CURDATE()
        GROUP BY YEAR(`bucket_date`), MONTH(`bucket_date`)
        ORDER BY yr ASC, mo ASC
    ]])

    if #rows == 0 then return end

    local existingRows = DB.query(
        "SELECT `bucket_date` FROM `lw_transaction_summaries` WHERE `bucket_type` = 'monthly'"
    )
    local existing = {}
    for _, row in ipairs(existingRows) do
        existing[tostring(row.bucket_date)] = true
    end

    local count = 0
    for _, row in ipairs(rows) do
        local monthStr = ('%04d-%02d-01'):format(tonumber(row.yr), tonumber(row.mo))

        if not existing[monthStr] then
            _rollSummaries('daily', 'monthly', tostring(row.first_day), tostring(row.last_day), monthStr)
            -- Drop constituent daily summaries now that the monthly covers them.
            DB.update(
                "DELETE FROM `lw_transaction_summaries` WHERE `bucket_type` = 'daily' AND YEAR(`bucket_date`) = ? AND MONTH(`bucket_date`) = ?",
                { tonumber(row.yr), tonumber(row.mo) }
            )
            count = count + 1
        end
    end

    if count > 0 then
        print(('^3[lw-economy-api] Archival: created %d monthly summary bucket(s), dropped constituent dailies.^7'):format(count))
    end
end

-- ---------------------------------------------------------------------------
-- Step 3 — weekly summaries → quarterly summaries; drops constituent weeklies
-- ---------------------------------------------------------------------------

local function _rollWeeklyToQuarterly()
    local rows = DB.query([[
        SELECT DISTINCT
            YEAR(`bucket_date`)    AS yr,
            QUARTER(`bucket_date`) AS q
        FROM `lw_transaction_summaries`
        WHERE `bucket_type` = 'weekly'
        ORDER BY yr ASC, q ASC
    ]])

    if #rows == 0 then return end

    local existingRows = DB.query(
        "SELECT `bucket_date` FROM `lw_transaction_summaries` WHERE `bucket_type` = 'quarterly'"
    )
    local existing = {}
    for _, row in ipairs(existingRows) do
        existing[tostring(row.bucket_date)] = true
    end

    local today = _dateStr(os.time())
    local count = 0

    for _, row in ipairs(rows) do
        local yr     = tonumber(row.yr)
        local q      = tonumber(row.q)
        local qStart = _quarterStart(yr, q)
        local qEnd   = _quarterEnd(yr, q)

        -- Quarter must have ended before today.
        if qEnd < today and not existing[qStart] then
            _rollSummaries('weekly', 'quarterly', qStart, qEnd, qStart)
            -- Drop constituent weekly summaries.
            DB.update(
                "DELETE FROM `lw_transaction_summaries` WHERE `bucket_type` = 'weekly' AND `bucket_date` >= ? AND `bucket_date` <= ?",
                { qStart, qEnd }
            )
            count = count + 1
        end
    end

    if count > 0 then
        print(('^3[lw-economy-api] Archival: created %d quarterly summary bucket(s), dropped constituent weeklies.^7'):format(count))
    end
end

-- ---------------------------------------------------------------------------
-- Step 4 — monthly + quarterly summaries → annual; drops all sub-annual rollups
-- ---------------------------------------------------------------------------

local function _rollToAnnual()
    local rows = DB.query([[
        SELECT DISTINCT YEAR(`bucket_date`) AS yr
        FROM `lw_transaction_summaries`
        WHERE `bucket_type` IN ('monthly', 'quarterly')
            AND YEAR(`bucket_date`) < YEAR(CURDATE())
        ORDER BY yr ASC
    ]])

    if #rows == 0 then return end

    local existingRows = DB.query(
        "SELECT YEAR(`bucket_date`) AS yr FROM `lw_transaction_summaries` WHERE `bucket_type` = 'annual'"
    )
    local existing = {}
    for _, row in ipairs(existingRows) do
        existing[tonumber(row.yr)] = true
    end

    local count = 0
    for _, row in ipairs(rows) do
        local yr     = tonumber(row.yr)
        local yStart = ('%04d-01-01'):format(yr)
        local yEnd   = ('%04d-12-31'):format(yr)

        if not existing[yr] then
            -- Roll monthly and quarterly both into the annual. The ON DUPLICATE KEY
            -- in _rollSummaries ensures the second call adds to the first correctly.
            _rollSummaries('monthly',   'annual', yStart, yEnd, yStart)
            _rollSummaries('quarterly', 'annual', yStart, yEnd, yStart)

            -- Drop ALL sub-annual rollups for this year.
            DB.update(
                "DELETE FROM `lw_transaction_summaries` WHERE `bucket_type` IN ('daily', 'weekly', 'monthly', 'quarterly') AND YEAR(`bucket_date`) = ?",
                { yr }
            )
            count = count + 1
        end
    end

    if count > 0 then
        print(('^3[lw-economy-api] Archival: created %d annual summary bucket(s), dropped all constituent rollups.^7'):format(count))
    end
end

-- ---------------------------------------------------------------------------
-- Step 5 — safety caps: drop orphaned summaries beyond their max age
-- ---------------------------------------------------------------------------

local function _applySafetyCaps()
    local caps = {
        { type = 'daily',     days = Config.Archival.DailyMaxAgeDays     },
        { type = 'weekly',    days = Config.Archival.WeeklyMaxAgeDays    },
        { type = 'monthly',   days = Config.Archival.MonthlyMaxAgeDays   },
        { type = 'quarterly', days = Config.Archival.QuarterlyMaxAgeDays },
    }

    for _, cap in ipairs(caps) do
        local affected = DB.update(
            'DELETE FROM `lw_transaction_summaries` WHERE `bucket_type` = ? AND `bucket_date` < DATE_SUB(CURDATE(), INTERVAL ? DAY)',
            { cap.type, cap.days }
        )
        if affected and affected > 0 then
            print(('^3[lw-economy-api] Archival: safety cap removed %d orphaned %s row(s).^7'):format(affected, cap.type))
        end
    end

    if Config.Archival.AnnualRetentionYears then
        local affected = DB.update(
            "DELETE FROM `lw_transaction_summaries` WHERE `bucket_type` = 'annual' AND `bucket_date` < DATE_SUB(CURDATE(), INTERVAL ? DAY)",
            { Config.Archival.AnnualRetentionYears * 365 }
        )
        if affected and affected > 0 then
            print(('^3[lw-economy-api] Archival: purged %d annual summary row(s) beyond retention limit.^7'):format(affected))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Step 6 — drop raw transactions beyond the retention window
-- ---------------------------------------------------------------------------

local function _dropOldRaw()
    local affected = DB.update(
        'DELETE FROM `lw_transactions` WHERE `created_at` < DATE_SUB(NOW(), INTERVAL ? DAY)',
        { Config.Archival.RawRetentionDays }
    )
    if affected and affected > 0 then
        print(('^3[lw-economy-api] Archival: dropped %d raw transaction row(s) older than %d days.^7'):format(
            affected, Config.Archival.RawRetentionDays
        ))
    end
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

local _steps = {
    { fn = _rollRawToDaily,        name = 'raw → daily'        },
    { fn = _rollDailyToWeekly,     name = 'daily → weekly'     },
    { fn = _rollDailyToMonthly,    name = 'daily → monthly'    },
    { fn = _rollWeeklyToQuarterly, name = 'weekly → quarterly' },
    { fn = _rollToAnnual,          name = '→ annual'           },
    { fn = _applySafetyCaps,       name = 'safety caps'        },
    { fn = _dropOldRaw,            name = 'drop old raw'       },
}

---Called from main.lua inside lw-db:ready.
function Archival.Init()
    DB = exports['lw-db']:DB()
end

---Runs all archival steps in order. Must be called inside a Citizen.CreateThread.
function Archival.Run()
    print('^3[lw-economy-api] Archival job starting...^7')
    local startTime = os.time()

    for _, step in ipairs(_steps) do
        local ok, err = pcall(step.fn)
        if not ok then
            print(('^1[lw-economy-api] Archival step "%s" failed: %s^7'):format(step.name, tostring(err)))
        end
    end

    _lastRun = os.time()
    print(('^2[lw-economy-api] Archival job complete. Elapsed: %ds^7'):format(os.time() - startTime))
end

---Starts the recurring archival scheduler on a real-time interval.
---Called from main.lua after Init().
function Archival.StartScheduler()
    Citizen.CreateThread(function()
        -- One minute grace period on boot before first eligibility check.
        Wait(60000)

        while true do
            if os.time() - _lastRun >= Config.Archival.Interval * 3600 then
                Archival.Run()
            end
            -- Re-check every 10 minutes.
            Wait(600000)
        end
    end)
end