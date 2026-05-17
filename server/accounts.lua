

-- lw_accounts is the account registry. Accounts are created by lw-banking, which
-- generates accountIds and specifies which bank they belong to. Economy-api owns
-- the balance layer; banking owns the gameplay layer.
exports['lw-db']:RegisterMigration('lw-economy-api', '005_create_accounts', [[
    CREATE TABLE IF NOT EXISTS `lw_accounts` (
        `account_id`   VARCHAR(64)  NOT NULL,
        `entity_id`    VARCHAR(32)  NOT NULL,
        `entity_type`  VARCHAR(16)  NOT NULL,
        `bank_id`      VARCHAR(32)  NOT NULL,
        `is_active`    TINYINT(1)   NOT NULL DEFAULT 1,
        `created_at`   TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
        `closed_at`    TIMESTAMP    NULL,
        PRIMARY KEY (`account_id`),
        INDEX `idx_entity` (`entity_id`, `entity_type`),
        INDEX `idx_bank`   (`bank_id`)
    )
]])

-- lw_account_holdings stores balances per account per currency.
-- Only currencies with is_depositable = true are valid here.
-- Rows are lazy-created on first deposit — no initialisation on account registration.
exports['lw-db']:RegisterMigration('lw-economy-api', '006_create_account_holdings', [[
    CREATE TABLE IF NOT EXISTS `lw_account_holdings` (
        `account_id`   VARCHAR(64)    NOT NULL,
        `currency_key` VARCHAR(32)    NOT NULL,
        `amount`       DECIMAL(15, 2) NOT NULL DEFAULT 0,
        PRIMARY KEY (`account_id`, `currency_key`)
    )
]])

Accounts = {}

local DB

---Called from main.lua inside lw-db:ready. Caches the DB handle.
function Accounts.Init()
    DB = exports['lw-db']:DB()
end

-- ---------------------------------------------------------------------------
-- Internal helpers
-- ---------------------------------------------------------------------------

-- Upserts a credit to an account holdings row.
-- currencyKey must be depositable — callers are responsible for validating this.
local function _creditAccount(accountId, currencyKey, amount)
    DB.update(
        [[
            INSERT INTO `lw_account_holdings` (`account_id`, `currency_key`, `amount`)
            VALUES (?, ?, ?)
            ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
        ]],
        { accountId, currencyKey, amount }
    )
end

-- Returns the account row or nil. Used internally to validate before operations.
local function _getAccount(accountId)
    return DB.single(
        'SELECT `account_id`, `entity_id`, `entity_type`, `bank_id`, `is_active` FROM `lw_accounts` WHERE `account_id` = ?',
        { accountId }
    )
end

-- ---------------------------------------------------------------------------
-- Account lifecycle
-- ---------------------------------------------------------------------------

---Registers a new account. Called by lw-banking when a player opens an account.
---lw-banking generates the accountId — economy-api does not.
---@param  accountId   string
---@param  entityId    string
---@param  entityType  string
---@param  bankId      string
---@return             boolean      success
---@return             string|nil   error
function Accounts.RegisterAccount(accountId, entityId, entityType, bankId)
    if not accountId or accountId == '' then return false, 'invalid_account_id' end
    if not entityId  or entityId  == '' then return false, 'invalid_entity_id'  end
    if not bankId    or bankId    == '' then return false, 'invalid_bank_id'    end

    local existing = DB.single('SELECT `account_id` FROM `lw_accounts` WHERE `account_id` = ?', { accountId })
    if existing then
        return false, 'account_exists'
    end

    DB.update(
        'INSERT INTO `lw_accounts` (`account_id`, `entity_id`, `entity_type`, `bank_id`) VALUES (?, ?, ?, ?)',
        { accountId, entityId, entityType, bankId }
    )

    return true
end

