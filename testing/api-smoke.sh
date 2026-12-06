#!/usr/bin/env bash
# API checks against a local PocketBase (`npm run pb` first). Creates two
# throwaway users through the superuser API and checks that:
#   - each user only sees and links their own records
#   - debt payments move the debt balance
#   - /api/sync/{collection} creates, then updates, by external_id
#   - API tokens act as their member until revoked, and can't mint sign-ins (members, email changes)
#   - sign-ins are rate limited
#   - fills put money in envelopes, keep Available's figures and can be undone
#   - SimpleFIN connections pull accounts, balances and transactions (against testing/fixtures/simplefin-mock.cjs)
set -euo pipefail

B="${PB_URL:-http://localhost:8090}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@local.test}"
ADMIN_PASSWORD="${ADMIN_PASSWORD:-admin12345678}"
FAILS=0

j() { curl -s -H "Content-Type: application/json" "$@"; }
field() { python3 -c "import sys,json; d=json.load(sys.stdin); print(d$1)"; }
check() { if [ "$2" == "$3" ]; then echo "ok   $1"; else echo "FAIL $1 (got '$2', want '$3')"; FAILS=$((FAILS+1)); fi; }

ST=$(j -X POST "$B/api/collections/_superusers/auth-with-password" \
  -d "{\"identity\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PASSWORD\"}" | field '["token"]')

RUN=$RANDOM$RANDOM
token_for() {
  j -H "Authorization: $ST" -X POST "$B/api/collections/users/records" \
    -d "{\"email\":\"$1-$RUN@smoke.test\",\"password\":\"password123\",\"passwordConfirm\":\"password123\"}" > /dev/null
  j -X POST "$B/api/collections/users/auth-with-password" \
    -d "{\"identity\":\"$1-$RUN@smoke.test\",\"password\":\"password123\"}" | field '["token"]'
}
A="Authorization: $(token_for a)"
OTHER="Authorization: $(token_for b)"

check "sign-ins are rate limited" "$(j -H "Authorization: $ST" "$B/api/settings" | python3 -c 'import sys,json; r=json.load(sys.stdin)["rateLimits"]; print(r["enabled"], [(x["label"], x["maxRequests"], x["duration"]) for x in r["rules"] if x["label"] == "*:auth"])')" "True [('*:auth', 10, 60)]"
check "public sign-up is closed" \
  "$(j -X POST "$B/api/collections/users/records" -d '{"email":"x@smoke.test","password":"password123","passwordConfirm":"password123"}' | field '["status"]')" "403"

ENV=$(j -H "$A" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Groceries","color":"mint"}' | field '["id"]')
check "owner is filled in from the token" "$(j -H "$A" "$B/api/collections/envelopes/records/$ENV" | field '["name"]')" "Groceries"
check "anonymous list is empty" "$(j "$B/api/collections/envelopes/records" | field '["totalItems"]')" "0"
check "another user can't see it" "$(j -H "$OTHER" "$B/api/collections/envelopes/records" | field '["totalItems"]')" "0"
check "another user can't spend from it" \
  "$(j -H "$OTHER" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"envelope\":\"$ENV\",\"date\":\"2026-11-21\",\"amount\":5}" | field '["status"]')" "400"

DEBT=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"Visa","balance":1000}' | field '["id"]')
PAY=$(j -H "$A" -X POST "$B/api/collections/debt_payments/records" -d "{\"debt\":\"$DEBT\",\"amount\":250,\"date\":\"2026-11-20\"}" | field '["id"]')
check "payment lowers balance" "$(j -H "$A" "$B/api/collections/debts/records/$DEBT" | field '["balance"]')" "750"
j -H "$A" -X PATCH "$B/api/collections/debt_payments/records/$PAY" -d '{"amount":100}' > /dev/null
check "editing a payment adjusts balance" "$(j -H "$A" "$B/api/collections/debts/records/$DEBT" | field '["balance"]')" "900"
j -H "$A" -X DELETE "$B/api/collections/debt_payments/records/$PAY" > /dev/null
check "deleting a payment restores balance" "$(j -H "$A" "$B/api/collections/debts/records/$DEBT" | field '["balance"]')" "1000"
check "another user can't link my debt to their asset" \
  "$(j -H "$OTHER" -X POST "$B/api/collections/assets/records" -d "{\"name\":\"Car\",\"value\":1,\"debts\":[\"$DEBT\"]}" | field '["status"]')" "400"

j -H "$A" -X POST "$B/api/sync/envelopes" -d '{"records":[{"external_id":"env-gas","name":"Gas"}]}' > /dev/null
check "sync creates" "$(j -H "$A" -X POST "$B/api/sync/transactions" \
  -d '{"records":[{"external_id":"tx-1","kind":"expense","envelope_external_id":"env-gas","date":"2026-11-21","amount":45.5}]}' | field '["created"]')" "1"
check "sync updates on re-run" "$(j -H "$A" -X POST "$B/api/sync/transactions" \
  -d '{"records":[{"external_id":"tx-1","kind":"expense","envelope_external_id":"env-gas","date":"2026-11-21","amount":50}]}' | field '["updated"]')" "1"
check "sync rejects unknown fields" "$(j -H "$A" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"z","bogus":1}]}' | field '["status"]')" "400"
check "sync can't reach another user's records" "$(j -H "$OTHER" -X POST "$B/api/sync/transactions" \
  -d '{"records":[{"external_id":"z","kind":"expense","envelope_external_id":"env-gas","date":"2026-11-21","amount":5}]}' | field '["status"]')" "400"
# Accounts: a transaction links to its checking account (asset) or card (debt).
j -H "$A" -X POST "$B/api/sync/assets" -d '{"records":[{"external_id":"acct-chk","name":"Checking","type":"checking","value":100}]}' > /dev/null
j -H "$A" -X POST "$B/api/sync/debts" -d '{"records":[{"external_id":"acct-visa","name":"Visa card","type":"credit_card","balance":300}]}' > /dev/null
TXA=$(j -H "$A" -X POST "$B/api/sync/transactions" \
  -d '{"records":[{"external_id":"tx-acct","kind":"expense","account":"Visa card","account_debt_external_id":"acct-visa","date":"2026-11-21","amount":9}]}' | field '["records"][0]["account_debt"]')
check "sync links a transaction to its card" "$([ -n "$TXA" ] && echo yes)" "yes"
check "card payment names the account it came from" "$(j -H "$A" -X POST "$B/api/sync/debt_payments" \
  -d '{"records":[{"external_id":"pay-acct","debt_external_id":"acct-visa","from_asset_external_id":"acct-chk","date":"2026-11-21","amount":50}]}' | field '["created"]')" "1"
CHK=$(j -H "$A" "$B/api/collections/assets/records?filter=external_id='acct-chk'" | field '["items"][0]["id"]')
check "another user can't link my account to their transaction" \
  "$(j -H "$OTHER" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"account_asset\":\"$CHK\",\"date\":\"2026-11-21\",\"amount\":5}" | field '["status"]')" "400"
j -H "$OTHER" -X POST "$B/api/sync/debts" -d '{"records":[{"external_id":"their-card","name":"Card","balance":10}]}' > /dev/null
check "another user can't pay their debt from my account" \
  "$(j -H "$OTHER" -X POST "$B/api/sync/debt_payments" -d "{\"records\":[{\"external_id\":\"p\",\"debt_external_id\":\"their-card\",\"from_asset\":\"$CHK\",\"date\":\"2026-11-21\",\"amount\":1}]}" | field '["status"]')" "400"

check "sync requires auth" "$(j -X POST "$B/api/sync/transactions" -d '{"records":[]}' | field '["status"]')" "401"

