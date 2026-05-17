

-- lw_exchange_rates stores the current rate between any two currency pairs.
-- Rates are directional — cash→gold_coin and gold_coin→cash are separate rows.
-- lw-market owns the simulation that drives rate changes and writes here via
-- the SetExchangeRate export. This resource is a dumb store — it does not
-- calculate, derive, or enforce any rate logic.
exports['lw-db']:RegisterMigration('lw-economy-api', '007_create_exchange_rates', [[
    CREATE TABLE IF NOT EXISTS `lw_exchange_rates` (
        `from_currency` VARCHAR(32)    NOT NULL,
        `to_currency`   VARCHAR(32)    NOT NULL,
        `rate`          DECIMAL(15, 6) NOT NULL,
        `updated_at`    TIMESTAMP      NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
        PRIMARY KEY (`from_currency`, `to_currency`)
    )
]])

Exchange = {}

local DB
-- In-memory rate cache. Populated on boot and kept in sync by SetRate.
-- Keyed as _cache[fromCurrency][toCurrency] = rate (number).
local _cache = {}

---Called from main.lua inside lw-db:ready.
---Caches the DB handle and loads all persisted rates into memory.
---Must be called inside a Citizen.CreateThread.
function Exchange.Init()
    DB = exports['lw-db']:DB()

    local rows = DB.query('SELECT `from_currency`, `to_currency`, `rate` FROM `lw_exchange_rates`')
    for _, row in ipairs(rows) do
        if not _cache[row.from_currency] then
            _cache[row.from_currency] = {}
        end
        _cache[row.from_currency][row.to_currency] = tonumber(row.rate)
    end

    local count = 0
    for _ in pairs(_cache) do count = count + 1 end
    print(('^2[lw-economy-api] Exchange rate cache loaded. %d base currency(s) with known rates.^7'):format(count))
end

-- ---------------------------------------------------------------------------
-- Reads
-- ---------------------------------------------------------------------------

---Returns the exchange rate from one currency to another, or nil if unknown.
---Rates are directional — from→to is not assumed to be the inverse of to→from.
---@param  fromCurrency  string
---@param  toCurrency    string
---@return               number|nil
function Exchange.GetRate(fromCurrency, toCurrency)
    if fromCurrency == toCurrency then return 1.0 end
    local base = _cache[fromCurrency]
    return base and base[toCurrency] or nil
end

---Returns all known exchange rates.
---Shape: { [fromCurrency] = { [toCurrency] = rate } }
---@return  table
function Exchange.GetAllRates()
    -- Return a shallow copy of the outer table to prevent external mutation
    -- of the cache structure. Inner tables are still shared — callers must
    -- not mutate them.
    local result = {}
    for from, targets in pairs(_cache) do
        result[from] = targets
    end
    return result
end

-- ---------------------------------------------------------------------------
-- Writes
-- ---------------------------------------------------------------------------

---Sets the exchange rate from one currency to another.
---Called by lw-market. Both currencies must exist in the currency registry.
---Rate must be a positive number. Fires lw-economy-api:exchangeRateUpdated.
---@param  fromCurrency  string
---@param  toCurrency    string
---@param  rate          number   must be positive
---@return               boolean      success
---@return               string|nil   error
function Exchange.SetRate(fromCurrency, toCurrency, rate)
    if type(rate) ~= 'number' or rate <= 0 then
        return false, 'invalid_rate'
    end
    if not Currencies.IsValid(fromCurrency) then
        return false, 'invalid_from_currency'
    end
    if not Currencies.IsValid(toCurrency) then
        return false, 'invalid_to_currency'
    end
    if fromCurrency == toCurrency then
        return false, 'same_currency'
    end

    local previous = Exchange.GetRate(fromCurrency, toCurrency)

    DB.update(
        [[
            INSERT INTO `lw_exchange_rates` (`from_currency`, `to_currency`, `rate`)
            VALUES (?, ?, ?)
            ON DUPLICATE KEY UPDATE `rate` = VALUES(`rate`)
        ]],
        { fromCurrency, toCurrency, rate }
    )

    -- Update in-memory cache.
    if not _cache[fromCurrency] then
        _cache[fromCurrency] = {}
    end
    _cache[fromCurrency][toCurrency] = rate

    TriggerEvent('lw-economy-api:exchangeRateUpdated', {
        fromCurrency = fromCurrency,
        toCurrency   = toCurrency,
        rate         = rate,
        previous     = previous,
    })

    return true
end