---Closes an account. Balance across all currencies must be zero first.
---Sets is_active = 0 and records closed_at. Row is retained for ledger history.
---@param  accountId  string
---@return            boolean      success
---@return            string|nil   error
function Accounts.CloseAccount(accountId)
    local account = _getAccount(accountId)
    if not account then
        return false, 'account_not_found'
    end
    if account.is_active == 0 then
        return false, 'account_already_closed'
    end

    -- Verify all holdings are zero. Any non-zero balance blocks closure.
    local holdings = DB.query(
        'SELECT `currency_key`, `amount` FROM `lw_account_holdings` WHERE `account_id` = ? AND `amount` > 0',
        { accountId }
    )
    if #holdings > 0 then
        return false, 'account_not_empty'
    end

    DB.update(
        'UPDATE `lw_accounts` SET `is_active` = 0, `closed_at` = NOW() WHERE `account_id` = ?',
        { accountId }
    )

    return true
end

-- ---------------------------------------------------------------------------
-- Reads
-- ---------------------------------------------------------------------------

---Returns the account row for a given accountId, or nil if not found.
---@param  accountId  string
---@return            table|nil
function Accounts.GetAccount(accountId)
    return _getAccount(accountId)
end

---Returns all accounts for an entity, ordered by created_at ascending.
---Includes both active and closed accounts.
---@param  entityId    string
---@param  entityType  string
---@return             table[]
function Accounts.GetAccountsByEntity(entityId, entityType)
    return DB.query(
        'SELECT `account_id`, `bank_id`, `is_active`, `created_at`, `closed_at` FROM `lw_accounts` WHERE `entity_id` = ? AND `entity_type` = ? ORDER BY `created_at` ASC',
        { entityId, entityType }
    )
end

---Returns the balance for one currency in an account. Returns 0 if no row exists.
---@param  accountId    string
---@param  currencyKey  string
---@return              number
function Accounts.GetAccountBalance(accountId, currencyKey)
    local row = DB.single(
        'SELECT `amount` FROM `lw_account_holdings` WHERE `account_id` = ? AND `currency_key` = ?',
        { accountId, currencyKey }
    )
    return row and tonumber(row.amount) or 0
end

-- ---------------------------------------------------------------------------
-- Writes
-- ---------------------------------------------------------------------------