# Paychecks: one-cent matching, copied paystubs, 401(k) loan lines
status_of() { j -H "$A" "$B/api/collections/transactions/records/$1" | field '["paystub_status"]'; }
balance_of() { j -H "$A" "$B/api/collections/debts/records/$1" | field '["balance"]'; }
EARNER=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Joey"}' | field '["id"]')
LOAN=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"401k loan","type":"401k_loan","balance":5000}' | field '["id"]')
D1=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$EARNER\",\"amount\":2580.10,\"date\":\"2026-11-07 12:00:00.000Z\"}" | field '["id"]')
check "first paycheck asks for a paystub" "$(status_of "$D1")" "needs_paystub"
STUB=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$EARNER\",\"pay_date\":\"2026-11-07 12:00:00.000Z\",\"gross\":3500,\"net\":2580.10,\"source\":\"upload\"}" | field '["id"]')
j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$STUB\",\"category\":\"401k_loan\",\"amount\":150,\"debt\":\"$LOAN\"}" > /dev/null
check "uploading the paystub matches the deposit" "$(status_of "$D1")" "matched"
check "loan line pays down the loan" "$(balance_of "$LOAN")" "4850"
D2=$(j -H "$A" -X POST "$B/api/sync/transactions" -d "{\"records\":[{\"external_id\":\"pay-2\",\"kind\":\"income\",\"earner\":\"$EARNER\",\"amount\":2580.11,\"date\":\"2026-11-21\"}]}" | field '["records"][0]["id"]')
check "a paycheck one cent off reuses the paystub" "$(status_of "$D2")" "matched"
check "exactly one copied paystub" "$(j -H "$A" "$B/api/collections/paystubs/records?filter=transaction='$D2'" | field '["totalItems"]')" "1"
check "the copy's loan line pays the loan too" "$(balance_of "$LOAN")" "4700"
D3=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$EARNER\",\"amount\":2580.13,\"date\":\"2026-12-05 12:00:00.000Z\"}" | field '["id"]')
check "two cents off the last paycheck asks for a paystub" "$(status_of "$D3")" "needs_paystub"
j -H "$A" -X DELETE "$B/api/collections/transactions/records/$D2" > /dev/null
check "deleting a deposit undoes its copied paystub's loan payment" "$(balance_of "$LOAN")" "4850"
check "another user can't add lines to my paystub" "$(j -H "$OTHER" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$STUB\",\"category\":\"medical\",\"amount\":1}" | field '["status"]')" "400"
check "another user can't file a paystub under my earner" "$(j -H "$OTHER" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$EARNER\",\"pay_date\":\"2026-11-07\"}" | field '["status"]')" "400"

# HSA / 401(k) contribution lines feed the linked asset
value_of() { j -H "$A" "$B/api/collections/assets/records/$1" | field '["value"]'; }
HSA=$(j -H "$A" -X POST "$B/api/collections/assets/records" -d '{"name":"HSA","type":"hsa","value":1000}' | field '["id"]')
E2=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Sam"}' | field '["id"]')
S2=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E2\",\"pay_date\":\"2026-11-07 12:00:00.000Z\",\"gross\":3000,\"net\":2000,\"source\":\"upload\"}" | field '["id"]')
L2=$(j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$S2\",\"category\":\"hsa\",\"amount\":100,\"asset\":\"$HSA\"}" | field '["id"]')
check "an HSA line raises the HSA" "$(value_of "$HSA")" "1100"
j -H "$A" -X PATCH "$B/api/collections/paystub_lines/records/$L2" -d '{"amount":125}' > /dev/null
check "editing the HSA line adjusts it" "$(value_of "$HSA")" "1125"
D4=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E2\",\"amount\":2000,\"date\":\"2026-11-21 12:00:00.000Z\"}" | field '["id"]')
check "a repeat paycheck feeds the HSA again" "$(value_of "$HSA")" "1250"
j -H "$A" -X DELETE "$B/api/collections/transactions/records/$D4" > /dev/null
check "deleting that deposit takes it back out" "$(value_of "$HSA")" "1125"
j -H "$A" -X DELETE "$B/api/collections/paystub_lines/records/$L2" > /dev/null
check "deleting the HSA line takes it back out" "$(value_of "$HSA")" "1000"
OE=$(j -H "$OTHER" -X POST "$B/api/collections/earners/records" -d '{"name":"B"}' | field '["id"]')
OS=$(j -H "$OTHER" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$OE\",\"pay_date\":\"2026-11-07\"}" | field '["id"]')
check "another user can't feed my HSA" "$(j -H "$OTHER" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$OS\",\"category\":\"hsa\",\"amount\":1,\"asset\":\"$HSA\"}" | field '["status"]')" "400"
check "my HSA is untouched" "$(value_of "$HSA")" "1000"

# Employer contributions: kept apart from deductions, can feed an asset, copied on repeat paychecks
K401=$(j -H "$A" -X POST "$B/api/collections/assets/records" -d '{"name":"401k","type":"401k","value":2000}' | field '["id"]')
E3=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Pat"}' | field '["id"]')
S3=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E3\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":4791.67,\"net\":2925.35,\"source\":\"upload\"}" | field '["id"]')
j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$S3\",\"category\":\"roth_401k\",\"amount\":239.58,\"asset\":\"$K401\"}" > /dev/null
check "an employer 401(k) line saves as employer-paid" "$(j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$S3\",\"category\":\"401k\",\"amount\":191.67,\"asset\":\"$K401\",\"employer_paid\":true}" | field '["employer_paid"]')" "True"
check "employee and employer contributions both raise the 401(k)" "$(value_of "$K401")" "2431.25"
D5=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E3\",\"amount\":2925.35,\"date\":\"2026-11-27 12:00:00.000Z\"}" | field '["id"]')
COPY=$(j -H "$A" "$B/api/collections/paystubs/records?filter=transaction='$D5'" | field '["items"][0]["id"]')
check "a repeat paycheck copies the employer line" "$(j -H "$A" "$B/api/collections/paystub_lines/records?filter=paystub='$COPY'%26%26employer_paid=true" | field '["totalItems"]')" "1"

# Reimbursements: the deposit is net pay plus reimbursements (the check amount)
E4=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Lee"}' | field '["id"]')
D6=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E4\",\"amount\":3188.52,\"date\":\"2026-11-13 12:00:00.000Z\"}" | field '["id"]')
check "a deposit with a reimbursement asks for a paystub" "$(status_of "$D6")" "needs_paystub"
S4=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E4\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":4791.67,\"net\":2925.35,\"deposit\":3188.52,\"source\":\"upload\"}" | field '["id"]')
j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$S4\",\"category\":\"reimbursement\",\"label\":\"Gusto Health Insurance Offset\",\"amount\":263.17}" > /dev/null
check "the paystub's check amount matches the deposit" "$(status_of "$D6")" "matched"
D7=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E4\",\"amount\":3188.53,\"date\":\"2026-11-27 12:00:00.000Z\"}" | field '["id"]')
check "a check one cent off reuses the paystub" "$(status_of "$D7")" "matched"
check "the copy keeps the take-home apart from the reimbursement" "$(j -H "$A" "$B/api/collections/paystubs/records?filter=transaction='$D7'" | field '["items"][0]["net"]')" "2925.36"

# Backfill: a saved paystub fills in earlier waiting deposits with the same check amount
E5=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Kim"}' | field '["id"]')
D8=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E5\",\"amount\":1500,\"date\":\"2026-10-16 12:00:00.000Z\"}" | field '["id"]')
D9=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E5\",\"amount\":1500.01,\"date\":\"2026-10-30 12:00:00.000Z\"}" | field '["id"]')
D10=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E5\",\"amount\":1400,\"date\":\"2026-10-02 12:00:00.000Z\"}" | field '["id"]')
D11=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E5\",\"amount\":1499.99,\"date\":\"2026-11-27 12:00:00.000Z\"}" | field '["id"]')
D12=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"income","payee":"Gusto","amount":1500.01,"date":"2026-09-30 12:00:00.000Z"}' | field '["id"]')
D13=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"payee\":\"Refund\",\"envelope\":\"$ENV\",\"amount\":1500,\"date\":\"2026-09-30 12:00:00.000Z\"}" | field '["id"]')
LOAN2=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"Kim 401k loan","type":"401k_loan","balance":3000}' | field '["id"]')
S5=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E5\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":2000,\"net\":1500,\"source\":\"upload\"}" | field '["id"]')
j -H "$A" -X POST "$B/api/collections/paystub_lines/records" -d "{\"paystub\":\"$S5\",\"category\":\"401k_loan\",\"amount\":100,\"debt\":\"$LOAN2\"}" > /dev/null
check "another household can't backfill my paystub" "$(j -H "$OTHER" -X POST "$B/api/paystubs/$S5/backfill" | field '["status"]')" "404"
check "backfill fills in the matching deposits before and after, a cent either way" "$(j -H "$A" -X POST "$B/api/paystubs/$S5/backfill" | field '["filled"]')" "4"
check "the earlier deposit is matched" "$(status_of "$D8")" "matched"
check "the one a cent off is matched too" "$(status_of "$D9")" "matched"
check "a later deposit a cent under is matched too" "$(status_of "$D11")" "matched"
check "an imported paycheck with no earner is matched" "$(status_of "$D12")" "matched"
check "and gets the earner" "$(j -H "$A" "$B/api/collections/transactions/records/$D12" | field '["earner"]')" "$E5"
check "money back into an envelope is left alone" "$(j -H "$A" "$B/api/collections/transactions/records/$D13" | field '["earner"]')" ""
check "a different amount still asks for a paystub" "$(status_of "$D10")" "needs_paystub"
check "only the later paycheck pays the loan added after the earlier ones" "$(balance_of "$LOAN2")" "2800"
check "backfilling again finds nothing new" "$(j -H "$A" -X POST "$B/api/paystubs/$S5/backfill" | field '["filled"]')" "0"
D14=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"income","payee":"Gusto","amount":1500,"date":"2026-09-16 12:00:00.000Z"}' | field '["id"]')
j -H "$A" -X PATCH "$B/api/collections/transactions/records/$D14" -d "{\"earner\":\"$E5\"}" > /dev/null
check "marking an old deposit as a paycheck matches the next paystub" "$(status_of "$D14")" "matched"

