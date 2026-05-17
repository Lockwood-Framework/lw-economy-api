

-- lw-db:ready fires after all migrations have run and the DB is live.
-- All module Init() calls, currency reconciliation, and scheduler start here.
-- Migrations are registered at the top level of each module file — they have
-- already been queued by the time this handler fires.
AddEventHandler('lw-db:ready', function()
    Citizen.CreateThread(function()
        Currencies.Reconcile()
        Transactions.Init()
        Wallet.Init()
        Accounts.Init()
        Exchange.Init()
        Archival.Init()
        Archival.StartScheduler()

        TriggerEvent('lw-economy-api:ready')
        print('^2[lw-economy-api] Ready.^7')
    end)
end)

-- ---------------------------------------------------------------------------
-- Exports — Currency types
-- Read-only. In-memory after boot. No DB round-trip needed.
-- ---------------------------------------------------------------------------

---Returns all active currency type definitions keyed by currency key.
---@return table<string, table>
local function GetCurrencyTypes()
    return Currencies.GetAll()
end

---Returns a single currency type definition, or nil if the key is unknown.
---@param  key  string
---@return      table|nil
local function GetCurrencyType(key)
    return Currencies.Get(key)
end

exports('GetCurrencyTypes', GetCurrencyTypes)
exports('GetCurrencyType',  GetCurrencyType)

-- ---------------------------------------------------------------------------
-- Exports — Wallet reads
-- Callers must be inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------

---Returns all held currency balances for an entity.
---Absent currencies are not included — treat missing keys as 0.
---@param  entityId    string
---@param  entityType  string
---@return             table<string, number>
local function GetWallet(entityId, entityType)
    return Wallet.GetWallet(entityId, entityType)
end

---Returns the on-hand balance for one currency. Returns 0 if no row exists.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@return              number
local function GetBalance(entityId, entityType, currencyKey)
    return Wallet.GetBalance(entityId, entityType, currencyKey)
end

exports('GetWallet',  GetWallet)
exports('GetBalance', GetBalance)

-- ---------------------------------------------------------------------------
-- Exports — Wallet writes
-- Callers must be inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------

---Adds funds to an entity wallet from the system. No source is debited.
---Fires lw-economy-api:fundsAdded on success.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number     must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
local function AddFunds(entityId, entityType, currencyKey, amount, memo)
    local ok, err = Wallet.AddFunds(entityId, entityType, currencyKey, amount, memo)
    if ok then
        TriggerEvent('lw-economy-api:fundsAdded', {
            entityId    = entityId,
            entityType  = entityType,
            currencyKey = currencyKey,
            amount      = amount,
        })
    end
    return ok, err
end

---Removes funds from an entity wallet into the system. No destination is credited.
---On-hand currency cannot go negative. Returns false if balance is insufficient.
---Fires lw-economy-api:fundsRemoved on success.
---@param  entityId     string
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number     must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
local function RemoveFunds(entityId, entityType, currencyKey, amount, memo)
    local ok, err = Wallet.RemoveFunds(entityId, entityType, currencyKey, amount, memo)
    if ok then
        TriggerEvent('lw-economy-api:fundsRemoved', {
            entityId    = entityId,
            entityType  = entityType,
            currencyKey = currencyKey,
            amount      = amount,
        })
    end
    return ok, err
end

---Transfers on-hand currency between two entity wallets.
---Will not overdraw source. Fires lw-economy-api:transferComplete on success.
---@param  fromEntityId    string
---@param  fromEntityType  string
---@param  toEntityId      string
---@param  toEntityType    string
---@param  currencyKey     string
---@param  amount          number     must be positive
---@param  memo            string|nil
---@return                 boolean      success
---@return                 string|nil   error
local function Transfer(fromEntityId, fromEntityType, toEntityId, toEntityType, currencyKey, amount, memo)
    local ok, err = Wallet.Transfer(fromEntityId, fromEntityType, toEntityId, toEntityType, currencyKey, amount, memo)
    if ok then
        TriggerEvent('lw-economy-api:transferComplete', {
            fromEntityId   = fromEntityId,
            fromEntityType = fromEntityType,
            toEntityId     = toEntityId,
            toEntityType   = toEntityType,
            currencyKey    = currencyKey,
            amount         = amount,
        })
    end
    return ok, err
end

exports('AddFunds',    AddFunds)
exports('RemoveFunds', RemoveFunds)
exports('Transfer',    Transfer)

-- ---------------------------------------------------------------------------
-- Exports — Account reads
-- Callers must be inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------

---Returns the account row for a given accountId, or nil.
---@param  accountId  string
---@return            table|nil
local function GetAccount(accountId)
    return Accounts.GetAccount(accountId)
end

---Returns all accounts for an entity, active and closed, ordered by created_at.
---@param  entityId    string
---@param  entityType  string
---@return             table[]
local function GetAccountsByEntity(entityId, entityType)
    return Accounts.GetAccountsByEntity(entityId, entityType)
end

---Returns the balance for one currency in an account. Returns 0 if no row.
---@param  accountId    string
---@param  currencyKey  string
---@return              number
local function GetAccountBalance(accountId, currencyKey)
    return Accounts.GetAccountBalance(accountId, currencyKey)
end

exports('GetAccount',          GetAccount)
exports('GetAccountsByEntity', GetAccountsByEntity)
exports('GetAccountBalance',   GetAccountBalance)

-- ---------------------------------------------------------------------------
-- Exports — Account writes
-- Callers must be inside a Citizen.CreateThread.
-- ---------------------------------------------------------------------------