---Deposits physical currency from an entity wallet into an account.
---The currency must be depositable. The wallet is debited; the account is credited.
---
---Debit is a standalone conditional UPDATE. Credit + ledger write are atomic.
---On credit failure the wallet debit is compensated.
---@param  accountId    string
---@param  entityId     string   wallet to debit
---@param  entityType   string
---@param  currencyKey  string   must have is_depositable = true
---@param  amount       number   must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
function Accounts.AccountDeposit(accountId, entityId, entityType, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end
    if not Currencies.IsDepositable(currencyKey) then
        return false, 'currency_not_depositable'
    end

    local account = _getAccount(accountId)
    if not account then    return false, 'account_not_found'   end
    if account.is_active == 0 then return false, 'account_closed' end

    -- Atomic conditional debit from entity wallet.
    local affected = DB.update(
        'UPDATE `lw_wallet_holdings` SET `amount` = `amount` - ? WHERE `entity_id` = ? AND `entity_type` = ? AND `currency_key` = ? AND `amount` >= ?',
        { amount, entityId, entityType, currencyKey, amount }
    )

    if affected == 0 then
        return false, 'insufficient_funds'
    end

    -- Credit account and write ledger atomically. Compensate on failure.
    local ok = DB.transaction({
        {
            query = [[
                INSERT INTO `lw_account_holdings` (`account_id`, `currency_key`, `amount`)
                VALUES (?, ?, ?)
                ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
            ]],
            values = { accountId, currencyKey, amount },
        },
        {
            query  = Transactions.SQL,
            values = Transactions.BuildValues({
                fromEntityId   = entityId,
                fromEntityType = entityType,
                fromAccountId  = nil,
                toEntityId     = account.entity_id,
                toEntityType   = account.entity_type,
                toAccountId    = accountId,
                currencyKey    = currencyKey,
                amount         = amount,
                memo           = memo,
            }),
        },
    })

    if not ok then
        -- Compensate: return the deducted cash to the entity wallet.
        DB.update(
            [[
                INSERT INTO `lw_wallet_holdings` (`entity_id`, `entity_type`, `currency_key`, `amount`)
                VALUES (?, ?, ?, ?)
                ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
            ]],
            { entityId, entityType, currencyKey, amount }
        )
        return false, 'transaction_failed'
    end

    return true
end

---Withdraws currency from an account into an entity wallet.
---The currency must be depositable. Account is debited; wallet is credited.
---
---Debit is a standalone conditional UPDATE. Credit + ledger write are atomic.
---On credit failure the account debit is compensated.
---@param  accountId    string
---@param  entityId     string   wallet to credit
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number   must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
function Accounts.AccountWithdraw(accountId, entityId, entityType, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end
    if not Currencies.IsDepositable(currencyKey) then
        return false, 'currency_not_depositable'
    end

    local account = _getAccount(accountId)
    if not account then    return false, 'account_not_found'   end
    if account.is_active == 0 then return false, 'account_closed' end

    -- Atomic conditional debit from account.
    local affected = DB.update(
        'UPDATE `lw_account_holdings` SET `amount` = `amount` - ? WHERE `account_id` = ? AND `currency_key` = ? AND `amount` >= ?',
        { amount, accountId, currencyKey, amount }
    )

    if affected == 0 then
        return false, 'insufficient_funds'
    end

    -- Credit wallet and write ledger atomically. Compensate on failure.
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
                fromEntityId   = account.entity_id,
                fromEntityType = account.entity_type,
                fromAccountId  = accountId,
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
        _creditAccount(accountId, currencyKey, amount)
        return false, 'transaction_failed'
    end

    return true
end

---Transfers currency between two accounts. Works across banks.
---Both accounts must be active. Currency must be depositable.
---
---Debit is a standalone conditional UPDATE. Credit + ledger write are atomic.
---On credit failure the source account debit is compensated.
---@param  fromAccountId  string
---@param  toAccountId    string
---@param  currencyKey    string
---@param  amount         number   must be positive
---@param  memo           string|nil
---@return                boolean      success
---@return                string|nil   error
function Accounts.AccountTransfer(fromAccountId, toAccountId, currencyKey, amount, memo)
    if type(amount) ~= 'number' or amount <= 0 then
        return false, 'invalid_amount'
    end
    if not Currencies.IsValid(currencyKey) then
        return false, 'invalid_currency'
    end
    if not Currencies.IsDepositable(currencyKey) then
        return false, 'currency_not_depositable'
    end
    if fromAccountId == toAccountId then
        return false, 'same_account'
    end

    local fromAccount = _getAccount(fromAccountId)
    if not fromAccount then          return false, 'source_account_not_found' end
    if fromAccount.is_active == 0 then return false, 'source_account_closed'   end

    local toAccount = _getAccount(toAccountId)
    if not toAccount then          return false, 'dest_account_not_found' end
    if toAccount.is_active == 0 then return false, 'dest_account_closed'   end

    -- Atomic conditional debit from source account.
    local affected = DB.update(
        'UPDATE `lw_account_holdings` SET `amount` = `amount` - ? WHERE `account_id` = ? AND `currency_key` = ? AND `amount` >= ?',
        { amount, fromAccountId, currencyKey, amount }
    )

    if affected == 0 then
        return false, 'insufficient_funds'
    end

    -- Credit destination and write ledger atomically. Compensate on failure.
    local ok = DB.transaction({
        {
            query = [[
                INSERT INTO `lw_account_holdings` (`account_id`, `currency_key`, `amount`)
                VALUES (?, ?, ?)
                ON DUPLICATE KEY UPDATE `amount` = `amount` + VALUES(`amount`)
            ]],
            values = { toAccountId, currencyKey, amount },
        },
        {
            query  = Transactions.SQL,
            values = Transactions.BuildValues({
                fromEntityId   = fromAccount.entity_id,
                fromEntityType = fromAccount.entity_type,
                fromAccountId  = fromAccountId,
                toEntityId     = toAccount.entity_id,
                toEntityType   = toAccount.entity_type,
                toAccountId    = toAccountId,
                currencyKey    = currencyKey,
                amount         = amount,
                memo           = memo,
            }),
        },
    })

    if not ok then
        _creditAccount(fromAccountId, currencyKey, amount)
        return false, 'transaction_failed'
    end

    return true
end