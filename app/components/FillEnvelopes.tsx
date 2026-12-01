import { useEffect, useMemo, useState } from "react";
import {
  errorMessage, lastMonthAmounts, listAssets, listDebts, listEarners, loadAvailable, loadMonth, saveFill, type MonthData,
} from "~/backend/api";
import type { Asset, Color, Debt, Earner, Envelope, FillMode } from "~/backend/types";
import { ErrorNote, Icon, cx } from "~/components/ui";
import { compareEnvelopes, isAnnual, summarize } from "~/lib/budget";
import { monthLabel, monthOf, todayISO } from "~/lib/dates";
import {
  availableNow, bankAvailable, budgetedAmount, fillAdds, fillShare, fillTarget, reviewFill, type AvailableMonth,
} from "~/lib/fill";
import { money, parseMoney, round2 } from "~/lib/money";

/** The last Add/Set choice for each envelope, kept on this device. */
const MODES_KEY = "ft.fillModes";
function readModes(): Record<string, FillMode> {
  try {
    return JSON.parse(localStorage.getItem(MODES_KEY) || "{}") ?? {};
  } catch {
    return {};
  }
}
function writeModes(modes: Record<string, FillMode>) {
  try {
    localStorage.setItem(MODES_KEY, JSON.stringify(modes));
  } catch {
    // Private windows: the choice just isn't remembered.
  }
}

interface Row {
  envelope: Envelope;
  /** Cash in the envelope now, before this fill. */
  balance: number;
  /** Its usual monthly amount. */
  budgeted: number;
  lastMonth: number;
  /** It already got money this month (so a second fill starts it at $0). */
  filledAlready: boolean;
}

interface Line {
  mode: FillMode;
  amount: string;
}

function defaultDate(month: string) {
  const today = todayISO();
  return today.startsWith(month) ? today : `${month}-01`;
}

/**
 * The Fill Envelopes page: fill from Available (money already outside the envelopes, like last
 * month's wages sitting in the bank) or from new income, add to or set each envelope, and see
 * what's still available before saving.
 */
