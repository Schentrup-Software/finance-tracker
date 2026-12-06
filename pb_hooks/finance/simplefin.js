// SimpleFIN Bridge (https://beta-bridge.simplefin.org): the pure parts.
//
// Plain functions with no PocketBase globals, so the unit tests can load this file
// as it is (testing/unit/simplefin.test.ts). finance/lib.js does the HTTP calls and
// the saving.
//
// How SimpleFIN works:
// - The person makes a setup token on the Bridge. It is a base64'd claim URL.
// - POST to the claim URL (once) answers with an access URL, https://user:pass@host/simplefin.
// - GET <access URL>/accounts?start-date=&end-date= answers with every account the
//   person connected, its balance, and its posted transactions in the window
//   (at most 90 days per request). The Bridge expects about one pull a day.
// - With pending=1 it also sends transactions that haven't posted yet (pending: true).
//   Some banks give the posted one a new id, and its amount can change (a tip).
// - The Bridge can take minutes to answer while it waits on slow banks, and it counts
//   every request against a small daily quota, so a pull waits long and retries little.

const B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
const DAY = 86400;
// The Bridge answers at most 90 days per request.
const MAX_WINDOW_DAYS = 89;
// Each pull reaches back this far before the last one, for transactions that post late.
const OVERLAP_DAYS = 5;
// A card payment and the checking withdrawal that paid it can post this many days apart.
const PAIR_DAYS = 5;
// A pending transaction can post this many days after it happened.
const SETTLE_DAYS = 10;
// A pending transaction the bank stopped sending, with nothing posted to match it, is
// dropped (a hold that was let go) once it's this many days old.
const PENDING_GRACE_DAYS = 3;
// How long one request to the Bridge may take. PocketBase gives up on an HTTP answer after
// five minutes, so "Pull now" has to finish inside that.
const FETCH_TIMEOUT_SECONDS = 240;
// A morning pull that failed is tried again once an hour for this many hours.
const RETRY_HOURS = 3;

/** Decodes base64 (standard or URL-safe, padding optional) to a string. */
function decodeBase64(text) {
  const s = String(text || "").replace(/\s+/g, "").replace(/-/g, "+").replace(/_/g, "/").replace(/=+$/, "");
  let bits = 0;
  let value = 0;
  let out = "";
  for (let i = 0; i < s.length; i++) {
    const n = B64.indexOf(s[i]);
    if (n === -1) throw new Error("not base64");
    value = (value << 6) | n;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out += String.fromCharCode((value >> bits) & 0xff);
    }
  }
  try {
    return decodeURIComponent(escape(out));
  } catch (_) {
    return out;
  }
}

/** Base64 of an ASCII string (for the Basic auth header). */
function encodeBase64(text) {
  let out = "";
  for (let i = 0; i < text.length; i += 3) {
    const a = text.charCodeAt(i);
    const b = i + 1 < text.length ? text.charCodeAt(i + 1) : 0;
    const c = i + 2 < text.length ? text.charCodeAt(i + 2) : 0;
    const n = (a << 16) | (b << 8) | c;
    out += B64[(n >> 18) & 63] + B64[(n >> 12) & 63];
    out += i + 1 < text.length ? B64[(n >> 6) & 63] : "=";
    out += i + 2 < text.length ? B64[n & 63] : "=";
  }
  return out;
}

/** Plain http is only allowed to this machine (for tests and a local mock). */
function isLocalHost(host) {
  return /^(localhost|127\.0\.0\.1|\[::1\])(:\d+)?$/i.test(host);
}

/**
 * The claim URL inside a setup token. A pasted claim URL or access URL is taken as is.
 * Throws an Error with a message for the person when it isn't one.
 */
