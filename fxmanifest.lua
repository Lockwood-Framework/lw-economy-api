fx_version 'cerulean'
game 'rdr3'

rdr3_warning 'I acknowledge that this is a prerelease build of RedM, and I am aware my resources *will* become incompatible once RedM ships.'

name        'lw-economy-api'
description 'Currency holdings, transactions, ledger, and archival'
author      'Morgrhim'
version     '1.0.0'

server_scripts {
    '@oxmysql/lib/MySQL.lua',
    'server/config.lua',
    'server/currencies.lua',
    'server/transactions.lua',
    'server/wallet.lua',
    'server/accounts.lua',
    'server/exchange.lua',
    'server/archival.lua',
    'server/main.lua',
}

dependencies {
    'lw-db',
    'lw-shared',
    'lw-characters-api',
}