export function FillEnvelopes({ month: startMonthKey, onDone, onCancel }: {
  month: string; onDone: (month: string) => void; onCancel: () => void;
}) {
  const [source, setSource] = useState<"available" | "income">("available");
  const [name, setName] = useState(`${monthLabel(startMonthKey).split(" ")[0]} fill`);
  const [date, setDate] = useState(defaultDate(startMonthKey));
  const month = /^\d{4}-\d{2}-\d{2}$/.test(date) ? date.slice(0, 7) : startMonthKey;
  const [notes, setNotes] = useState("");
  const [incomeAmount, setIncomeAmount] = useState("");
  const [incomePayee, setIncomePayee] = useState("");
  const [earner, setEarner] = useState("");

  const [data, setData] = useState<MonthData | null>(null);
  const [last, setLast] = useState<Record<string, number>>({});
  const [rowsAvail, setRowsAvail] = useState<AvailableMonth[] | null>(null);
  const [earners, setEarners] = useState<Earner[]>([]);
  const [accounts, setAccounts] = useState<{ assets: Asset[]; debts: Debt[] } | null>(null);
  const [lines, setLines] = useState<Record<string, Line>>({});
  const [fixing, setFixing] = useState(false);
  const [fixedAvailable, setFixedAvailable] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    setData(null);
    Promise.all([loadMonth(month), lastMonthAmounts(month), loadAvailable(), listEarners(), listAssets(), listDebts()])
      .then(([d, l, a, e, assets, debts]) => {
        if (!live) return;
        setData(d);
        setLast(l);
        setRowsAvail(a);
        setEarners(e.filter((x) => !x.archived));
        setAccounts({ assets, debts });
      })
      .catch((err) => live && setError(errorMessage(err)));
    return () => { live = false; };
  }, [month]);

  const rows = useMemo<Row[]>(() => {
    if (!data) return [];
    const s = summarize(data.envelopes, data.allocations, data.transactions, data.carried, 0, month, data.yearSpent);
    return s.envelopes
      .filter((e) => !e.envelope.archived)
      .sort((a, b) => compareEnvelopes(a.envelope, b.envelope))
      .map((e) => {
        const balance = e.historyOnly ? 0 : e.left;
        return {
          envelope: e.envelope,
          balance,
          budgeted: budgetedAmount(e.envelope, last[e.envelope.id] ?? 0, balance, month),
          lastMonth: Math.max(0, last[e.envelope.id] ?? 0),
          filledAlready: e.planned !== 0,
        };
      });
  }, [data, last, month]);

  // Starting amounts: each envelope's usual amount, or $0 if it already got money this month.
  useEffect(() => {
    if (!data) return;
    const modes = readModes();
    setLines((prev) => {
      const next: Record<string, Line> = {};
      for (const r of rows) {
        next[r.envelope.id] = prev[r.envelope.id] ?? {
          mode: modes[r.envelope.id] ?? "add",
          amount: (r.filledAlready ? 0 : r.budgeted).toFixed(2),
        };
      }
      return next;
    });
  }, [rows, data]);

  const counted = useMemo(
    () => (rowsAvail ? availableNow(rowsAvail, monthOf(), month) : { amount: 0, since: null }),
    [rowsAvail, month],
  );
  // No bank figure yet (a first fill, or months filled before fills asked for one): ask for it.
  const firstFill = rowsAvail !== null && !availableNow(rowsAvail, monthOf()).counted;
  // What the accounts say: checking less card balances less what's already in envelopes.
  const bank = useMemo(
    () => (accounts && data ? bankAvailable(accounts.assets, accounts.debts, rows.map((r) => r.balance)) : null),
    [accounts, data, rows],
  );
  const editingAvailable = source === "available" && (fixing || firstFill);
  const available = source === "income"
    ? parseMoney(incomeAmount)
    : editingAvailable && fixedAvailable !== "" ? parseMoney(fixedAvailable) : counted.amount;

  useEffect(() => {
    if (!firstFill || fixedAvailable !== "" || !rowsAvail || !accounts || !data) return;
    setFixedAvailable((bank && bank.cash > 0 ? bank.available : counted.amount).toFixed(2));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [firstFill, rowsAvail, accounts, data]);

  const added = (r: Row) => {
    const l = lines[r.envelope.id];
    return l ? fillAdds(l.mode, parseMoney(l.amount), r.balance) : 0;
  };
  const review = reviewFill(available, rows.map(added));

  function setLine(id: string, patch: Partial<Line>) {
    setLines((prev) => ({ ...prev, [id]: { ...prev[id], ...patch } }));
    if (patch.mode) writeModes({ ...readModes(), [id]: patch.mode });
  }

  function quickFill(kind: "budgeted" | "last" | "none") {
    setLines((prev) => {
      const next = { ...prev };
      for (const r of rows) {
        const v = kind === "budgeted" ? r.budgeted : kind === "last" ? r.lastMonth : 0;
        next[r.envelope.id] = { ...next[r.envelope.id], amount: v.toFixed(2) };
      }
      return next;
    });
  }

  async function save(e: React.FormEvent) {
    e.preventDefault();
    if (source === "income" && !(parseMoney(incomeAmount) > 0)) return setError("Enter how much the new income is.");
    const filled = rows
      .map((r) => ({ r, l: lines[r.envelope.id] }))
      .filter(({ l }) => !!l)
      .map(({ r, l }) => ({ envelope: r.envelope.id, mode: l.mode, amount: parseMoney(l.amount), added: added(r) }))
      .filter((l) => l.added !== 0);
    const adjust = source === "available" && editingAvailable && fixedAvailable !== ""
      ? round2(parseMoney(fixedAvailable) - counted.amount) : 0;
    const start = source === "available" && firstFill && fixedAvailable !== "";
    if (!filled.length && source !== "income" && !adjust && !start) return setError("Put something in at least one envelope.");
    setBusy(true);
    setError(null);
    try {
      await saveFill({
        month, name: name.trim(), date, notes: notes.trim(), source, lines: filled,
        ...(adjust ? { adjust } : {}),
        ...(start ? { start } : {}),
        ...(source === "income" ? { income: { amount: parseMoney(incomeAmount), payee: incomePayee.trim(), earner } } : {}),
      });
      onDone(month);
    } catch (err) {
      setError(errorMessage(err));
      setBusy(false);
    }
  }

  const monthly = rows.filter((r) => !isAnnual(r.envelope));
  const annual = rows.filter((r) => isAnnual(r.envelope));
  const leftColor: Color = review.left === 0 ? "mint" : review.left > 0 ? "butter" : "coral";

  return (
    <form onSubmit={save} className="mt-6 pb-28 lg:pb-0">
      <div className="flex flex-wrap items-center justify-between gap-3">
        <h2 className="text-3xl font-black">Fill envelopes</h2>
        <button type="button" className="btn-ghost text-sm" onClick={onCancel}>
          <Icon name="left" className="h-4 w-4" /> Back to the budget
        </button>
      </div>

      <div className="mt-5 grid grid-cols-1 items-start gap-6 lg:grid-cols-[minmax(0,1fr)_340px]">
        <div className="space-y-6">
          {/* 1. Fill from */}
          <section className="chunk c-white p-5 sm:p-6" aria-labelledby="fill-from">
            <StepTitle n={1} id="fill-from">Fill from</StepTitle>
            <div className="mt-4 inline-flex rounded-full bg-[rgba(106,93,123,.08)] p-1 font-black" role="tablist" aria-label="Fill from">
              {([["available", "Available", "🏦"], ["income", "New income", "💼"]] as const).map(([key, label, emoji]) => (
                <button key={key} type="button" role="tab" aria-selected={source === key} onClick={() => setSource(key)}
                  className={cx("rounded-full px-4 py-2 sm:px-5", source === key && "bg-white shadow")}>
                  <span aria-hidden="true">{emoji}</span> {label}
                </button>
              ))}
            </div>
            <p className="mt-3 text-sm font-semibold opacity-80">
              {source === "available"
                ? "Money already in the bank that isn't in an envelope yet, like last month's paychecks."
                : "A deposit that just came in. It's saved as income, and what you don't put in an envelope stays available."}
            </p>

            <div className="mt-4 grid grid-cols-1 gap-4 sm:grid-cols-2">
              <Labeled label="Name">
                {(id) => <input id={id} className="input" value={name} onChange={(e) => setName(e.target.value)} maxLength={120} />}
              </Labeled>
              <Labeled label="Date">
                {(id) => <input id={id} className="input" type="date" value={date} required onChange={(e) => setDate(e.target.value)} />}
              </Labeled>
              {source === "income" && (
                <>
                  <Labeled label="Amount">
                    {(id) => <MoneyBox id={id} value={incomeAmount} onChange={setIncomeAmount} placeholder="0.00" />}
                  </Labeled>
                  <Labeled label="Received from">
                    {(id) => <input id={id} className="input" value={incomePayee} placeholder="Employer, refund, gift…"
                      onChange={(e) => setIncomePayee(e.target.value)} />}
                  </Labeled>
                  {earners.length > 0 && (
                    <Labeled label="Whose paycheck">
                      {(id) => (
                        <select id={id} className="input appearance-none" value={earner} onChange={(e) => setEarner(e.target.value)}>
                          <option value="">Not a paycheck</option>
                          {earners.map((x) => <option key={x.id} value={x.id}>{x.name}</option>)}
                        </select>
                      )}
                    </Labeled>
                  )}
                </>
              )}
            </div>
            {month !== startMonthKey && (
              <p className="mt-3 text-sm font-bold">This fill goes into {monthLabel(month)}.</p>
            )}
          </section>

          {/* 2. Fill your envelopes */}
          <section className="chunk c-white p-5 sm:p-6" aria-labelledby="fill-envelopes">
            <div className="flex flex-wrap items-center justify-between gap-3">
              <StepTitle n={2} id="fill-envelopes">Fill your envelopes</StepTitle>
              <label className="relative">
                <span className="sr-only">Quick fill</span>
                <select className="input appearance-none py-2 pl-4 pr-10 text-sm font-extrabold" value=""
                  onChange={(e) => { if (e.target.value) quickFill(e.target.value as "budgeted" | "last" | "none"); }}>
                  <option value="">Quick fill…</option>
                  <option value="budgeted">Every envelope's budget</option>
                  <option value="last">What each got last month</option>
                  <option value="none">Nothing (start from $0)</option>
                </select>
                <Icon name="down" className="pointer-events-none absolute right-3 top-1/2 h-4 w-4 -translate-y-1/2" />
              </label>
            </div>
            <p className="mt-2 text-sm font-semibold opacity-80">
              <b>Add</b> puts the amount in. <b>Set</b> tops the envelope up to the amount, counting what's already there.
            </p>

            {!data ? (
              <div className="py-12 text-center text-5xl"><span className="bob inline-block">✉️</span></div>
            ) : rows.length === 0 ? (
              <p className="mt-6 font-semibold">No envelopes yet. Make some on the budget page first.</p>
            ) : (
              <>
                <FillGroup title="Monthly" rows={monthly} lines={lines} added={added} onLine={setLine} />
                {annual.length > 0 && <FillGroup title="Annual" rows={annual} lines={lines} added={added} onLine={setLine} />}
              </>
            )}
          </section>
        </div>

        {/* 3. Review and save */}
        <aside className="lg:sticky lg:top-28" aria-labelledby="fill-review">
          <section className="chunk c-white p-5 sm:p-6">
            <StepTitle n={3} id="fill-review">Review and save</StepTitle>
            <dl className="mt-4 space-y-2 font-bold">
              <div className="flex items-baseline justify-between gap-3">
                <dt>{source === "income" ? "New income" : "Currently available"}</dt>
                <dd className="num">
                  {source === "available" && !editingAvailable ? (
                    <span className="flex items-baseline gap-2">
                      {money(counted.amount, { cents: true })}
                      <button type="button" className="text-xs font-extrabold underline opacity-70 hover:opacity-100"
                        onClick={() => { setFixing(true); setFixedAvailable(counted.amount.toFixed(2)); }}>
                        Fix
                      </button>
                    </span>
                  ) : money(available, { cents: true })}
                </dd>
              </div>
              {editingAvailable && (
                <div className="tray p-3">
                  <Labeled label={firstFill ? "How much money isn't in an envelope yet?" : "What's really available"}>
                    {(id) => <MoneyBox id={id} value={fixedAvailable} onChange={setFixedAvailable} allowNegative />}
                  </Labeled>
                  <p className="mt-1 text-xs font-semibold opacity-75">
                    {firstFill
                      ? "From now on the app keeps track: income adds to it, fills take from it."
                      : `The app worked out ${money(counted.amount, { cents: true })}. Saving keeps your figure.`}
                  </p>
                  {bank && bank.cash > 0 && (
                    <div className="mt-3 text-xs font-bold" data-testid="bank-figure">
                      <div className="opacity-75">From your accounts:</div>
                      <dl className="mt-1 space-y-0.5">
                        <BankLine label="Checking and cash" value={bank.cash} />
                        {bank.cards > 0 && <BankLine label="Owed on credit cards" value={-bank.cards} />}
                        <BankLine label="Already in envelopes" value={-bank.inEnvelopes} />
                        <BankLine label="Not in an envelope" value={bank.available} strong />
                      </dl>
                      {round2(parseMoney(fixedAvailable)) !== bank.available && (
                        <button type="button" className="mt-1 underline opacity-80 hover:opacity-100"
                          onClick={() => setFixedAvailable(bank.available.toFixed(2))}>
                          Use {money(bank.available, { cents: true })}
                        </button>
                      )}
                    </div>
                  )}
                </div>
              )}
              <div className="flex items-baseline justify-between gap-3">
                <dt>Used this fill</dt>
                <dd className="num">{money(review.used, { cents: true })}</dd>
              </div>
            </dl>
            <div className={cx("chunk mt-4 flex items-center justify-between gap-3 px-4 py-3", `c-${leftColor}`)}
              style={{ borderRadius: 22, boxShadow: "0 5px 0 var(--cd)" }} role="status" aria-live="polite">
              <span className="font-extrabold">{review.left < 0 ? "Over by" : "Still available"}</span>
              <span className="num text-2xl font-black" data-testid="still-available">{money(Math.abs(review.left), { cents: true })}</span>
            </div>
            {review.left < 0 && (
              <p className="mt-2 text-sm font-bold">That's more than you have. Trim an envelope, or fix Available if the bank has more.</p>
            )}
            <div className="mt-4">
              <Labeled label="Notes">
                {(id) => <textarea id={id} className="input min-h-[70px]" placeholder="Optional" value={notes}
                  onChange={(e) => setNotes(e.target.value)} maxLength={2000} />}
              </Labeled>
            </div>
            <div className="mt-4"><ErrorNote message={error} /></div>
            <div className="mt-4 hidden gap-3 lg:flex">
              <button className="btn c-mint flex-1" disabled={busy || !data}>{busy ? "Saving…" : "Save fill"}</button>
              <button type="button" className="btn c-white" onClick={onCancel}>Cancel</button>
            </div>
          </section>
          <ul className="mt-6 hidden space-y-2 px-2 text-sm font-semibold opacity-80 lg:block">
            <li>💡 Fill next month from this month's paychecks and you're a month ahead: every envelope is full on the 1st.</li>
            <li>💡 Can't fill everything? Fill what's due before the next paycheck first.</li>
          </ul>
        </aside>
      </div>

      {/* Phones: Still available and Save stay in reach while scrolling the envelopes. */}
      <div className="fixed inset-x-0 bottom-0 z-40 p-3 lg:hidden">
        <div className={cx("chunk mx-auto flex max-w-xl items-center justify-between gap-3 px-4 py-3", `c-${leftColor}`)}
          style={{ borderRadius: 24, boxShadow: "0 5px 0 var(--cd), 0 12px 24px rgba(106,93,123,.2)" }}>
          <span className="leading-tight">
            <span className="block text-xs font-extrabold uppercase opacity-75">{review.left < 0 ? "Over by" : "Still available"}</span>
            <span className="num text-xl font-black">{money(Math.abs(review.left), { cents: true })}</span>
          </span>
          <span className="flex gap-2">
            <button type="button" className="btn btn-sm c-white" onClick={onCancel}>Cancel</button>
            <button className="btn btn-sm c-mint" disabled={busy || !data}>{busy ? "Saving…" : "Save"}</button>
          </span>
        </div>
      </div>
    </form>
  );
}