# A paystub saved without its deposit gets linked to it (even an imported one), not copied onto it
E6=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Ash"}' | field '["id"]')
D15=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"income","payee":"Gusto","amount":3188.52,"date":"2026-11-13 12:00:00.000Z"}' | field '["id"]')
D16=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"income","payee":"Gusto","amount":3188.53,"date":"2026-10-30 12:00:00.000Z"}' | field '["id"]')
S6=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E6\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":4791.67,\"net\":2925.35,\"deposit\":3188.52,\"source\":\"upload\"}" | field '["id"]')
check "the paystub is linked to its own imported deposit" "$(j -H "$A" "$B/api/collections/paystubs/records/$S6" | field '["transaction"]')" "$D15"
check "backfill only fills the earlier one" "$(j -H "$A" -X POST "$B/api/paystubs/$S6/backfill" | field '["filled"]')" "1"
check "one paystub per deposit" "$(j -H "$A" "$B/api/collections/paystubs/records?filter=earner='$E6'" | field '["totalItems"]')" "2"
D18=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"income","payee":"Joey paycheck","amount":3188.52,"date":"2026-11-14 12:00:00.000Z"}' | field '["id"]')
check "the same paycheck recorded twice isn't filled again" "$(j -H "$A" -X POST "$B/api/paystubs/$S6/backfill" | field '["filled"]')" "0"
# Cleaning up a copy that was put on the paystub's own deposit: saving the paystub replaces it.
E7=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Bo"}' | field '["id"]')
D17=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E7\",\"amount\":900,\"date\":\"2026-11-13 12:00:00.000Z\"}" | field '["id"]')
j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E7\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":1000,\"net\":900,\"source\":\"repeat\",\"transaction\":\"$D17\"}" > /dev/null
S7=$(j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E7\",\"pay_date\":\"2026-11-13 12:00:00.000Z\",\"gross\":1000,\"net\":900,\"source\":\"upload\"}" | field '["id"]')
check "saving the real paystub takes over its deposit" "$(j -H "$A" "$B/api/collections/paystubs/records/$S7" | field '["transaction"]')" "$D17"
check "and removes the copy that was on it" "$(j -H "$A" "$B/api/collections/paystubs/records?filter=earner='$E7'" | field '["totalItems"]')" "1"

# Bulk paystub upload: a zip's PDFs are read in the app and sent together, all or nothing
mkpdf() { printf '%%PDF-1.4\n%% %s\n%%%%EOF\n' "$1" > "/tmp/smoke-$1.pdf"; }
for n in s1 s2 s3 s4 s5; do mkpdf "$n"; done
bulk() { curl -s -H "$A" -X POST "$B/api/paystubs/bulk" --form-string "earner=$1" --form-string "stubs=$2" "${@:3}"; }
stub_json() { echo "{\"name\":\"$1\",\"file\":$2,\"pay_date\":\"$3\",\"gross\":$4,\"net\":$5,\"ytd_gross\":$6,\"ytd_net\":$7${8:+,$8}}"; }
E8=$(j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"Rae","pay_frequency":"biweekly"}' | field '["id"]')
j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E8\",\"amount\":2000,\"date\":\"2027-01-08 12:00:00.000Z\"}" > /dev/null
j -H "$A" -X POST "$B/api/collections/paystubs/records" -d "{\"earner\":\"$E8\",\"pay_date\":\"2027-01-08 12:00:00.000Z\",\"gross\":3000,\"net\":2000,\"source\":\"upload\"}" > /dev/null
B2=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E8\",\"amount\":2000,\"date\":\"2027-01-22 12:00:00.000Z\"}" | field '["id"]')
B3=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E8\",\"amount\":2000.01,\"date\":\"2027-02-05 12:00:00.000Z\"}" | field '["id"]')
B4=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E8\",\"amount\":2050,\"date\":\"2027-02-19 12:00:00.000Z\"}" | field '["id"]')
B5=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"income\",\"earner\":\"$E8\",\"amount\":2050,\"date\":\"2027-03-19 12:00:00.000Z\"}" | field '["id"]')
LOAN3=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"Rae 401k loan","type":"401k_loan","balance":1000}' | field '["id"]')
copy_of() { j -H "$A" "$B/api/collections/paystubs/records?filter=transaction='$1'" | field '["items"][0]'"$2"; }
check "the deposits a cent apart got copied paystubs" "$(copy_of "$B3" '["source"]')" "repeat"
check "the different one waits for a paystub" "$(status_of "$B4")" "needs_paystub"

# Drift: the last stub's year-to-date gross doesn't add up, so nothing is kept.
DRIFT="[$(stub_json feb05.pdf 0 2027-02-05 3000 2000.01 9000 6000.01),$(stub_json feb19.pdf 1 2027-02-19 3100 2050 12100 8050.01 "\"lines\":[{\"category\":\"401k_loan\",\"amount\":100,\"debt\":\"$LOAN3\"}]"),$(stub_json mar05.pdf 2 2027-03-05 3000 2000 15500 10050.01)]"
OUT=$(bulk "$E8" "$DRIFT" -F "files=@/tmp/smoke-s1.pdf;type=application/pdf" -F "files=@/tmp/smoke-s2.pdf;type=application/pdf" -F "files=@/tmp/smoke-s3.pdf;type=application/pdf")
check "a stub whose year-to-date pay drifted fails the upload" "$(echo "$OUT" | field '["status"]')" "400"
check "and says which one and by how much" "$(echo "$OUT" | python3 -c 'import sys,json; m=json.load(sys.stdin)["message"]; print("mar05.pdf" in m and "$15,500.00" in m and "$15,100.00" in m)')" "True"
check "the PDF it attached to a copied paystub is rolled back" "$(copy_of "$B3" '["file"]')" ""
check "the paystub it added is rolled back" "$(j -H "$A" "$B/api/collections/paystubs/records?filter=earner='$E8'" | field '["totalItems"]')" "3"
check "its deposit waits for a paystub again" "$(status_of "$B4")" "needs_paystub"
check "the later deposit it backfilled is rolled back" "$(status_of "$B5")" "needs_paystub"
check "its loan payment is rolled back" "$(balance_of "$LOAN3")" "1000"

# The same upload with the right figures goes through.
GOOD="[$(stub_json jan22.pdf 0 2027-01-22 3000 2000 6000 4000),$(stub_json feb05.pdf 1 2027-02-05 3000 2000.01 9000 6000.01),$(stub_json feb19.pdf 2 2027-02-19 3100 2050 12100 8050.01 "\"lines\":[{\"category\":\"401k_loan\",\"amount\":100,\"debt\":\"$LOAN3\"}]"),$(stub_json mar19.pdf 3 2027-03-19 3100 2050 15200 10100.01)]"
OUT=$(bulk "$E8" "$GOOD" -F "files=@/tmp/smoke-s1.pdf;type=application/pdf" -F "files=@/tmp/smoke-s2.pdf;type=application/pdf" -F "files=@/tmp/smoke-s3.pdf;type=application/pdf" -F "files=@/tmp/smoke-s4.pdf;type=application/pdf")
check "a stub for a copied paystub only saves its PDF" "$(echo "$OUT" | python3 -c 'import sys,json; print([r["action"] for r in json.load(sys.stdin)["results"]])')" "['attached', 'attached', 'added', 'attached']"
check "the copy keeps its amounts and gets the PDF" "$(copy_of "$B3" '["source"]') $(copy_of "$B3" '["net"]') $(copy_of "$B3" '["file"]' | grep -c pdf)" "repeat 2000.01 1"
check "a new stub is linked to its deposit" "$(status_of "$B4")" "matched"
check "and backfills the later deposit before its own stub is attached" "$(copy_of "$B5" '["source"]')" "repeat"
check "the year-to-date figures were checked" "$(echo "$OUT" | python3 -c 'import sys,json; print([(r["ytd"]["gross"]["checked"], r["ytd"]["gross"]["ok"]) for r in json.load(sys.stdin)["results"]])')" "[(True, True), (True, True), (True, True), (True, True)]"
check "the new stub's loan line and its copy pay the loan" "$(balance_of "$LOAN3")" "800"
check "uploading the same zip again changes nothing" "$(bulk "$E8" "$GOOD" -F "files=@/tmp/smoke-s1.pdf;type=application/pdf" -F "files=@/tmp/smoke-s2.pdf;type=application/pdf" -F "files=@/tmp/smoke-s3.pdf;type=application/pdf" -F "files=@/tmp/smoke-s4.pdf;type=application/pdf" | python3 -c 'import sys,json; print({r["action"] for r in json.load(sys.stdin)["results"]})')" "{'already'}"
check "a stub that doesn't match its copied paystub fails the upload" "$(bulk "$E8" "[$(stub_json odd.pdf 0 2027-01-22 3000 1990 6000 3990)]" -F "files=@/tmp/smoke-s5.pdf;type=application/pdf" | field '["status"]')" "400"
KIM_STUB=$(bulk "$E8" "[$(stub_json kim.pdf 0 2027-05-07 2000 1500 0 0 "\"earner\":\"$E5\"")]" -F "files=@/tmp/smoke-s5.pdf;type=application/pdf" | field '["results"][0]["paystub"]')
check "a stub can name its own earner" "$(j -H "$A" "$B/api/collections/paystubs/records/$KIM_STUB" | field '["earner"]')" "$E5"
OE8=$(j -H "$OTHER" -X POST "$B/api/collections/earners/records" -d '{"name":"Not mine"}' | field '["id"]')
check "a stub can't name another household's earner" "$(bulk "$E8" "[$(stub_json x.pdf 0 2027-05-21 1 1 0 0 "\"earner\":\"$OE8\"")]" -F "files=@/tmp/smoke-s5.pdf;type=application/pdf" | field '["status"]')" "400"
printf '<html><script>alert(1)</script></html>' > /tmp/smoke-fake.pdf
check "a file that isn't really a PDF is refused" "$(bulk "$E8" "[$(stub_json fake.pdf 0 2027-06-04 1 1 0 0)]" -F "files=@/tmp/smoke-fake.pdf;type=application/pdf" | field '["status"]')" "400"
check "another household can't bulk upload for my earner" "$(curl -s -H "$OTHER" -X POST "$B/api/paystubs/bulk" --form-string "earner=$E8" --form-string "stubs=[$(stub_json x.pdf 0 2027-04-02 1 1 0 0)]" -F "files=@/tmp/smoke-s5.pdf;type=application/pdf" | field '["status"]')" "400"

