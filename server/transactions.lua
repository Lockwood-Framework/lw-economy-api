

-- lw_transactions is the raw ledger. Rows are retained for Config.Archival.RawRetentionDays
-- then dropped by the archival job after being rolled into daily summaries.
-- from/to entity fields are nullable — nil entity_id with entity_type 'system'
-- represents the economy system as a source or sink.
exports['lw-db']:RegisterMigration('lw-economy-api', '003_create_transactions', [[
    CREATE TABLE IF NOT EXISTS `lw_transactions` (
        `id`               BIGINT UNSIGNED  NOT NULL AUTO_INCREMENT,
        `from_entity_id`   VARCHAR(32)      NULL,
        `from_entity_type` VARCHAR(16)      NOT NULL,
        `from_account_id`  VARCHAR(64)      NULL,
        `to_entity_id`     VARCHAR(32)      NULL,
        `to_entity_type`   VARCHAR(16)      NOT NULL,
        `to_account_id`    VARCHAR(64)      NULL,
        `currency_key`     VARCHAR(32)      NOT NULL,
        `amount`           DECIMAL(15, 2)   NOT NULL,
        `memo`             VARCHAR(255)     NULL,
        `created_at`       TIMESTAMP        NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`id`),
        INDEX `idx_from_entity` (`from_entity_id`, `from_entity_type`),
        INDEX `idx_to_entity`   (`to_entity_id`,   `to_entity_type`),
        INDEX `idx_created_at`  (`created_at`)
    )
]])

-- lw_transaction_summaries holds all archival tiers in a single table.
-- bucket_type distinguishes the tier. bucket_date is the start of the period.
-- One row per entity + currency + tier + period. Never updated once created.
exports['lw-db']:RegisterMigration('lw-economy-api', '004_create_transaction_summaries', [[
    CREATE TABLE IF NOT EXISTS `lw_transaction_summaries` (
        `id`                BIGINT UNSIGNED  NOT NULL AUTO_INCREMENT,
        `entity_id`         VARCHAR(32)      NOT NULL,
        `entity_type`       VARCHAR(16)      NOT NULL,
        `currency_key`      VARCHAR(32)      NOT NULL,
        `bucket_type`       VARCHAR(16)      NOT NULL,
        `bucket_date`       DATE             NOT NULL,
        `total_credits`     DECIMAL(15, 2)   NOT NULL DEFAULT 0,
        `total_debits`      DECIMAL(15, 2)   NOT NULL DEFAULT 0,
        `transaction_count` INT UNSIGNED     NOT NULL DEFAULT 0,
        `created_at`        TIMESTAMP        NOT NULL DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (`id`),
        UNIQUE KEY `uq_bucket` (`entity_id`, `entity_type`, `currency_key`, `bucket_type`, `bucket_date`),
        INDEX `idx_bucket_type_date` (`bucket_type`, `bucket_date`)
    )
]])

-- ---------------------------------------------------------------------------
-- Transactions module
-- ---------------------------------------------------------------------------
Transactions = {}

local DB

---Called from main.lua inside lw-db:ready. Caches the DB handle.
function Transactions.Init()
    DB = exports['lw-db']:DB()
end

-- ---------------------------------------------------------------------------
-- Shared SQL primitives
-- Used by wallet.lua and accounts.lua to embed the ledger INSERT inside their
-- own DB.transaction() calls, keeping money movement and ledger write atomic.
-- ---------------------------------------------------------------------------

---The canonical INSERT statement for lw_transactions.
---Use with Transactions.BuildValues() to construct the values array.
Transactions.SQL = [[
    INSERT INTO `lw_transactions`
        (`from_entity_id`, `from_entity_type`, `from_account_id`,
         `to_entity_id`,   `to_entity_type`,   `to_account_id`,
         `currency_key`, `amount`, `memo`)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
]]

---Builds the values array for Transactions.SQL from a data table.
---All fields except currencyKey and amount are optional.
---@param  data  table
---@return       table
function Transactions.BuildValues(data)
    return {
        data.fromEntityId   or nil,
        data.fromEntityType or 'system',
        data.fromAccountId  or nil,
        data.toEntityId     or nil,
        data.toEntityType   or 'system',
        data.toAccountId    or nil,
        data.currencyKey,
        data.amount,
        data.memo           or nil,
    }
end

-- ---------------------------------------------------------------------------
-- Standalone write
-- For callers that do not need atomicity with a money movement (e.g. account
-- operations that handle their own locking, or admin corrections).
-- Must be called inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------

---Writes a single transaction record to the ledger.
---@param  data  table   same shape as BuildValues expects
function Transactions.Record(data)
    DB.update(Transactions.SQL, Transactions.BuildValues(data))
end

-- ---------------------------------------------------------------------------
-- Reads
-- Only the raw lw_transactions table is exposed here. Summaries are internal
-- to the archival system and are not queryable via exports.
-- ---------------------------------------------------------------------------

---Returns recent transactions for an entity (as sender or receiver).
---Only queries the raw ledger — history older than RawRetentionDays is not
---available at this granularity by design.
---@param  entityId    string
---@param  entityType  string
---@param  limit       number|nil   defaults to 50, capped at 200
---@param  offset      number|nil   defaults to 0
---@return             table[]
function Transactions.GetHistory(entityId, entityType, limit, offset)
    local cap <const> = 200
    limit  = math.min(math.max(math.floor(limit  or 50), 1), cap)
    offset = math.max(math.floor(offset or 0), 0)

    return DB.query(
        [[
            SELECT
                `id`, `from_entity_id`, `from_entity_type`, `from_account_id`,
                `to_entity_id`, `to_entity_type`, `to_account_id`,
                `currency_key`, `amount`, `memo`, `created_at`
            FROM `lw_transactions`
            WHERE
                (`from_entity_id` = ? AND `from_entity_type` = ?)
                OR
                (`to_entity_id`   = ? AND `to_entity_type`   = ?)
            ORDER BY `created_at` DESC
            LIMIT ? OFFSET ?
        ]],
        { entityId, entityType, entityId, entityType, limit, offset }
    )
end

---Returns recent transactions for a specific account (as sender or receiver).
---@param  accountId  string
---@param  limit      number|nil   defaults to 50, capped at 200
---@param  offset     number|nil   defaults to 0
---@return            table[]
function Transactions.GetAccountHistory(accountId, limit, offset)
    local cap <const> = 200
    limit  = math.min(math.max(math.floor(limit  or 50), 1), cap)
    offset = math.max(math.floor(offset or 0), 0)

    return DB.query(
        [[
            SELECT
                `id`, `from_entity_id`, `from_entity_type`, `from_account_id`,
                `to_entity_id`, `to_entity_type`, `to_account_id`,
                `currency_key`, `amount`, `memo`, `created_at`
            FROM `lw_transactions`
            WHERE `from_account_id` = ? OR `to_account_id` = ?
            ORDER BY `created_at` DESC
            LIMIT ? OFFSET ?
        ]],
        { accountId, accountId, limit, offset }
    )
end