function StepTitle({ n, id, children }: { n: number; id: string; children: React.ReactNode }) {
  return (
    <h3 id={id} className="flex items-center gap-3 text-xl font-black">
      <span className="c-lilac inline-flex h-9 w-9 items-center justify-center rounded-full text-lg"
        style={{ background: "var(--cd)", color: "white" }} aria-hidden="true">{n}</span>
      {children}
    </h3>
  );
}

let labeledId = 0;
function Labeled({ label, children }: { label: string; children: (id: string) => React.ReactNode }) {
  const [id] = useState(() => `fill-field-${++labeledId}`);
  return (
    <div>
      <label htmlFor={id} className="field-label">{label}</label>
      {children(id)}
    </div>
  );
}

function MoneyBox({ id, value, onChange, placeholder, allowNegative, className, ...rest }: {
  id?: string; value: string; onChange: (v: string) => void; placeholder?: string; allowNegative?: boolean; className?: string;
  "aria-label"?: string;
}) {
  return (
    <div className={cx("relative", className)}>
      <span className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 font-black opacity-60">$</span>
      <input id={id} className="input num pl-7 pr-3 text-right" inputMode="decimal" type="number" step="0.01"
        min={allowNegative ? undefined : 0} value={value} placeholder={placeholder}
        onChange={(e) => onChange(e.target.value)} onFocus={(e) => e.currentTarget.select()} {...rest} />
    </div>
  );
}