# Annual envelopes, imported months and opening balances
carried_of() { j -H "$A" "$B/api/finance/balances?month=$1" | field "[\"carried\"][\"$2\"]"; }
XMAS=$(j -H "$A" -X POST "$B/api/sync/envelopes" -d '{"records":[{"external_id":"imp-xmas","name":"Christmas","period":"annual","goal":3600,"rollover":true,"opening_balance":500,"opening_date":"2026-11-10 23:59:59.999Z"}]}' | field '["records"][0]["id"]')
check "import creates months" "$(j -H "$A" -X POST "$B/api/import/budgets" -d '{"months":[{"month":"2031-11","planned_income":100,"allocations":[{"envelope_external_id":"imp-xmas","amount":-50}]},{"month":"2031-12","allocations":[{"envelope_external_id":"imp-xmas","amount":300}]}]}' | field '["budgets_created"]')" "2"
j -H "$A" -X PATCH "$B/api/collections/envelopes/records/$XMAS" -d '{"opening_date":"2031-11-10 23:59:59.999Z"}' > /dev/null
j -H "$A" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"imp-1","kind":"expense","envelope_external_id":"imp-xmas","amount":20.5,"date":"2031-11-05 12:00:00.000Z","account":"Visa"},{"external_id":"imp-2","kind":"expense","envelope_external_id":"imp-xmas","amount":30,"date":"2031-11-15 12:00:00.000Z"},{"external_id":"imp-3","kind":"income","envelope_external_id":"imp-xmas","amount":10.25,"date":"2031-11-16 12:00:00.000Z"}]}' > /dev/null
check "opening month backs out what came before it" "$(carried_of 2031-11 "$XMAS")" "570.5"
check "next month starts from the opening balance" "$(carried_of 2031-12 "$XMAS")" "480.25"
check "and carries the month's allocation on" "$(carried_of 2032-01 "$XMAS")" "780.25"
check "spent this year counts spending only" "$(j -H "$A" "$B/api/finance/balances?month=2031-12" | field "[\"year_spent\"][\"$XMAS\"]")" "50.5"
check "importing the same month again doesn't duplicate it" "$(j -H "$A" -X POST "$B/api/import/budgets" -d '{"months":[{"month":"2031-12","allocations":[{"envelope_external_id":"imp-xmas","amount":300}]}]}' | field '["budgets_created"]')" "0"
check "an imported month is marked imported" "$(j -H "$A" "$B/api/collections/budgets/records?filter=month='2031-11'" | field '["items"][0]["imported"]')" "True"
check "another user can't import into my envelopes" "$(j -H "$OTHER" -X POST "$B/api/import/budgets" -d '{"months":[{"month":"2031-11","allocations":[{"envelope_external_id":"imp-xmas","amount":1}]}]}' | field '["status"]')" "400"
check "another user doesn't see my balances" "$(j -H "$OTHER" "$B/api/finance/balances?month=2031-12" | field '["carried"]')" "{}"
check "balances need a sign-in" "$(j "$B/api/finance/balances?month=2031-12" | field '["status"]')" "401"