function claimUrlFromToken(token) {
  const raw = String(token || "").trim();
  if (!raw) throw new Error("Paste the setup token from SimpleFIN Bridge.");
  let url = raw;
  if (!/^https?:\/\//i.test(raw)) {
    try {
      url = decodeBase64(raw).trim();
    } catch (_) {
      throw new Error("That isn't a SimpleFIN setup token. Copy the whole token from SimpleFIN Bridge.");
    }
  }
  const m = url.match(/^(https?):\/\/([^\/?#]+)(\/[^\s]*)?$/i);
  if (!m) throw new Error("That isn't a SimpleFIN setup token. Copy the whole token from SimpleFIN Bridge.");
  const host = m[2].replace(/^.*@/, "");
  if (m[1].toLowerCase() !== "https" && !isLocalHost(host)) {
    throw new Error("The setup token points at an http:// address. SimpleFIN only uses https.");
  }
  return url;
}

/** Splits https://user:pass@host/path into the URL without credentials and the login. */
function splitAccessUrl(accessUrl) {
  const m = String(accessUrl || "").trim().match(/^(https?:\/\/)([^@\/]*)@(.+)$/i);
  if (!m) return { base: String(accessUrl || "").trim().replace(/\/+$/, ""), username: "", password: "" };
  const i = m[2].indexOf(":");
  return {
    base: (m[1] + m[3]).replace(/\/+$/, ""),
    username: decodeURIComponent(i === -1 ? m[2] : m[2].slice(0, i)),
    password: i === -1 ? "" : decodeURIComponent(m[2].slice(i + 1)),
  };
}

/** Checks the claim answer is an access URL, and returns it trimmed. */
function checkAccessUrl(text) {
  const url = String(text || "").trim();
  const parts = splitAccessUrl(url);
  const m = parts.base.match(/^(https?):\/\/([^\/?#]+)/i);
  if (!m || !parts.username) throw new Error("SimpleFIN didn't answer with an access URL.");
  if (m[1].toLowerCase() !== "https" && !isLocalHost(m[2])) throw new Error("SimpleFIN answered with an http:// access URL.");
  return url;
}

/** "YYYY-MM-DD" (UTC) of a Unix time in seconds. */
function dayOf(epochSeconds) {
  return new Date(Number(epochSeconds) * 1000).toISOString().slice(0, 10);
}

/** Unix seconds at the start (UTC) of a "YYYY-MM-DD" day. */
function epochOfDay(day) {
  const d = String(day || "").slice(0, 10);
  if (!/^\d{4}-\d{2}-\d{2}$/.test(d)) return 0;
  return Math.floor(Date.UTC(+d.slice(0, 4), +d.slice(5, 7) - 1, +d.slice(8, 10)) / 1000);
}

/** Whole days between two "YYYY-MM-DD" days. */
function daysApart(a, b) {
  return Math.abs(epochOfDay(a) - epochOfDay(b)) / DAY;
}

/**
 * Where the next pull starts (Unix seconds). Each account in use that pulls
 * transactions asks for days since its last pull (less a few days, for late posts)
 * or, the first time, since its `sync_from` day. Never more than 89 days back.
 * accounts: [{ last_pulled: "YYYY-MM-DD..." | "", sync_from: "YYYY-MM-DD..." | "" }]
 */
function windowStart(nowSeconds, accounts) {
  const floor = nowSeconds - MAX_WINDOW_DAYS * DAY;
  let start = nowSeconds - OVERLAP_DAYS * DAY;
  for (const a of accounts || []) {
    let from;
    if (a.last_pulled) from = epochOfDay(a.last_pulled) - OVERLAP_DAYS * DAY;
    else if (a.sync_from) from = epochOfDay(a.sync_from);
    else from = nowSeconds - 30 * DAY;
    if (from < start) start = from;
  }
  return Math.max(floor, Math.floor(start));
}

/**
 * Whether the morning pull is due. It runs once an hour at the instance's minute:
 * a connection pulls in its morning hour (UTC) unless it was tried in the last two
 * hours, and catches up at any hour once it's gone more than a day and a bit
 * (the server was off that morning). When the last try failed (`lastSyncMs`, the last pull that
 * worked or 0 for never, is older than it), it tries again each hour for RETRY_HOURS hours after the morning hour.
 */
function isDue(nowMs, lastAttemptMs, syncHourUtc, lastSyncMs) {
  const hours = lastAttemptMs ? (nowMs - lastAttemptMs) / 3600000 : Infinity;
  if (hours >= 26) return true;
  const hour = new Date(nowMs).getUTCHours();
  if (hour === Number(syncHourUtc)) return hours >= 2;
  const failed = typeof lastSyncMs === "number" && !!lastAttemptMs && lastSyncMs < lastAttemptMs;
  const after = (hour - Number(syncHourUtc) + 24) % 24;
  // 45 minutes, not 60: the hourly check's minute can drift a little.
  return failed && hours >= 0.75 && after >= 1 && after <= RETRY_HOURS;
}

/** Whether an error from an HTTP call is a timeout (Go's wording), not a refusal or a bad address. */
function isTimeout(err) {
  return /deadline exceeded|Client\.Timeout|timeout awaiting|i\/o timeout|timed out/i.test(String((err && err.message) || err));
}

/** The seconds one request may take: SIMPLEFIN_TIMEOUT_SECONDS if set to a sensible number, else the default. */
function fetchTimeout(setting) {
  const n = Number(String(setting == null ? "" : setting).trim());
  if (!String(setting == null ? "" : setting).trim() || !Number.isFinite(n)) return FETCH_TIMEOUT_SECONDS;
  return Math.min(285, Math.max(5, Math.round(n)));
}

/** What to tell the person when the Bridge didn't answer in time. */
function slowMessage(seconds) {
  const wait = seconds >= 120 && seconds % 60 === 0 ? seconds / 60 + " minutes" : seconds + " seconds";
  return "SimpleFIN Bridge didn't answer within " + wait + ". The Bridge is slow sometimes while it " +
    "checks your banks. Nothing was changed. The morning pull tries again on its own, or press Pull now in a little while.";
}

/** A minute for the hourly check, kept away from the busy top and bottom of the hour. */
function pickMinute(random) {
  const r = typeof random === "number" ? random : Math.random();
  const choices = [];
  for (let m = 4; m <= 56; m++) if (Math.abs(m - 30) > 3) choices.push(m);
  return choices[Math.min(choices.length - 1, Math.floor(r * choices.length))];
}

/** The minute stored in the instance's file, or null when it's missing or not a minute. */
function parseMinute(text) {
  const n = Number(String(text || "").trim());
  return Number.isInteger(n) && n >= 1 && n <= 59 ? n : null;
}

function money(value) {
  const n = Number(value);
  return Number.isFinite(n) ? Math.round(n * 100) / 100 : 0;
}

/** Statement text of a card payment (money into a card that isn't a refund). */
const PAYMENT = /\b(payment|pymt|pmt|autopay|auto[- ]?pay|e-?pay|thank you|online transfer|transfer from)\b/i;

function looksLikeCardPayment(text) {
  return PAYMENT.test(String(text || ""));
}

/** A debt's balance from a SimpleFIN balance: what's owed is negative there. */
function debtBalance(balance, debtType) {
  const b = money(balance);
  if (b < 0) return -b;
  // A card with a credit owes nothing. Some banks report loans as positive amounts owed.
  return debtType === "credit_card" ? 0 : b;
}

/** The external_id a SimpleFIN transaction gets (unique per household with the account id). */
function transactionExternalId(accountId, txId) {
  return "sfin-" + accountId + "-" + txId;
}

/** Errors and warnings in an /accounts answer, as text for the person. Handles v1 `errors` and v2 `errlist`. */
function answerErrors(body) {
  const out = [];
  for (const e of (body && body.errlist) || []) {
    const msg = e && (e.msg || e.message);
    if (msg && out.indexOf(String(msg)) === -1) out.push(String(msg));
  }
  for (const e of (body && body.errors) || []) {
    const msg = typeof e === "string" ? e : e && (e.msg || e.message);
    if (msg && out.indexOf(String(msg)) === -1) out.push(String(msg));
  }
  return out;
}

/**
 * The accounts in an /accounts answer, flattened: { id, name, org, currency, balance, available_balance, balance_date, transactions }.
 * Pending transactions are kept with `pending: true`, dated the day they happened (or `nowSeconds`'s day when the bank
 * doesn't say).
 */
function readAccounts(body, nowSeconds) {
  const today = dayOf(nowSeconds || Math.floor(Date.now() / 1000));
  const orgs = {};
  for (const c of (body && body.connections) || []) {
    if (c && c.conn_id) orgs[c.conn_id] = c.org_name || c.name || "";
  }
  const out = [];
  for (const a of (body && body.accounts) || []) {
    if (!a || !a.id) continue;
    const org = (a.org && (a.org.name || a.org.domain)) || orgs[a.conn_id] || "";
    out.push({
      id: String(a.id),
      name: String(a.name || "Account"),
      org: String(org),
      currency: String(a.currency || "USD"),
      balance: money(a.balance),
      available_balance: a["available-balance"] === undefined ? null : money(a["available-balance"]),
      balance_date: a["balance-date"] ? dayOf(a["balance-date"]) : "",
      transactions: (a.transactions || []).filter((t) => t && t.id && (t.pending === true || Number(t.posted) > 0)).map((t) => ({
        id: String(t.id),
        date: Number(t.transacted_at) > 0 ? dayOf(t.transacted_at) : Number(t.posted) > 0 ? dayOf(t.posted) : today,
        pending: t.pending === true,
        amount: money(t.amount),
        payee: String(t.payee || t.description || "").trim().slice(0, 200),
        description: String(t.description || "").trim(),
        memo: String(t.memo || "").trim(),
      })),
    });
  }
  return out;
}

/**
 * What one pull adds, before it's saved. Accounts in use:
 *   { id, name, use: "spending" | "balance", asset, debt, debt_type, sync_from, transactions }
 * `known` says whether an external_id is already saved (a transaction, or a debt
 * payment, or a withdrawal already paired with a payment).
 *
 * Spending accounts:
 * - Money out is an expense, money in is income (a paycheck, or a refund).
 * - Money into a card that reads like a payment is a payment on the card, and the
 *   withdrawal that paid it (same amount, within 5 days, on another spending account)
 *   is the other side of it, not spending.
 * - Pending transactions come in too (`pending: true`), so they come out of their
 *   envelope right away. A pending card payment waits until it posts.
 * Balance-only accounts bring in no transactions.
 */
function planPull(accounts, known) {
  const isKnown = known || (() => false);
  const plan = { transactions: [], payments: [] };
  const outflows = [];
  for (const a of accounts) {
    if (a.use !== "spending" || (!a.asset && !a.debt)) continue;
    const from = a.sync_from ? String(a.sync_from).slice(0, 10) : "";
    for (const t of a.transactions || []) {
      if (from && t.date < from) continue;
      if (!t.amount) continue;
      const ext = transactionExternalId(a.id, t.id);
      if (isKnown(ext)) continue;
      const note = t.memo && t.memo !== t.payee ? t.memo : (t.description !== t.payee ? t.description : "");
      if (a.debt && t.amount > 0 && looksLikeCardPayment(t.payee + " " + t.description)) {
        // A card payment comes in once it posts.
        if (t.pending) continue;
        plan.payments.push({ external_id: ext, debt: a.debt, date: t.date, amount: t.amount, note: t.payee, from_asset: "", from_external_id: "" });
        continue;
      }
      const tx = {
        external_id: ext, kind: t.amount < 0 ? "expense" : "income", date: t.date, amount: Math.abs(t.amount),
        payee: t.payee, note: note.slice(0, 2000), account: a.name,
        account_asset: a.asset || "", account_debt: a.asset ? "" : a.debt || "", pending: t.pending === true,
      };
      plan.transactions.push(tx);
      // Only a posted withdrawal pays a card payment.
      if (a.asset && t.amount < 0 && !tx.pending) outflows.push(tx);
    }
  }
  // Pair each new card payment with the withdrawal that paid it: closest date first.
  const used = new Set();
  for (const p of plan.payments) {
    let best = null;
    let bestDays = Infinity;
    for (const o of outflows) {
      if (used.has(o) || Math.round(o.amount * 100) !== Math.round(p.amount * 100)) continue;
      const days = daysApart(o.date, p.date);
      if (days <= PAIR_DAYS && days < bestDays) { best = o; bestDays = days; }
    }
    if (best) {
      used.add(best);
      p.from_asset = best.account_asset;
      p.from_external_id = best.external_id;
    }
  }
  plan.transactions = plan.transactions.filter((t) => !used.has(t));
  return plan;
}

const NOISE = /^(POS|DEBIT|CREDIT|PURCHASE|CARD|CHECKCARD|CHECK|ACH|VISA|MC|RECURRING|PENDING|PREAUTH|AUTH|AUTHORIZATION|ONLINE|WWW|COM|THE|SQ|TST|PAYPAL|INC|LLC|CO)$/;

/** The words of a statement value that say who it is: no store numbers or card-network noise. */
function payeeWords(text) {
  return String(text || "").toUpperCase().replace(/[^A-Z0-9]+/g, " ").trim().split(" ")
    .filter((w) => w.length >= 3 && !/\d/.test(w) && !NOISE.test(w));
}

/** Whether two statement values look like the same place ("SHELL OIL 1234" and "Shell Oil 57442"). */
function samePayee(a, b) {
  const x = payeeWords(a);
  const y = payeeWords(b);
  if (!x.length || !y.length) return false;
  return y.indexOf(x[0]) !== -1 || x.indexOf(y[0]) !== -1;
}

/**
 * Pending transactions the bank stopped sending, matched to the posted transactions that took their place
 * (banks often give the posted one a new id). Same account and direction, posting on the day or up to
 * SETTLE_DAYS later. The same amount and place match first; a different amount (a tip, a gas station's hold)
 * needs the same place.
 *   pending: [{ key, account, date, amount (signed), payee }]
 *   posted:  [{ key, account, date, amount (signed), payee }] (new posted transactions only)
 * Returns [{ pending: key, posted: key }].
 */
function matchPending(pending, posted) {
  const cents = (n) => Math.round(Number(n) * 100);
  const options = [];
  for (const p of pending || []) {
    for (const t of posted || []) {
      if (t.account !== p.account || Math.sign(t.amount) !== Math.sign(p.amount)) continue;
      const after = (epochOfDay(t.date) - epochOfDay(p.date)) / DAY;
      if (after < -1 || after > SETTLE_DAYS) continue;
      const exact = cents(t.amount) === cents(p.amount);
      const same = samePayee(p.payee, t.payee);
      if (!same && !(exact && after <= PAIR_DAYS)) continue;
      // Lower is better: the same amount and place, then the same place, then the closest day and amount.
      const rank = (exact && same ? 0 : same ? 1 : 2) * 1e9 + Math.abs(after) * 1e6 + Math.abs(cents(t.amount) - cents(p.amount));
      options.push({ p: p.key, t: t.key, rank: rank });
    }
  }
  options.sort((a, b) => a.rank - b.rank);
  const usedP = new Set();
  const usedT = new Set();
  const out = [];
  for (const o of options) {
    if (usedP.has(o.p) || usedT.has(o.t)) continue;
    usedP.add(o.p);
    usedT.add(o.t);
    out.push({ pending: o.p, posted: o.t });
  }
  return out;
}

/** Whether an unmatched pending transaction the bank stopped sending should go: it's past PENDING_GRACE_DAYS. */
function pendingDropped(date, today) {
  return (epochOfDay(today) - epochOfDay(date)) / DAY > PENDING_GRACE_DAYS;
}

/**
 * The saved accounts (by SimpleFIN id) that the Bridge no longer reports, so their rows go from the
 * Bank accounts page. Nothing is dropped when the answer had errors (a bank that failed to answer
 * can leave its accounts out) or listed no accounts at all.
 */
function droppedAccounts(savedIds, found, warnings) {
  if ((warnings && warnings.length) || !found || !found.length) return [];
  const live = new Set(found.map((a) => String(a.id)));
  return savedIds.filter((id) => !live.has(String(id)));
}

/** Whether a payee is a paycheck from this employer ("ACME CORP PAYROLL" and "Acme Corp"). */
function fromEmployer(payee, employer) {
  const norm = (s) => String(s || "").toUpperCase().replace(/[^A-Z0-9]+/g, " ").trim();
  const e = norm(employer).replace(/\b(INC|LLC|CORP|CORPORATION|CO|COMPANY|LTD)\b/g, "").replace(/\s+/g, " ").trim();
  if (e.length < 3) return false;
  return (" " + norm(payee) + " ").indexOf(" " + e + " ") !== -1;
}

module.exports = {
  PAIR_DAYS, MAX_WINDOW_DAYS, OVERLAP_DAYS, SETTLE_DAYS, PENDING_GRACE_DAYS, FETCH_TIMEOUT_SECONDS, RETRY_HOURS,
  isTimeout, fetchTimeout, slowMessage,
  decodeBase64, encodeBase64, claimUrlFromToken, splitAccessUrl, checkAccessUrl,
  dayOf, epochOfDay, daysApart, windowStart, isDue, pickMinute, parseMinute,
  looksLikeCardPayment, debtBalance, transactionExternalId, answerErrors, readAccounts, planPull, fromEmployer,
  payeeWords, samePayee, matchPending, pendingDropped, droppedAccounts,
};
