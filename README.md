# lw-economy-api

**Phase:** API  
**Purpose:** Currency holdings, transactions, and ledger for all entities on the server.  
**Dependencies:** `lw-db`, `lw-shared`, `lw-characters-api`  
**Dependency of:** everything that touches money

---

## Overview

lw-economy-api is a data and API layer. It owns:

- **Currency type registry** — config-driven, reconciled against the DB on every boot
- **On-hand wallets** — physical currency held by characters, orgs, or any other entity
- **Bank accounts** — abstract balances registered and managed by `lw-banking`
- **Exchange rates** — written by `lw-market`, read by anyone
- **Transaction ledger** — immutable record of every money movement
- **Tiered archival** — automatic rollup and pruning of old ledger data

It does not own: economic simulation (lw-market), banking gameplay (lw-banking), or legal risk from carrying dirty money (lw-crime).

---

## Important: Thread Requirement

All exports that touch the database are synchronous wrappers around `oxmysql`. **Callers must be inside a `Citizen.CreateThread`.** Calling sync exports from the top level of a script or from a non-threaded event handler will error.

Exchange rate reads (`GetExchangeRate`, `GetAllExchangeRates`) and currency type reads (`GetCurrencyTypes`, `GetCurrencyType`) are in-memory and do not require a thread.

---

## Currency Types

Currencies are defined in `server/config.lua` under `Config.Currencies`. The resource reconciles config against the database on every boot:

- **Adding a currency** — add an entry to config and restart. All existing entities start at 0 for that currency.
- **Removing a currency** — remove the entry from config and restart. **All holdings data for that currency is permanently deleted.** The console will warn loudly before this happens.
- **Updating label/symbol/flags** — change the values in config and restart. Takes effect immediately.

### Default currencies

| Key | Label | Physical | Depositable | Dirty |
|---|---|---|---|---|
| `cash` | Cash | ✓ | ✓ | — |
| `gold_coin` | Gold Coin | ✓ | — | — |
| `dirty_money` | Dirty Money | ✓ | — | ✓ |

`is_dirty` is a flag only. Legal risk from carrying dirty money is handled by `lw-crime`, not here.

Only currencies with `is_depositable = true` can be deposited into bank accounts. By default, only `cash` qualifies.

---

## Events

### Fired by this resource

| Event | Payload | When |
|---|---|---|
| `lw-economy-api:ready` | — | Boot complete, DB live, all modules initialised |
| `lw-economy-api:fundsAdded` | `{ entityId, entityType, currencyKey, amount }` | `AddFunds` succeeds |
| `lw-economy-api:fundsRemoved` | `{ entityId, entityType, currencyKey, amount }` | `RemoveFunds` succeeds |
| `lw-economy-api:transferComplete` | `{ fromEntityId, fromEntityType, toEntityId, toEntityType, currencyKey, amount }` | `Transfer` succeeds |
| `lw-economy-api:accountRegistered` | `{ accountId, entityId, entityType, bankId }` | `RegisterAccount` succeeds |
| `lw-economy-api:accountClosed` | `{ accountId }` | `CloseAccount` succeeds |
| `lw-economy-api:exchangeRateUpdated` | `{ fromCurrency, toCurrency, rate, previous }` | `SetExchangeRate` succeeds |

---

## Exports

### Currency types

```lua
-- Returns all active currency type definitions keyed by currency key.
-- In-memory. No thread required.
exports['lw-economy-api']:GetCurrencyTypes()
-- → table<string, { key, label, symbol, is_dirty, is_physical, is_depositable }>

-- Returns a single currency definition, or nil if the key is unknown.
-- In-memory. No thread required.
exports['lw-economy-api']:GetCurrencyType(key)
-- → table|nil
```

### Wallet reads

```lua
-- Returns all held currency balances for an entity.
-- Currencies with no row are absent from the result — treat missing keys as 0.
exports['lw-economy-api']:GetWallet(entityId, entityType)
-- → table<string, number>   { currency_key = amount }

-- Returns the on-hand balance for one currency. Returns 0 if no row exists.
exports['lw-economy-api']:GetBalance(entityId, entityType, currencyKey)
-- → number
```

### Wallet writes

On-hand currency can never go negative. All write exports return `boolean, string|nil`.

