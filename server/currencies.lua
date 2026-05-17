

-- Migration registered at top level per lw-db convention.
-- lw_currency_types has no FK dependencies on other resources' tables.
exports['lw-db']:RegisterMigration('lw-economy-api', '001_create_currency_types', [[
    CREATE TABLE IF NOT EXISTS `lw_currency_types` (
        `key`            VARCHAR(32)  NOT NULL,
        `label`          VARCHAR(64)  NOT NULL,
        `symbol`         VARCHAR(8)   NOT NULL,
        `is_dirty`       TINYINT(1)   NOT NULL DEFAULT 0,
        `is_physical`    TINYINT(1)   NOT NULL DEFAULT 1,
        `is_depositable` TINYINT(1)   NOT NULL DEFAULT 0,
        `created_at`     TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`key`)
    )
]])

-- ---------------------------------------------------------------------------
-- In-memory currency registry
-- Populated by Currencies.Reconcile() on boot. Do not read before that runs.
-- ---------------------------------------------------------------------------
Currencies = {}

local _registry = {}

---Returns the full registry table. Do not mutate.
---@return table<string, table>
function Currencies.GetAll()
    return _registry
end

---Returns a single currency definition or nil if the key is unknown.
---@param  key  string
---@return      table|nil
function Currencies.Get(key)
    return _registry[key]
end

---@param  key  string
---@return      boolean
function Currencies.IsValid(key)
    return _registry[key] ~= nil
end

---@param  key  string
---@return      boolean
function Currencies.IsDepositable(key)
    local c = _registry[key]
    return c ~= nil and c.is_depositable
end

---@param  key  string
---@return      boolean
function Currencies.IsPhysical(key)
    local c = _registry[key]
    return c ~= nil and c.is_physical
end

---@param  key  string
---@return      boolean
function Currencies.IsDirty(key)
    local c = _registry[key]
    return c ~= nil and c.is_dirty
end

-- ---------------------------------------------------------------------------
-- Reconcile
-- Syncs Config.Currencies against lw_currency_types in the DB, then rebuilds
-- the in-memory registry. Called from main.lua inside lw-db:ready.
-- Must be called inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------
function Currencies.Reconcile()
    local DB <const> = exports['lw-db']:DB()

    local rows = DB.query('SELECT `key`, `label`, `symbol`, `is_dirty`, `is_physical`, `is_depositable` FROM `lw_currency_types`')

    -- Index existing DB rows by key for O(1) lookup
    local existing = {}
    for _, row in ipairs(rows) do
        existing[row.key] = row
    end

    local configured = Config.Currencies

    -- Add missing, update changed
    for key, def in pairs(configured) do
        local dirty    = def.is_dirty       and 1 or 0
        local physical = def.is_physical    and 1 or 0
        local deposit  = def.is_depositable and 1 or 0

        if not existing[key] then
            DB.update(
                'INSERT INTO `lw_currency_types` (`key`, `label`, `symbol`, `is_dirty`, `is_physical`, `is_depositable`) VALUES (?, ?, ?, ?, ?, ?)',
                { key, def.label, def.symbol, dirty, physical, deposit }
            )
            print(('^2[lw-economy-api] Registered new currency: %s (%s)^7'):format(key, def.label))
        else
            local row = existing[key]
            if  row.label          ~= def.label
             or row.symbol         ~= def.symbol
             or row.is_dirty       ~= dirty
             or row.is_physical    ~= physical
             or row.is_depositable ~= deposit
            then
                DB.update(
                    'UPDATE `lw_currency_types` SET `label` = ?, `symbol` = ?, `is_dirty` = ?, `is_physical` = ?, `is_depositable` = ? WHERE `key` = ?',
                    { def.label, def.symbol, dirty, physical, deposit, key }
                )
                print(('^3[lw-economy-api] Updated currency definition: %s^7'):format(key))
            end
        end
    end

    -- Purge currencies removed from config.
    -- DESTRUCTIVE: all wallet and account holdings for the removed key are
    -- permanently deleted. Drop order: holdings first (FK children), type last.
    for key in pairs(existing) do
        if not configured[key] then
            print(('^1[lw-economy-api] WARNING: Currency "%s" no longer in Config.Currencies. Deleting ALL holdings data. This cannot be undone.^7'):format(key))

            DB.update('DELETE FROM `lw_wallet_holdings`  WHERE `currency_key` = ?', { key })
            DB.update('DELETE FROM `lw_account_holdings` WHERE `currency_key` = ?', { key })
            DB.update('DELETE FROM `lw_currency_types`   WHERE `key` = ?',          { key })

            print(('^1[lw-economy-api] Currency "%s" purged.^7'):format(key))
        end
    end

    -- Rebuild in-memory registry from config (source of truth post-reconcile)
    _registry = {}
    local count = 0

    for key, def in pairs(configured) do
        _registry[key] = {
            key            = key,
            label          = def.label,
            symbol         = def.symbol,
            is_dirty       = def.is_dirty,
            is_physical    = def.is_physical,
            is_depositable = def.is_depositable,
        }
        count = count + 1
    end

    print(('^2[lw-economy-api] Currency registry ready. %d type(s) active.^7'):format(count))
end