# Filling envelopes (Goodbudget style): fills change allocations and Available
F="Authorization: $(token_for fill)"
FGRO=$(j -H "$F" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Groceries","default_amount":800}' | field '["id"]')
FGAS=$(j -H "$F" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Gas","rollover":true}' | field '["id"]')
avail_row() { j -H "$F" "$B/api/finance/available" | python3 -c "import sys,json; r=[m for m in json.load(sys.stdin)['months'] if m['month']=='$1']; print(r[0]['$2'] if r else '')"; }
FILL=$(j -H "$F" -X POST "$B/api/fills" -d "{\"month\":\"2032-03\",\"name\":\"March fill\",\"date\":\"2032-03-01\",\"source\":\"available\",\"adjust\":5000,\"lines\":[{\"envelope\":\"$FGRO\",\"mode\":\"add\",\"amount\":800,\"added\":800},{\"envelope\":\"$FGAS\",\"mode\":\"set\",\"amount\":200,\"added\":150}]}" | field '["id"]')
check "a fill makes the month's budget" "$(j -H "$F" "$B/api/collections/budgets/records?filter=month='2032-03'" | field '["items"][0]["available_adjust"]')" "5000"
check "Available isn't marked as counted from the bank without start" "$(avail_row 2032-03 start)" "False"
check "a fill can give just the bank figure" "$(j -H "$F" -X POST "$B/api/fills" -d '{"month":"2032-04","date":"2032-04-01","source":"available","start":true,"lines":[]}' | field '["total"]')" "0"
check "which marks where Available is counted from" "$(avail_row 2032-04 start)" "True"
check "and puts the money in" "$(avail_row 2032-03 assigned)" "950"
check "a second fill adds to the envelope" "$(j -H "$F" -X POST "$B/api/fills" -d "{\"month\":\"2032-03\",\"date\":\"2032-03-15\",\"source\":\"income\",\"income\":{\"amount\":1000,\"payee\":\"Bonus\"},\"lines\":[{\"envelope\":\"$FGRO\",\"mode\":\"add\",\"amount\":100,\"added\":100}]}" | field '["total"]')" "100"
check "new income is saved with it" "$(avail_row 2032-03 income)" "1000"
check "allocations add up" "$(j -H "$F" "$B/api/collections/allocations/records?filter=envelope='$FGRO'" | field '["items"][0]["amount"]')" "900"
check "undo takes a fill back out" "$(j -H "$F" -X POST "$B/api/fills/$FILL/undo" | field '["ok"]')" "True"
check "leaving the other fill" "$(avail_row 2032-03 assigned)" "100"
check "fills can't be written directly" "$(j -H "$F" -X POST "$B/api/collections/fills/records" -d '{"name":"x"}' | field '["status"]')" "403"
check "another user can't fill my envelopes" "$(j -H "$OTHER" -X POST "$B/api/fills" -d "{\"month\":\"2032-03\",\"date\":\"2032-03-01\",\"lines\":[{\"envelope\":\"$FGRO\",\"mode\":\"add\",\"amount\":1,\"added\":1}]}" | field '["status"]')" "400"
FILL2=$(j -H "$F" "$B/api/collections/fills/records" | field '["items"][0]["id"]')
check "or see my fills" "$(j -H "$OTHER" "$B/api/collections/fills/records" | field '["totalItems"]')" "0"
check "or undo them" "$(j -H "$OTHER" -X POST "$B/api/fills/$FILL2/undo" | field '["status"]')" "404"

# Households: the head adds members, and everyone in the household shares the data
ADDED=$(j -H "$A" -X POST "$B/api/household/members" -d "{\"email\":\"m-$RUN@smoke.test\",\"name\":\"Brie\",\"password\":\"password123\"}")
check "the head adds a household member" "$(echo "$ADDED" | field '["name"]')" "Brie"
MEMBER_ID=$(echo "$ADDED" | field '["id"]')
M="Authorization: $(j -X POST "$B/api/collections/users/auth-with-password" -d "{\"identity\":\"m-$RUN@smoke.test\",\"password\":\"password123\"}" | field '["token"]')"
check "a member sees the household's envelopes" "$(j -H "$M" "$B/api/collections/envelopes/records/$ENV" | field '["name"]')" "Groceries"
MENV=$(j -H "$M" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Date night"}' | field '["id"]')
check "a member's new envelope belongs to the household" "$(j -H "$A" "$B/api/collections/envelopes/records/$MENV" | field '["name"]')" "Date night"
check "a member can spend from a shared envelope" "$(j -H "$M" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"envelope\":\"$ENV\",\"date\":\"2026-11-21\",\"amount\":5}" | field '["kind"]')" "expense"
check "a member's sync writes to the household" "$(j -H "$M" -X POST "$B/api/sync/envelopes" -d '{"records":[{"external_id":"env-gas","name":"Gas"}]}' | field '["updated"]')" "1"
check "a member sees the head in the household list" "$(j -H "$M" "$B/api/collections/users/records" | field '["totalItems"]')" "2"
check "another household still sees nothing" "$(j -H "$OTHER" "$B/api/collections/envelopes/records/$MENV" | field '["status"]')" "404"
check "another household can't see our members" "$(j -H "$OTHER" "$B/api/collections/users/records" | field '["totalItems"]')" "1"
check "a member can't add people" "$(j -H "$M" -X POST "$B/api/household/members" -d '{"email":"x@smoke.test","password":"password123"}' | field '["status"]')" "403"
check "a member can't move themself to another household" "$(j -H "$M" -X PATCH "$B/api/collections/users/records/$MEMBER_ID" -d "{\"household\":\"$MEMBER_ID\"}" | field '["status"]')" "404"
check "another head can't remove our member" "$(j -H "$OTHER" -X DELETE "$B/api/household/members/$MEMBER_ID" | field '["status"]')" "404"
MKEY=$(j -H "$M" -X POST "$B/api/tokens" -d '{"name":"member script"}' | field '["token"]')
check "the head resets a member's password" "$(j -H "$A" -X POST "$B/api/household/members/$MEMBER_ID/password" -d '{"password":"newpassword456"}' | field '["ok"]')" "True"
check "a token outlives a password change" "$(j -H "Authorization: $MKEY" "$B/api/collections/envelopes/records/$MENV" | field '["name"]')" "Date night"
check "a member's token works" "$(j -H "Authorization: $MKEY" "$B/api/collections/envelopes/records/$MENV" | field '["name"]')" "Date night"
check "the head removes a member" "$(j -H "$A" -X DELETE "$B/api/household/members/$MEMBER_ID" | field '["ok"]')" "True"
check "a removed member's token stops working" "$(j -H "Authorization: $MKEY" "$B/api/collections/envelopes/records" | field '["status"]')" "401"
check "a removed member can't sign in" "$(j -X POST "$B/api/collections/users/auth-with-password" -d "{\"identity\":\"m-$RUN@smoke.test\",\"password\":\"newpassword456\"}" | field '["status"]')" "400"
check "their envelope stays with the household" "$(j -H "$A" "$B/api/collections/envelopes/records/$MENV" | field '["name"]')" "Date night"

# Vendors: matched from the statement text, back-filled, merged; tax fields and documents stay in the household
vendor_of() { j -H "$A" "$B/api/collections/transactions/records/$1" | field '["vendor"]'; }
envelope_of() { j -H "$A" "$B/api/collections/transactions/records/$1" | field '["envelope"]'; }
BILLS=$(j -H "$A" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Bills"}' | field '["id"]')
OLD=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"expense","amount":200,"date":"2026-12-01","payee":"PAYPAL *STMARYSCHURCH 402-555-0100"}' | field '["id"]')
CHURCH=$(j -H "$A" -X POST "$B/api/collections/vendors/records" -d "{\"name\":\"St Marys\",\"matches\":[\"PAYPAL *STMARYSCHURCH\"],\"default_envelope\":\"$BILLS\",\"tax_category\":\"charity\",\"external_id\":\"church\"}" | field '["id"]')
check "an earlier payment isn't matched until back-filled" "$(vendor_of "$OLD")" ""
check "back-fill links earlier payments" "$(j -H "$A" -X POST "$B/api/vendors/$CHURCH/backfill" | field '["matched"]')" "1"
check "back-filled payment has the vendor" "$(vendor_of "$OLD")" "$CHURCH"
check "and goes into the vendor's usual envelope" "$(envelope_of "$OLD")" "$BILLS"
check "back-filling again links and fills nothing" "$(j -H "$A" -X POST "$B/api/vendors/$CHURCH/backfill" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["matched"], d["filled"])')" "0 0"
NEW=$(j -H "$A" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"bank-77","kind":"expense","amount":200,"date":"2027-01-01","payee":"PayPal *StMarysChurch 402-555-0177"}]}' | field '["records"][0]["id"]')
check "a synced payment is matched on its statement text" "$(vendor_of "$NEW")" "$CHURCH"
check "and lands in the vendor's usual envelope" "$(j -H "$A" "$B/api/collections/transactions/records/$NEW" | field '["envelope"]')" "$BILLS"
j -H "$A" -X PATCH "$B/api/collections/transactions/records/$NEW" -d '{"payee":"Shell Oil 1234"}' > /dev/null
check "changing the statement text matches again" "$(vendor_of "$NEW")" ""
PICKED=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"amount\":5,\"date\":\"2027-01-02\",\"payee\":\"Cash at church\",\"vendor\":\"$CHURCH\",\"vendor_locked\":true}" | field '["id"]')
check "a vendor picked by hand stays" "$(vendor_of "$PICKED")" "$CHURCH"
check "a vendor picked by hand still fills in its usual envelope" "$(envelope_of "$PICKED")" "$BILLS"
CHOSEN=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"amount\":6,\"date\":\"2027-01-02\",\"payee\":\"PAYPAL *STMARYSCHURCH 9\",\"envelope\":\"$ENV\"}" | field '["id"]')
check "an envelope chosen for the payment wins over the vendor's" "$(envelope_of "$CHOSEN")" "$ENV"
LATER=$(j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"expense","amount":7,"date":"2027-01-02","payee":"Cash donation"}' | field '["id"]')
j -H "$A" -X PATCH "$B/api/collections/transactions/records/$LATER" -d "{\"vendor\":\"$CHURCH\",\"vendor_locked\":true}" > /dev/null
check "giving a payment a vendor later fills in its usual envelope" "$(envelope_of "$LATER")" "$BILLS"
j -H "$A" -X PATCH "$B/api/collections/transactions/records/$LATER" -d '{"envelope":""}' > /dev/null
check "clearing the envelope afterwards sticks" "$(envelope_of "$LATER")" ""
check "a sync can name the vendor" "$(j -H "$A" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"bank-78","kind":"expense","amount":9,"date":"2027-01-03","payee":"Cash","vendor_external_id":"church"}]}' | field '["records"][0]["vendor_locked"]')" "True"
check "and the vendor it names fills in its usual envelope" "$(j -H "$A" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"bank-79","kind":"expense","amount":9,"date":"2027-01-03","payee":"Cash","vendor_external_id":"church"}]}' | field '["records"][0]["envelope"]')" "$BILLS"
j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"expense","amount":20,"date":"2027-01-02","payee":"PUBLIX #1234"}' > /dev/null
j -H "$A" -X POST "$B/api/collections/transactions/records" -d '{"kind":"expense","amount":25,"date":"2027-01-09","payee":"Publix #999"}' > /dev/null
check "unmatched statement text is grouped by its stable start" "$(j -H "$A" "$B/api/vendors/unmatched" | python3 -c 'import sys,json; print([(i["pattern"],i["count"]) for i in json.load(sys.stdin)["items"] if i["pattern"]=="PUBLIX"])')" "[('PUBLIX', 2)]"
j -H "$A" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"amount\":3,\"date\":\"2027-01-10\",\"payee\":\"Publix #77\",\"envelope\":\"$BILLS\"}" > /dev/null
check "unmatched statement text counts its payments in each envelope" "$(j -H "$A" "$B/api/vendors/unmatched" | python3 -c 'import sys,json; print([i["envelopes"] for i in json.load(sys.stdin)["items"] if i["pattern"]=="PUBLIX"][0] == {sys.argv[1]: 1})' "$BILLS")" "True"
PUB=$(j -H "$A" -X POST "$B/api/collections/vendors/records" -d '{"name":"Publix","matches":["PUBLIX"]}' | field '["id"]')
j -H "$A" -X POST "$B/api/vendors/$PUB/backfill" > /dev/null
check "merging moves the payments" "$(j -H "$A" -X POST "$B/api/vendors/$PUB/merge" -d "{\"into\":\"$CHURCH\"}" | field '["moved"]')" "3"
check "and the statement text" "$(j -H "$A" "$B/api/collections/vendors/records/$CHURCH" | field '["matches"]')" "['PAYPAL *STMARYSCHURCH', 'PUBLIX']"
check "another household can't see my vendors" "$(j -H "$OTHER" "$B/api/collections/vendors/records/$CHURCH" | field '["status"]')" "404"
check "another household can't tag a payment with my vendor" "$(j -H "$OTHER" -X POST "$B/api/collections/transactions/records" -d "{\"kind\":\"expense\",\"amount\":1,\"date\":\"2027-01-01\",\"vendor\":\"$CHURCH\"}" | field '["status"]')" "400"
check "another household can't back-fill my vendor" "$(j -H "$OTHER" -X POST "$B/api/vendors/$CHURCH/backfill" | field '["status"]')" "404"
check "another household's sync doesn't match my vendors" "$(j -H "$OTHER" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"x-1","kind":"expense","amount":1,"date":"2027-01-01","payee":"PAYPAL *STMARYSCHURCH 1"}]}' | field '["records"][0]["vendor"]')" ""
check "another household can't point a vendor at my envelope" "$(j -H "$OTHER" -X POST "$B/api/collections/vendors/records" -d "{\"name\":\"x\",\"default_envelope\":\"$BILLS\"}" | field '["status"]')" "400"
printf '%%PDF-1.4\n%%%%EOF\n' > /tmp/smoke-receipt.pdf
DOC=$(curl -s -H "$A" -X POST "$B/api/collections/tax_documents/records" -F "file=@/tmp/smoke-receipt.pdf;type=application/pdf" -F "tax_year=2027" -F "kind=year_end_statement" -F "vendor=$CHURCH" | field '["id"]')
check "a year-end statement is stored for the household" "$(j -H "$A" "$B/api/collections/tax_documents/records/$DOC" | field '["kind"]')" "year_end_statement"
check "another household can't attach to my vendor" "$(curl -s -H "$OTHER" -X POST "$B/api/collections/tax_documents/records" -F "file=@/tmp/smoke-receipt.pdf;type=application/pdf" -F "tax_year=2027" -F "vendor=$CHURCH" | field '["status"]')" "400"
check "tax years are one per household per year" "$(j -H "$A" -X POST "$B/api/collections/tax_years/records" -d '{"year":2027,"agi":1}' > /dev/null; j -H "$A" -X POST "$B/api/collections/tax_years/records" -d '{"year":2027,"agi":2}' | field '["status"]')" "400"