---Registers a new account. Called by lw-banking when a player opens an account.
---lw-banking is responsible for generating the accountId.
---Fires lw-economy-api:accountRegistered on success.
---@param  accountId   string
---@param  entityId    string
---@param  entityType  string
---@param  bankId      string
---@return             boolean      success
---@return             string|nil   error
local function RegisterAccount(accountId, entityId, entityType, bankId)
    local ok, err = Accounts.RegisterAccount(accountId, entityId, entityType, bankId)
    if ok then
        TriggerEvent('lw-economy-api:accountRegistered', {
            accountId  = accountId,
            entityId   = entityId,
            entityType = entityType,
            bankId     = bankId,
        })
    end
    return ok, err
end

---Closes an account. All currency balances must be zero first.
---Row is retained for ledger history. Fires lw-economy-api:accountClosed on success.
---@param  accountId  string
---@return            boolean      success
---@return            string|nil   error
local function CloseAccount(accountId)
    local ok, err = Accounts.CloseAccount(accountId)
    if ok then
        TriggerEvent('lw-economy-api:accountClosed', { accountId = accountId })
    end
    return ok, err
end

---Deposits physical currency from an entity wallet into an account.
---Currency must have is_depositable = true.
---@param  accountId    string
---@param  entityId     string   wallet to debit
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number   must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
local function AccountDeposit(accountId, entityId, entityType, currencyKey, amount, memo)
    return Accounts.AccountDeposit(accountId, entityId, entityType, currencyKey, amount, memo)
end

---Withdraws currency from an account into an entity wallet.
---Currency must have is_depositable = true.
---@param  accountId    string
---@param  entityId     string   wallet to credit
---@param  entityType   string
---@param  currencyKey  string
---@param  amount       number   must be positive
---@param  memo         string|nil
---@return              boolean      success
---@return              string|nil   error
local function AccountWithdraw(accountId, entityId, entityType, currencyKey, amount, memo)
    return Accounts.AccountWithdraw(accountId, entityId, entityType, currencyKey, amount, memo)
end

---Transfers currency between two accounts. Works across banks.
---Both accounts must be active. Currency must have is_depositable = true.
---@param  fromAccountId  string
---@param  toAccountId    string
---@param  currencyKey    string
---@param  amount         number   must be positive
---@param  memo           string|nil
---@return                boolean      success
---@return                string|nil   error
local function AccountTransfer(fromAccountId, toAccountId, currencyKey, amount, memo)
    return Accounts.AccountTransfer(fromAccountId, toAccountId, currencyKey, amount, memo)
end

exports('RegisterAccount', RegisterAccount)
exports('CloseAccount',    CloseAccount)
exports('AccountDeposit',  AccountDeposit)
exports('AccountWithdraw', AccountWithdraw)
exports('AccountTransfer', AccountTransfer)

-- ---------------------------------------------------------------------------
-- Exports — Exchange rates
-- GetExchangeRate and GetAllExchangeRates are in-memory reads, no thread needed.
-- SetExchangeRate writes to DB — caller must be inside a Citizen.CreateThread.
-- exchangeRateUpdated is fired directly by Exchange.SetRate — not here.
-- ---------------------------------------------------------------------------

---Returns the exchange rate from one currency to another, or nil if unknown.
---Returns 1.0 if fromCurrency == toCurrency.
---@param  fromCurrency  string
---@param  toCurrency    string
---@return               number|nil
local function GetExchangeRate(fromCurrency, toCurrency)
    return Exchange.GetRate(fromCurrency, toCurrency)
end

---Returns all known exchange rates.
---Shape: { [fromCurrency] = { [toCurrency] = rate } }
---@return  table
local function GetAllExchangeRates()
    return Exchange.GetAllRates()
end

---Sets the exchange rate between two currencies. Called by lw-market.
---Both currencies must exist in the registry.
---@param  fromCurrency  string
---@param  toCurrency    string
---@param  rate          number   must be positive
---@return               boolean      success
---@return               string|nil   error
local function SetExchangeRate(fromCurrency, toCurrency, rate)
    return Exchange.SetRate(fromCurrency, toCurrency, rate)
end

exports('GetExchangeRate',    GetExchangeRate)
exports('GetAllExchangeRates', GetAllExchangeRates)
exports('SetExchangeRate',    SetExchangeRate)

-- ---------------------------------------------------------------------------
-- Exports — Transaction history
-- Raw ledger only. Callers must be inside a Citizen.CreateThread.
-- Summaries are internal to the archival system and are not exposed.
-- ---------------------------------------------------------------------------

---Returns recent transactions for an entity. Raw ledger only —
---history older than Config.Archival.RawRetentionDays is not available.
---@param  entityId    string
---@param  entityType  string
---@param  limit       number|nil   defaults to 50, capped at 200
---@param  offset      number|nil   defaults to 0
---@return             table[]
local function GetTransactionHistory(entityId, entityType, limit, offset)
    return Transactions.GetHistory(entityId, entityType, limit, offset)
end

---Returns recent transactions for an account. Raw ledger only.
---@param  accountId  string
---@param  limit      number|nil   defaults to 50, capped at 200
---@param  offset     number|nil   defaults to 0
---@return            table[]
local function GetAccountTransactionHistory(accountId, limit, offset)
    return Transactions.GetAccountHistory(accountId, limit, offset)
end

exports('GetTransactionHistory',        GetTransactionHistory)
exports('GetAccountTransactionHistory', GetAccountTransactionHistory)