function FillGroup({ title, rows, lines, added, onLine }: {
  title: string; rows: Row[]; lines: Record<string, Line>; added: (r: Row) => number;
  onLine: (id: string, patch: Partial<Line>) => void;
}) {
  const [open, setOpen] = useState(true);
  const filled = rows.filter((r) => added(r) !== 0).length;
  return (
    <section className="mt-5" aria-label={title}>
      <button type="button" onClick={() => setOpen(!open)} aria-expanded={open}
        className="flex w-full items-center justify-between gap-3 rounded-2xl bg-[rgba(var(--ink-rgb),.06)] px-4 py-2 text-left">
        <span className="flex items-center gap-2 text-lg font-black">
          <Icon name="right" className={cx("h-5 w-5 transition-transform", open && "rotate-90")} />
          {title}
        </span>
        <span className="text-sm font-extrabold">
          Filled: <span className="pill c-mint ml-1" data-testid={`filled-${title.toLowerCase()}`}>{filled}</span>
        </span>
      </button>
      {open && (
        <ul className="mt-1">
          {rows.map((r) => {
            const l = lines[r.envelope.id];
            return l ? <FillRow key={r.envelope.id} r={r} line={l} added={added(r)} onLine={(p) => onLine(r.envelope.id, p)} /> : null;
          })}
        </ul>
      )}
    </section>
  );
}