```lua
-- Adds funds from the system. No source is debited.
exports['lw-economy-api']:AddFunds(entityId, entityType, currencyKey, amount, memo)

-- Removes funds into the system. Returns false + 'insufficient_funds' if balance is too low.
exports['lw-economy-api']:RemoveFunds(entityId, entityType, currencyKey, amount, memo)

-- Transfers on-hand currency between two entity wallets.
-- Returns false + 'insufficient_funds' if source cannot cover the amount.
-- Returns false + 'same_entity' if from and to are identical.
exports['lw-economy-api']:Transfer(fromEntityId, fromEntityType, toEntityId, toEntityType, currencyKey, amount, memo)
```

### Account reads

```lua
-- Returns the account row { account_id, entity_id, entity_type, bank_id, is_active, created_at, closed_at }
-- or nil if not found.
exports['lw-economy-api']:GetAccount(accountId)

-- Returns all accounts for an entity, active and closed, ordered by created_at ASC.
exports['lw-economy-api']:GetAccountsByEntity(entityId, entityType)
-- → table[]

-- Returns the balance for one currency in an account. Returns 0 if no row exists.
exports['lw-economy-api']:GetAccountBalance(accountId, currencyKey)
-- → number
```

### Account writes

```lua
-- Registers a new account. lw-banking generates the accountId.
-- Returns false + 'account_exists' if accountId is already registered.
exports['lw-economy-api']:RegisterAccount(accountId, entityId, entityType, bankId)

-- Closes an account. All currency balances must be zero first.
-- Returns false + 'account_not_empty' if any balance is non-zero.
-- The row is retained for ledger history. Hard deletion is not supported.
exports['lw-economy-api']:CloseAccount(accountId)

-- Deposits physical currency from an entity wallet into an account.
-- currencyKey must have is_depositable = true.
-- Wallet is debited; account is credited. Atomic via saga pattern.
exports['lw-economy-api']:AccountDeposit(accountId, entityId, entityType, currencyKey, amount, memo)

-- Withdraws currency from an account into an entity wallet.
-- currencyKey must have is_depositable = true.
-- Account is debited; wallet is credited. Atomic via saga pattern.
exports['lw-economy-api']:AccountWithdraw(accountId, entityId, entityType, currencyKey, amount, memo)

-- Transfers currency between two accounts. Works across banks.
-- Both accounts must be active. currencyKey must have is_depositable = true.
exports['lw-economy-api']:AccountTransfer(fromAccountId, toAccountId, currencyKey, amount, memo)
```

### Exchange rates

```lua
-- Returns the rate from one currency to another, or nil if no rate is set.
-- Returns 1.0 if fromCurrency == toCurrency.
-- In-memory. No thread required.
exports['lw-economy-api']:GetExchangeRate(fromCurrency, toCurrency)
-- → number|nil

-- Returns all known rates.
-- Shape: { [fromCurrency] = { [toCurrency] = rate } }
-- In-memory. No thread required.
exports['lw-economy-api']:GetAllExchangeRates()
-- → table

-- Sets a rate. Called by lw-market. Both currencies must exist in the registry.
-- Fires lw-economy-api:exchangeRateUpdated on success.
exports['lw-economy-api']:SetExchangeRate(fromCurrency, toCurrency, rate)
-- → boolean, string|nil
```

Rates are directional — `cash → gold_coin` and `gold_coin → cash` are separate values. lw-market owns the simulation that determines these rates. Economy-api stores whatever it's given.

No rates are set on boot. lw-market is responsible for seeding initial rates when it starts.

### Transaction history

Raw ledger only. History older than `Config.Archival.RawRetentionDays` is not available at transaction granularity by design — it has been rolled into summary buckets.

```lua
-- Returns recent transactions where the entity appears as sender or receiver.
exports['lw-economy-api']:GetTransactionHistory(entityId, entityType, limit, offset)
-- limit defaults to 50, capped at 200. offset defaults to 0.
-- → table[]

-- Returns recent transactions where the account appears as sender or receiver.
exports['lw-economy-api']:GetAccountTransactionHistory(accountId, limit, offset)
-- → table[]
```

Transaction row shape:

