-- lw_wallet_holdings stores on-hand physical currency for all entity types.
-- No FK to lw_currency_types — removals are handled explicitly in Currencies.Reconcile().
-- No FK to lw_characters — entity_id is not exclusively a state_id.
exports['lw-db']:RegisterMigration('lw-economy-api', '002_create_wallet_holdings', [[
    CREATE TABLE IF NOT EXISTS `lw_wallet_holdings` (
        `entity_id`    VARCHAR(32)    NOT NULL,
        `entity_type`  VARCHAR(16)    NOT NULL,
        `currency_key` VARCHAR(32)    NOT NULL,
        `amount`       DECIMAL(15, 2) NOT NULL DEFAULT 0,
        PRIMARY KEY (`entity_id`, `entity_type`, `currency_key`),
        INDEX `idx_entity` (`entity_id`, `entity_type`)
    )
]])

Wallet = {}

local DB

---Called from main.lua inside lw-db:ready. Caches the DB handle for this module.
function Wallet.Init()
    DB = exports['lw-db']:DB()
end

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- Upserts a credit to a wallet row, creating the row if it does not exist.
-- amount must be positive. Must be called inside a Citizen.CreateThread.
local function _credit(entityId, entityType, currencyKey, amount)
    DB.update(
        [[
            INSERT INTO `lw_wallet_holdings` (`entity_id`, `entity_type`, `currency_key`, `amount`)
            VALUES (?, ?, ?, ?)
            ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
        ]],
        { entityId, entityType, currencyKey, amount }
    )
end

-- ---------------------------------------------------------------------------
-- Reads
-- ---------------------------------------------------------------------------

---Returns all held currency balances for an entity.
---Currencies with no row are not included — treat absent keys as 0.
---@param  entityId    string
---@param  entityType  string
---@return             table<string, number>  currency_key → amount
function Wallet.GetWallet(entityId, entityType)
    local rows = DB.query(
        'SELECT `currency_key`, `amount` FROM `lw_wallet_holdings` WHERE `entity_id` = ? AND `entity_type` = ?',
        { entityId, entityType }
    )
    local result = {}
    for _, row in ipairs(rows) do
        result[row.currency_key] = tonumber(row.amount)
    end
    return result
end

---Returns the balance for one currency. Returns 0 if no row exists.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@return              number
function Wallet.GetBalance(entityId, entityType, currencyKey)
    local row = DB.single(
        'SELECT `amount` FROM `lw_wallet_holdings` WHERE `entity_id` = ? AND `entity_type` = ? AND `currency_key` = ?',
        { entityId, entityType, currencyKey }
    )
    return row and tonumber(row.amount) or 0
end

-- ---------------------------------------------------------------------------
-- Writes
-- ---------------------------------------------------------------------------

---Adds funds to an entity wallet from the system (no source deduction).
---Credit and ledger write are atomic — both succeed or neither does.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number     must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
function Wallet.AddFunds(entityId, entityType, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end

    local ok = DB.transaction({
        {
            query = [[
                INSERT INTO `lw_wallet_holdings` (`entity_id`, `entity_type`, `currency_key`, `amount`)
                VALUES (?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
            ]],
            values = { entityId, entityType, currencyKey, amount },
        },
        {
            query  = Transactions.SQL,
            values = Transactions.BuildValues({
                fromEntityId   = nil,
                fromEntityType = 'system',
                fromAccountId  = nil,
                toEntityId     = entityId,
                toEntityType   = entityType,
                toAccountId    = nil,
                currencyKey    = currencyKey,
                amount         = amount,
                memo           = memo,
            }),
        },
    })

    if not ok then
        return false, 'transaction_failed'
    end

    return true
end

---Removes funds from an entity wallet into the system (no destination credit).
---On-hand currency cannot go negative — returns false if balance is insufficient.
---
---Debit is a standalone conditional UPDATE (atomic at DB level). The ledger
---write follows in a separate transaction. If the ledger write fails, the
---deducted amount is returned to the entity as compensation.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number     must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
function Wallet.RemoveFunds(entityId, entityType, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end

    -- Atomic conditional debit. 0 affected rows = insufficient funds or no row.
    local affected = DB.update(
        'UPDATE `lw_wallet_holdings` SET `amount` = `amount` - ? WHERE `entity_id` = ? AND `entity_type` = ? AND `currency_key` = ? AND `amount` >= ?',
        { amount, entityId, entityType, currencyKey, amount }
    )

    if affected == 0 then
        return false, 'insufficient_funds'
    end

    -- Ledger write. On failure, compensate by returning the deducted amount.
    local ok = DB.transaction({
        {
            query  = Transactions.SQL,
            values = Transactions.BuildValues({
                fromEntityId   = entityId,
                fromEntityType = entityType,
                fromAccountId  = nil,
                toEntityId     = nil,
                toEntityType   = 'system',
                toAccountId    = nil,
                currencyKey    = currencyKey,
                amount         = amount,
                memo           = memo,
            }),
        },
    })

    if not ok then
        _credit(entityId, entityType, currencyKey, amount)
        return false, 'transaction_failed'
    end

    return true
end

---Transfers on-hand currency between two entity wallets.
---
---Debit is a standalone conditional UPDATE — will not go negative.
---Credit and ledger write are wrapped in a single DB transaction.
---If the credit+ledger transaction fails, the deducted amount is returned
---to the source as compensation (saga pattern).
---@param  fromEntityId    string
---@param  fromEntityType  string
---@param  toEntityId      string
---@param  toEntityType    string
---@param  currencyKey     string
---@param  amount          number     must be positive
---@param  memo            string|nil
---@return                 boolean      success
---@return                 string|nil   error
function Wallet.Transfer(fromEntityId, fromEntityType, toEntityId, toEntityType, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end
    if fromEntityId == toEntityId and fromEntityType == toEntityType then
        return false, 'same_entity'
    end

    -- Atomic conditional debit.
    local affected = DB.update(
        'UPDATE `lw_wallet_holdings` SET `amount` = `amount` - ? WHERE `entity_id` = ? AND `entity_type` = ? AND `currency_key` = ? AND `amount` >= ?',
        { amount, fromEntityId, fromEntityType, currencyKey, amount }
    )

    if affected == 0 then
        return false, 'insufficient_funds'
    end

    -- Credit destination and write ledger atomically.
    -- On failure: compensate by crediting the deducted amount back to source.
    local ok = DB.transaction({
        {
            query = [[
                INSERT INTO `lw_wallet_holdings` (`entity_id`, `entity_type`, `currency_key`, `amount`)
                VALUES (?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
            ]],
            values = { toEntityId, toEntityType, currencyKey, amount },
        },
        {
            query  = Transactions.SQL,
            values = Transactions.BuildValues({
                fromEntityId   = fromEntityId,
                fromEntityType = fromEntityType,
                fromAccountId  = nil,
                toEntityId     = toEntityId,
                toEntityType   = toEntityType,
                toAccountId    = nil,
                currencyKey    = currencyKey,
                amount         = amount,
                memo           = memo,
            }),
        },
    })

    if not ok then
        _credit(fromEntityId, fromEntityType, currencyKey, amount)
        return false, 'transaction_failed'
    end

    return true
end