# API tokens: never expire, act as the member who made them, revoked one at a time
check "a token needs a name" "$(j -H "$A" -X POST "$B/api/tokens" -d '{"name":" "}' | field '["status"]')" "400"
MADE=$(j -H "$A" -X POST "$B/api/tokens" -d '{"name":"n8n"}')
KEY=$(echo "$MADE" | field '["token"]')
KEY_ID=$(echo "$MADE" | field '["id"]')
K="Authorization: $KEY"
check "a token starts with ft_" "${KEY:0:3}" "ft_"
check "the token is listed, without its secret" "$(j -H "$A" "$B/api/tokens" | python3 -c 'import sys,json; print([(t["name"], "token" in t, "token_hash" in t) for t in json.load(sys.stdin)["items"]])')" "[('n8n', False, False)]"
check "a token reads the household's records" "$(j -H "$K" "$B/api/collections/envelopes/records/$ENV" | field '["name"]')" "Groceries"
check "a token works as a Bearer header too" "$(j -H "Authorization: Bearer $KEY" "$B/api/collections/envelopes/records/$ENV" | field '["name"]')" "Groceries"
TENV=$(j -H "$K" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Made by n8n"}' | field '["id"]')
check "a token creates records for the household" "$(j -H "$A" "$B/api/collections/envelopes/records/$TENV" | field '["name"]')" "Made by n8n"
check "a token syncs" "$(j -H "$K" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"tok-1","kind":"expense","date":"2026-11-21","amount":1}]}' | field '["created"]')" "1"
check "a token notes when it was used" "$(j -H "$A" "$B/api/tokens" | python3 -c 'import sys,json; print(bool(json.load(sys.stdin)["items"][0]["last_used"]))')" "True"
check "a token can't list tokens" "$(j -H "$K" "$B/api/tokens" | field '["status"]')" "403"
check "a token can't make tokens" "$(j -H "$K" -X POST "$B/api/tokens" -d '{"name":"x"}' | field '["status"]')" "403"
check "a token can't be swapped for a sign-in" "$(j -H "$K" -X POST "$B/api/collections/users/auth-refresh" | field '["status"]')" "403"
check "tokens aren't readable through the collection API" "$(j -H "$A" "$B/api/collections/api_tokens/records" | field '["status"]')" "403"
check "another household doesn't see my tokens" "$(j -H "$OTHER" "$B/api/tokens" | field '["items"]')" "[]"
check "another household can't revoke my token" "$(j -H "$OTHER" -X DELETE "$B/api/tokens/$KEY_ID" | field '["status"]')" "404"
check "another household's records stay hidden from my token" "$(j -H "$K" "$B/api/collections/envelopes/records" | python3 -c 'import sys,json; print(all(r["owner"] == sys.argv[1] for r in json.load(sys.stdin)["items"]))' "$(j -H "$A" "$B/api/collections/envelopes/records/$ENV" | field '["owner"]')")" "True"
check "a token can't add household members" "$(j -H "$K" -X POST "$B/api/household/members" -d "{\"email\":\"tok-$RUN@smoke.test\",\"password\":\"password123\"}" | field '["status"]')" "403"
check "a token can't set a member's password" "$(j -H "$K" -X POST "$B/api/household/members/anyone/password" -d '{"password":"password123"}' | field '["status"]')" "403"
check "a token can't remove household members" "$(j -H "$K" -X DELETE "$B/api/household/members/anyone" | field '["status"]')" "403"
check "a token can't change the account's email" "$(j -H "$K" -X POST "$B/api/collections/users/request-email-change" -d "{\"newEmail\":\"tok-$RUN@smoke.test\"}" | field '["status"]')" "403"
# A realtime connection a token subscribed is closed when the token is revoked.
TOK_RT=$(mktemp)
curl -s -N --max-time 6 "$B/api/realtime" > "$TOK_RT" &
TOK_RT_PID=$!
for i in $(seq 1 20); do grep -q clientId "$TOK_RT" && break; sleep 0.1; done
TOK_RT_CLIENT=$(grep -o '"clientId":"[^"]*"' "$TOK_RT" | cut -d'"' -f4)
j -H "$K" -X POST "$B/api/realtime" -d "{\"clientId\":\"$TOK_RT_CLIENT\",\"subscriptions\":[\"envelopes\"]}" > /dev/null
j -H "$A" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Seen before revoking"}' > /dev/null
sleep 0.3
check "revoking a token" "$(j -H "$A" -X DELETE "$B/api/tokens/$KEY_ID" | field '["ok"]')" "True"
j -H "$A" -X POST "$B/api/collections/envelopes/records" -d '{"name":"Made after revoking"}' > /dev/null
wait $TOK_RT_PID || true
check "a token's realtime gets changes until it's revoked" "$(grep -c 'Seen before revoking' "$TOK_RT")" "1"
check "and nothing after" "$(grep -c 'Made after revoking' "$TOK_RT" || true)" "0"
rm -f "$TOK_RT"
check "a revoked token gets 401" "$(j -H "$K" "$B/api/collections/envelopes/records" | field '["status"]')" "401"
check "a made-up token gets 401" "$(j -H "Authorization: ft_nope" "$B/api/sync/transactions" -X POST -d '{"records":[]}' | field '["status"]')" "401"

# SimpleFIN: a stand-in Bridge on :8091 (started here if it isn't running)
SF="http://localhost:8091"
if ! curl -sf "$SF/token" > /dev/null 2>&1; then
  node "$(dirname "$0")/fixtures/simplefin-mock.cjs" > /tmp/simplefin-mock.log 2>&1 &
  MOCK_PID=$!
  trap 'kill $MOCK_PID 2>/dev/null || true' EXIT
  for i in $(seq 1 20); do curl -sf "$SF/token" > /dev/null 2>&1 && break; sleep 0.2; done
fi
SFTOKEN=$(curl -s "$SF/token")
check "a new household hasn't connected or skipped SimpleFIN" "$(j -H "$OTHER" "$B/api/simplefin" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["connected"], d["skipped"] == "")')" "False True"
check "a member can't mark SimpleFIN skipped by hand" "$(j -H "$OTHER" -X PATCH "$B/api/collections/users/records/$(j -H "$OTHER" "$B/api/collections/users/records" | field '["items"][0]["id"]')" -d '{"simplefin_skipped":"2026-01-01 00:00:00.000Z"}' | field '["status"]')" "404"
check "skipping SimpleFIN is remembered for the household" "$(j -H "$OTHER" -X POST "$B/api/simplefin/skip" > /dev/null; j -H "$OTHER" "$B/api/simplefin" | python3 -c 'import sys,json; print(json.load(sys.stdin)["skipped"] != "")')" "True"
check "a setup token that isn't one is refused" "$(j -H "$A" -X POST "$B/api/simplefin/connect" -d '{"setup_token":"hello"}' | field '["status"]')" "400"
CONN=$(j -H "$A" -X POST "$B/api/simplefin/connect" -d "{\"setup_token\":\"$SFTOKEN\",\"sync_hour_utc\":11}" | field '["id"]')
check "a used setup token is refused" "$(j -H "$A" -X POST "$B/api/simplefin/connect" -d "{\"setup_token\":\"$SFTOKEN\"}" | field '["status"]')" "400"
check "connecting lists the bank's accounts" "$(j -H "$A" "$B/api/collections/simplefin_accounts/records?sort=name" | python3 -c 'import sys,json; print([a["name"] for a in json.load(sys.stdin)["items"]])')" "['Everyday Checking', 'High Yield Savings', 'Home Mortgage', 'Sunshine Visa']"
check "connecting counts as done with the SimpleFIN step" "$(j -H "$A" "$B/api/simplefin" | field '["connected"]')" "True"
check "the connection is named for its bank" "$(j -H "$A" "$B/api/collections/simplefin_connections/records/$CONN" | field '["label"]')" "Sunshine Bank"
check "the access URL never leaves the server" "$(j -H "$A" "$B/api/collections/simplefin_connections/records/$CONN" | python3 -c 'import sys,json; print("access_url" in json.load(sys.stdin))')" "False"
# The access URL (with the Bridge login in it) is readable by nobody but the server: not the
# member who added it, other members, API tokens, expand, filters, sorting or realtime.
SECRET="s3cret"
MEMBER_EMAIL="sfmember-$RUN@smoke.test"
j -H "$A" -X POST "$B/api/household/members" -d "{\"email\":\"$MEMBER_EMAIL\",\"password\":\"password123\",\"name\":\"Member\"}" > /dev/null
MEM="Authorization: $(j -X POST "$B/api/collections/users/auth-with-password" -d "{\"identity\":\"$MEMBER_EMAIL\",\"password\":\"password123\"}" | field '["token"]')"
SFKEY=$(j -H "$A" -X POST "$B/api/tokens" -d '{"name":"sf"}' | field '["token"]')
leaks() { grep -c "$SECRET\|access_url" || true; }
check "the member who added it can't read the access URL" "$(j -H "$A" "$B/api/collections/simplefin_connections/records" | leaks)" "0"
check "another member can see the connection" "$(j -H "$MEM" "$B/api/collections/simplefin_connections/records" | field '["totalItems"]')" "1"
check "another member can't read the access URL" "$(j -H "$MEM" "$B/api/collections/simplefin_connections/records/$CONN" | leaks)" "0"
check "an API token can't read the access URL" "$(j -H "Authorization: $SFKEY" "$B/api/collections/simplefin_connections/records/$CONN" | leaks)" "0"
check "expanding an account's connection doesn't show it" "$(curl -s -G -H "$MEM" "$B/api/collections/simplefin_accounts/records" --data-urlencode "expand=connection" | leaks)" "0"
check "it can't be probed with a filter" "$(curl -s -G -H "$MEM" "$B/api/collections/simplefin_connections/records" --data-urlencode "filter=access_url~'$SECRET'" | field '["status"]')" "400"
check "or with a filter through an account" "$(curl -s -G -H "$MEM" "$B/api/collections/simplefin_accounts/records" --data-urlencode "filter=connection.access_url~'$SECRET'" | field '["status"]')" "400"
check "or by sorting on it" "$(curl -s -G -H "$MEM" "$B/api/collections/simplefin_connections/records" --data-urlencode "sort=access_url" | field '["status"]')" "400"
RT_LOG=$(mktemp)
curl -s -N --max-time 5 "$B/api/realtime" > "$RT_LOG" &
RT_PID=$!
for i in $(seq 1 20); do grep -q clientId "$RT_LOG" && break; sleep 0.1; done
RT_CLIENT=$(grep -o '"clientId":"[^"]*"' "$RT_LOG" | cut -d'"' -f4)
j -H "$MEM" -X POST "$B/api/realtime" -d "{\"clientId\":\"$RT_CLIENT\",\"subscriptions\":[\"simplefin_connections\",\"simplefin_accounts?expand=connection\"]}" > /dev/null
j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" > /dev/null
wait $RT_PID || true
check "realtime sends connection updates" "$(grep -c '"collectionName":"simplefin_connections"' "$RT_LOG" | awk '{print ($1 > 0)}')" "1"
check "realtime doesn't send the access URL" "$(leaks < "$RT_LOG")" "0"
rm -f "$RT_LOG"
check "another household doesn't see the connection" "$(j -H "$OTHER" "$B/api/collections/simplefin_accounts/records" | field '["totalItems"]')" "0"
check "another household can't pull it" "$(j -H "$OTHER" -X POST "$B/api/simplefin/$CONN/sync" | field '["status"]')" "404"
check "another household can't disconnect it" "$(j -H "$OTHER" -X DELETE "$B/api/simplefin/$CONN" | field '["status"]')" "404"
check "connections can't be made through the collection API" "$(j -H "$A" -X POST "$B/api/collections/simplefin_connections/records" -d '{"access_url":"https://u:p@x/simplefin"}' | field '["status"]')" "403"
sfacct() { curl -s -G -H "$A" "$B/api/collections/simplefin_accounts/records" --data-urlencode "filter=name='$1'" | field '["items"][0]["id"]'; }
SF_CHK=$(sfacct "Everyday Checking"); SF_VISA=$(sfacct "Sunshine Visa"); SF_MTG=$(sfacct "Home Mortgage"); SF_SAV=$(sfacct "High Yield Savings")
CHK=$(j -H "$A" -X POST "$B/api/collections/assets/records" -d '{"name":"SF Checking","type":"checking"}' | field '["id"]')
SVISA=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"SF Visa","type":"credit_card"}' | field '["id"]')
MTG=$(j -H "$A" -X POST "$B/api/collections/debts/records" -d '{"name":"SF Mortgage","type":"mortgage"}' | field '["id"]')
OTHER_ASSET=$(j -H "$OTHER" -X POST "$B/api/collections/assets/records" -d '{"name":"Theirs","type":"checking"}' | field '["id"]')
j -H "$A" -X POST "$B/api/collections/earners/records" -d '{"name":"SF Earner","employer":"Acme Corp"}' > /dev/null
check "an account can't fill another household's asset" "$(j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_CHK" -d "{\"use\":\"spending\",\"asset\":\"$OTHER_ASSET\"}" | field '["status"]')" "404"
check "the bank's balance can't be changed by hand" "$(j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_CHK" -d '{"balance":1}' | field '["status"]')" "404"
FROM="$(date -u -d '-30 days' +%Y-%m-%d) 12:00:00.000Z"
j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_CHK" -d "{\"use\":\"spending\",\"asset\":\"$CHK\",\"sync_from\":\"$FROM\"}" > /dev/null
j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_VISA" -d "{\"use\":\"spending\",\"debt\":\"$SVISA\",\"sync_from\":\"$FROM\"}" > /dev/null
j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_MTG" -d "{\"use\":\"balance\",\"debt\":\"$MTG\"}" > /dev/null
j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_SAV" -d '{"use":"ignore"}' > /dev/null
check "a pull brings in posted and pending transactions and the card payment" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["transactions"], d["payments"])')" "5 1"
check "pulling again adds nothing" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["transactions"], d["payments"])')" "0 0"
check "the card payment came from checking, so it isn't spending too" "$(j -H "$A" "$B/api/collections/debt_payments/records?filter=(debt='$SVISA')" | python3 -c 'import sys,json; print([(p["amount"], p["from_asset"] == sys.argv[1]) for p in json.load(sys.stdin)["items"]])' "$CHK")" "[(400, True)]"
check "the paycheck is matched to its earner by employer" "$(j -H "$A" "$B/api/collections/transactions/records?filter=(account_asset='$CHK'%26%26kind='income')" | python3 -c 'import sys,json; print([(t["amount"], bool(t["earner"]), t["paystub_status"]) for t in json.load(sys.stdin)["items"]])')" "[(2104.33, True, 'needs_paystub')]"
check "checking spending lands in checking" "$(j -H "$A" "$B/api/collections/transactions/records?filter=(account_asset='$CHK'%26%26kind='expense')" | python3 -c 'import sys,json; print(sorted((t["payee"], t["pending"]) for t in json.load(sys.stdin)["items"]))')" "[('Bean There Coffee', True), ('Publix', False)]"
check "the card's balance is what the bank says" "$(j -H "$A" "$B/api/collections/debts/records/$SVISA" | field '["balance"]')" "612.4"
check "the mortgage's balance is what the bank says" "$(j -H "$A" "$B/api/collections/debts/records/$MTG" | field '["balance"]')" "245000"
check "checking's value is what the bank says" "$(j -H "$A" "$B/api/collections/assets/records/$CHK" | field '["value"]')" "2450.1"
COFFEE=$(curl -s -G -H "$A" "$B/api/collections/transactions/records" --data-urlencode "filter=pending=true && account_asset='$CHK'" | field '["items"][0]["id"]')
j -H "$A" -X PATCH "$B/api/collections/transactions/records/$COFFEE" -d "{\"envelope\":\"$XMAS\"}" > /dev/null
check "a pending transaction comes out of its envelope" "$(j -H "$A" "$B/api/collections/transactions/records/$COFFEE" | python3 -c 'import sys,json; t=json.load(sys.stdin); print(t["amount"], t["pending"], t["envelope"] == sys.argv[1])' "$XMAS")" "5 True True"
curl -s -X POST "$SF/settle" > /dev/null
check "when it posts under a new id, it's settled, not added again" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["transactions"], d["settled"])')" "0 1"
check "and the same transaction takes the posted amount (the tip) and keeps its envelope" "$(j -H "$A" "$B/api/collections/transactions/records/$COFFEE" | python3 -c 'import sys,json; t=json.load(sys.stdin); print(t["amount"], t["pending"], t["envelope"] == sys.argv[1], t["external_id"].endswith("-T-COFFEE"))' "$XMAS")" "6.25 False True True"
check "pulling after it posted adds nothing" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["transactions"], d["settled"])')" "0 0"
check "the next pull starts a few days before the last" "$(curl -s "$SF/requests" | python3 -c 'import sys,json,time; r=[q for q in json.load(sys.stdin) if "start-date" in q][-1]; print(round((time.time()-int(r["start-date"]))/86400) in (5,6))')" "True"
check "the hourly check's minute is off the top of the hour" "$(j -H "$A" "$B/api/simplefin" | python3 -c 'import sys,json; m=json.load(sys.stdin)["minute"]; print(4 <= m <= 56 and abs(m-30) > 3)')" "True"
# Onboarding: a connection made in step 1 holds its transactions until setup is finished.
H="Authorization: $(token_for hold)"
HCONN=$(j -H "$H" -X POST "$B/api/simplefin/connect" -d "{\"setup_token\":\"$(curl -s "$SF/token")\",\"hold\":true}" | field '["id"]')
check "a connection made in onboarding holds" "$(j -H "$H" "$B/api/simplefin" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["holding"], d["imported"])')" "True False"
hacct() { curl -s -G -H "$H" "$B/api/collections/simplefin_accounts/records" --data-urlencode "filter=name='$1'" | field '["items"][0]["id"]'; }
HCHK=$(j -H "$H" -X POST "$B/api/collections/assets/records" -d '{"name":"Held Checking","type":"checking"}' | field '["id"]')
TODAY="$(date -u +%Y-%m-%d)"
j -H "$H" -X PATCH "$B/api/collections/simplefin_accounts/records/$(hacct 'Everyday Checking')" -d "{\"use\":\"spending\",\"asset\":\"$HCHK\",\"sync_from\":\"$TODAY 12:00:00.000Z\"}" > /dev/null
check "a held connection pulls no transactions" "$(j -H "$H" -X POST "$B/api/simplefin/$HCONN/sync" | field '["transactions"]')" "0"
check "but it still keeps balances current" "$(j -H "$H" "$B/api/collections/assets/records/$HCHK" | field '["value"]')" "2450.1"
MONTH_START="$(date -u -d '-10 days' +%Y-%m-%d)"
check "finishing setup without an import starts from the day chosen" "$(j -H "$H" -X POST "$B/api/simplefin/finish" -d "{\"from\":\"$MONTH_START\"}" | field '["transactions"]')" "4"
check "and moves the account's start back to it" "$(j -H "$H" "$B/api/collections/simplefin_accounts/records/$(hacct 'Everyday Checking')" | field '["sync_from"]')" "$MONTH_START 12:00:00.000Z"
check "the connection no longer holds" "$(j -H "$H" "$B/api/collections/simplefin_connections/records/$HCONN" | field '["hold"]')" "False"
check "finishing again does nothing" "$(j -H "$H" -X POST "$B/api/simplefin/finish" | field '["transactions"]')" "0"
# With history imported, the start day from the import is kept.
I="Authorization: $(token_for imp)"
ICONN=$(j -H "$I" -X POST "$B/api/simplefin/connect" -d "{\"setup_token\":\"$(curl -s "$SF/token")\",\"hold\":true}" | field '["id"]')
ICHK=$(j -H "$I" -X POST "$B/api/collections/assets/records" -d '{"name":"Imp Checking","type":"checking"}' | field '["id"]')
j -H "$I" -X POST "$B/api/sync/transactions" -d '{"records":[{"external_id":"import-1","kind":"expense","date":"2026-11-01","amount":5}]}' > /dev/null
IACCT=$(curl -s -G -H "$I" "$B/api/collections/simplefin_accounts/records" --data-urlencode "filter=name='Everyday Checking'" | field '["items"][0]["id"]')
j -H "$I" -X PATCH "$B/api/collections/simplefin_accounts/records/$IACCT" -d "{\"use\":\"spending\",\"asset\":\"$ICHK\",\"sync_from\":\"$TODAY 12:00:00.000Z\"}" > /dev/null
j -H "$I" -X POST "$B/api/simplefin/finish" -d "{\"from\":\"$MONTH_START\"}" > /dev/null
check "an import's start day isn't moved back" "$(j -H "$I" "$B/api/collections/simplefin_accounts/records/$IACCT" | field '["sync_from"]')" "$TODAY 12:00:00.000Z"
# An account taken off the Bridge leaves the list; what it filled stays and can be filled again.
curl -s -X POST "$SF/drop?id=ACT-VISA" > /dev/null
curl -s -X POST "$SF/drop?id=ACT-SAV" > /dev/null
check "a pull takes accounts off the Bridge off the list" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | field '["removed"]')" "2"
check "only the accounts still on the Bridge are listed" "$(j -H "$A" "$B/api/collections/simplefin_accounts/records?sort=name" | python3 -c 'import sys,json; print([a["name"] for a in json.load(sys.stdin)["items"]])')" "['Everyday Checking', 'Home Mortgage']"
check "the card it filled stays, with its payment" "$(j -H "$A" "$B/api/collections/debt_payments/records?filter=(debt='$SVISA')" | field '["totalItems"]')" "1"
check "and its transactions" "$(j -H "$A" "$B/api/collections/transactions/records?filter=(account_debt='$SVISA')" | python3 -c 'import sys,json; print(json.load(sys.stdin)["totalItems"] > 0)')" "True"
curl -s -X POST "$SF/readd?id=ACT-VISA" > /dev/null
check "pulling again removes nothing more" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | field '["removed"]')" "0"
SF_VISA2=$(sfacct 'Sunshine Visa')
check "the card linked again is a new, unchosen account" "$(j -H "$A" "$B/api/collections/simplefin_accounts/records/$SF_VISA2" | python3 -c 'import sys,json; a=json.load(sys.stdin); print(a["sfin_id"], repr(a["use"]), repr(a["debt"]))')" "ACT-VISA-2 '' ''"
j -H "$A" -X PATCH "$B/api/collections/debts/records/$SVISA" -d '{"balance":1}' > /dev/null
check "it can fill the same card" "$(j -H "$A" -X PATCH "$B/api/collections/simplefin_accounts/records/$SF_VISA2" -d "{\"use\":\"spending\",\"debt\":\"$SVISA\",\"sync_from\":\"$TODAY 12:00:00.000Z\"}" | field '["debt"]')" "$SVISA"
check "and its pull keeps the card current without bringing anything in twice" "$(j -H "$A" -X POST "$B/api/simplefin/$CONN/sync" | field '["transactions"]') $(j -H "$A" "$B/api/collections/debts/records/$SVISA" | field '["balance"]')" "0 612.4"
check "disconnecting" "$(j -H "$A" -X DELETE "$B/api/simplefin/$CONN" | field '["ok"]')" "True"
check "what it brought in stays" "$(j -H "$A" "$B/api/collections/transactions/records?filter=(account_asset='$CHK')" | field '["totalItems"]')" "3"
check "its account list goes" "$(j -H "$A" "$B/api/collections/simplefin_accounts/records" | field '["totalItems"]')" "0"

echo
[ "$FAILS" -eq 0 ] && echo "All API checks passed." || { echo "$FAILS check(s) failed."; exit 1; }