```lua
{
    id               = number,
    from_entity_id   = string|nil,   -- nil when source is the system
    from_entity_type = string,        -- 'character', 'org', 'system', etc.
    from_account_id  = string|nil,
    to_entity_id     = string|nil,
    to_entity_type   = string,
    to_account_id    = string|nil,
    currency_key     = string,
    amount           = number,
    memo             = string|nil,
    created_at       = string,        -- 'YYYY-MM-DD HH:MM:SS'
}
```

---

## Error strings

| Error | Meaning |
|---|---|
| `invalid_amount` | Amount is not a positive number |
| `invalid_currency` | Currency key not in registry |
| `currency_not_depositable` | Currency does not have `is_depositable = true` |
| `insufficient_funds` | Source wallet or account balance too low |
| `same_entity` | Transfer source and destination are identical |
| `same_account` | Account transfer source and destination are identical |
| `account_exists` | accountId already registered |
| `account_not_found` | No account row for that accountId |
| `account_closed` | Account is closed (`is_active = 0`) |
| `account_not_empty` | CloseAccount attempted with non-zero balance |
| `invalid_rate` | Rate is not a positive number |
| `invalid_from_currency` | fromCurrency not in registry |
| `invalid_to_currency` | toCurrency not in registry |
| `same_currency` | SetExchangeRate called with identical currencies |
| `transaction_failed` | DB transaction failed after debit; compensation applied |

---

## Atomicity model

lw-economy-api uses a **saga pattern** for all multi-step operations.

**AddFunds** — credit and ledger write are a single `DB.transaction`. Either both happen or neither does.

**RemoveFunds / Transfer / AccountDeposit / AccountWithdraw / AccountTransfer** — the debit is a standalone conditional `UPDATE ... WHERE amount >= ?` (atomic at the DB level). If the debit succeeds, the credit and ledger write run as a single `DB.transaction`. If that second transaction fails, a compensating credit is applied to restore the debited amount. The caller receives `false, 'transaction_failed'`.

In practice the compensation path should never fire on a healthy server. If it does, check your DB for connection issues or constraint violations.

---

## Archival

The archival job runs every `Config.Archival.Interval` real hours (default 6) and processes the transaction ledger in seven ordered steps:

1. Roll raw transactions → daily summaries
2. Roll complete ISO weeks of daily summaries → weekly summaries
3. Roll complete calendar months of daily summaries → monthly summaries, drop constituent dailies
4. Roll complete calendar quarters of weekly summaries → quarterly summaries, drop constituent weeklies
5. Roll complete calendar years of monthly + quarterly summaries → annual summaries, drop both
6. Apply safety-cap deletions for orphaned summaries beyond their configured max age
7. Drop raw transaction rows older than `Config.Archival.RawRetentionDays`

Steps run in strict order. A failure in one step is logged and does not abort subsequent steps.

Summary data is internal and is not queryable via exports.

---

## Configuration reference

```lua
-- server/config.lua

Config.DevMode = false

Config.Currencies = {
    ['key'] = {
        label          = string,   -- display name
        symbol         = string,   -- short display symbol
        is_dirty       = boolean,  -- legal risk flag (lw-crime's concern)
        is_physical    = boolean,  -- can be held on-person
        is_depositable = boolean,  -- can go into a bank account
    },
}

Config.Archival = {
    Interval             = number,  -- real hours between archival job runs
    RawRetentionDays     = number,  -- days to keep raw transaction rows
    DailyMaxAgeDays      = number,  -- safety cap: drop orphaned daily summaries older than this
    WeeklyMaxAgeDays     = number,  -- safety cap: drop orphaned weekly summaries older than this
    MonthlyMaxAgeDays    = number,  -- safety cap: drop orphaned monthly summaries older than this
    QuarterlyMaxAgeDays  = number,  -- safety cap: drop orphaned quarterly summaries older than this
    AnnualRetentionYears = number|nil,  -- nil = keep annual summaries forever
}
```

---

## Database tables

| Table | Purpose |
|---|---|
| `lw_currency_types` | Registry of active currency definitions |
| `lw_wallet_holdings` | On-hand currency balances per entity per currency (EAV) |
| `lw_accounts` | Account registry — created by lw-banking |
| `lw_account_holdings` | Account balances per account per currency (EAV) |
| `lw_exchange_rates` | Current exchange rates between currency pairs |
| `lw_transactions` | Raw transaction ledger (rolling window) |
| `lw_transaction_summaries` | Archival summary buckets (daily/weekly/monthly/quarterly/annual) |