function FillRow({ r, line, added, onLine }: {
  r: Row; line: Line; added: number; onLine: (patch: Partial<Line>) => void;
}) {
  const color = (r.envelope.color || "lilac") as Color;
  const after = round2(r.balance + added);
  const target = fillTarget(r.envelope, r.budgeted);
  const scale = Math.max(after, target, 0.01);
  const share = fillShare(after, scale);
  const presets = [
    { key: "budgeted", label: `Budget · ${money(r.budgeted, { cents: true })}`, value: r.budgeted },
    ...(r.lastMonth > 0 && r.lastMonth !== r.budgeted
      ? [{ key: "last", label: `Last month · ${money(r.lastMonth, { cents: true })}`, value: r.lastMonth }] : []),
    ...(line.mode === "add" && r.balance < target && target - r.balance !== r.budgeted
      ? [{ key: "gap", label: `Up to budget · ${money(round2(target - r.balance), { cents: true })}`, value: round2(target - r.balance) }] : []),
    { key: "zero", label: "Nothing · $0.00", value: 0 },
  ];
  const name = r.envelope.name;

  return (
    <li className={cx("border-b-[3px] border-[rgba(var(--ink-rgb),.06)] py-3", `c-${color}`)} data-testid={`fill-row-${name}`}>
      <div className="flex flex-wrap items-center gap-x-4 gap-y-2">
        <div className="flex min-w-0 flex-1 basis-full items-center gap-2 sm:basis-auto">
          <span className="h-3 w-3 shrink-0 rounded-full" style={{ background: "var(--cd)" }} aria-hidden="true" />
          {r.envelope.emoji && <span aria-hidden="true">{r.envelope.emoji}</span>}
          <span className="truncate text-lg font-black">{name}</span>
          {r.envelope.rollover && !isAnnual(r.envelope) && <span className="pill c-white text-[10px]">ROLLS</span>}
        </div>

        <div className="flex items-center gap-2">
          <div className="inline-flex rounded-full bg-[rgba(var(--ink-rgb),.08)] p-1 text-sm font-extrabold" role="radiogroup" aria-label={`${name}: add or set`}>
            {(["add", "set"] as const).map((m) => (
              <button key={m} type="button" role="radio" aria-checked={line.mode === m} onClick={() => onLine({ mode: m })}
                title={m === "add" ? "Put this much in" : "Make the envelope hold this much"}
                className={cx("rounded-full px-3 py-1", line.mode === m ? "bg-white shadow" : "opacity-70")}>
                {m === "add" ? "Add" : "Set"}
              </button>
            ))}
          </div>
          <div className="flex items-center">
            <MoneyBox value={line.amount} onChange={(v) => onLine({ amount: v })} className="w-32"
              allowNegative={false} aria-label={`${name} amount`} />
            <label className="relative -ml-1 inline-flex h-10 w-9 items-center justify-center rounded-r-2xl bg-white/80"
              title="Pick an amount">
              <span className="sr-only">Pick an amount for {name}</span>
              <Icon name="down" className="pointer-events-none h-4 w-4" />
              <select className="absolute inset-0 cursor-pointer opacity-0" value=""
                onChange={(e) => {
                  const p = presets.find((x) => x.key === e.target.value);
                  if (p) onLine({ amount: p.value.toFixed(2) });
                }}>
                <option value="" disabled>Pick an amount</option>
                {presets.map((p) => <option key={p.key} value={p.key}>{p.label}</option>)}
              </select>
            </label>
          </div>
        </div>

        <div className="flex min-w-[160px] flex-1 items-center gap-3">
          <div className="relative flex-1">
            <div className="meter h-3"><span style={{ width: `${Math.round(share * 100)}%` }} /></div>
            {target > 0 && after > target && (
              <span className="absolute -bottom-1 -top-1 w-[3px] -translate-x-1/2 rounded-full bg-[rgb(var(--ink-rgb))] opacity-60"
                style={{ left: `${(target / scale) * 100}%` }} title="Budget" />
            )}
          </div>
          <span className="w-24 shrink-0 text-right leading-tight">
            <span className={cx("num block font-black", after < 0 && "text-[#c45c5c]")} data-testid={`after-${name}`}>
              {money(after, { cents: true })}
            </span>
            <span className="num block text-xs font-extrabold opacity-60"
              title={isAnnual(r.envelope) && r.envelope.goal > 0 ? "Yearly goal" : "Budget"}>
              {money(target, { cents: true })}
            </span>
          </span>
        </div>
      </div>
      {added !== 0 && line.mode === "set" && (
        <div className="mt-1 text-xs font-bold opacity-70">
          {added > 0 ? `Adds ${money(added, { cents: true })}` : `Takes ${money(-added, { cents: true })} back out`} (it has {money(r.balance, { cents: true })} now)
        </div>
      )}
    </li>
  );
}

/** One line of the bank figure: a label and a signed amount. */
function BankLine({ label, value, strong }: { label: string; value: number; strong?: boolean }) {
  return (
    <div className={cx("flex items-baseline justify-between gap-3", strong && "border-t border-[rgba(106,93,123,.2)] pt-0.5 font-black")}>
      <dt>{label}</dt>
      <dd className="num">{value < 0 ? "−" : ""}{money(Math.abs(value), { cents: true })}</dd>
    </div>
  );
}
