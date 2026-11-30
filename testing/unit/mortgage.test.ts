import { describe, expect, it } from "vitest";
import type { Asset, Debt } from "~/backend/types";
import { yearInterestEstimate } from "~/lib/debts";
import { mortgageInterest, settingsFor, yearReport } from "~/lib/tax";

const base = { owner: "u", created: "", updated: "" };
const debt = (id: string, extra: Partial<Debt> = {}): Debt => ({
  ...base, id, name: id, type: "mortgage", lender: "", balance: 300000, original_balance: 0, interest_rate: 6,
  minimum_payment: 2398.2, due_day: 1, notes: "", external_id: "", ...extra,
});
const home = (id: string, debts: string[], extra: Partial<Asset> = {}): Asset => ({
  ...base, id, name: id, type: "real_estate", institution: "", value: 500000, as_of: "", debts, residence: "", notes: "",
  external_id: "", ...extra,
});

/** A plain amortization: the balance after each payment and the interest in it. */
function schedule(start: number, apr: number, pay: number, n: number) {
  const r = apr / 1200;
  const out: { interest: number; after: number }[] = [];
  let b = start;
  for (let i = 0; i < n; i++) {
    const interest = b * r;
    b = b + interest - pay;
    out.push({ interest, after: b });
  }
  return out;
}

describe("a year's mortgage interest", () => {
  // 400,000 at 6%, paid on the 1st. Payment 1 is January 2027.
  const s = schedule(400000, 6, 2398.2, 36);
  const interest2027 = s.slice(0, 12).reduce((t, p) => t + p.interest, 0);

  it("walks today's balance back to January and forward to December", () => {
    // June 15, 2027: six payments (Jan to Jun) made.
    const est = yearInterestEstimate(s[5].after, 6, 2398.2, 2027, { today: new Date(2027, 5, 15) });
    expect(est).toBeCloseTo(interest2027, 1);
  });

  it("counts a payment only once its due day has come", () => {
    // June 10 with payments due the 20th: five made.
    const est = yearInterestEstimate(s[4].after, 6, 2398.2, 2027, { dueDay: 20, today: new Date(2027, 5, 10) });
    expect(est).toBeCloseTo(interest2027, 1);
  });

  it("works for a past year and a year ahead", () => {
    // March 2028 (three 2028 payments made), asking about 2027.
    expect(yearInterestEstimate(s[14].after, 6, 2398.2, 2027, { today: new Date(2028, 2, 5) })).toBeCloseTo(interest2027, 1);
    // December 31, 2026, before any 2027 payment.
    expect(yearInterestEstimate(400000, 6, 2398.2, 2027, { today: new Date(2026, 11, 31) })).toBeCloseTo(interest2027, 1);
    const in2028 = s.slice(12, 24).reduce((t, p) => t + p.interest, 0);
    expect(yearInterestEstimate(400000, 6, 2398.2, 2028, { today: new Date(2026, 11, 31) })).toBeCloseTo(in2028, 1);
  });

  it("leaves out months before the loan began", () => {
    // The loan's first payment was in July 2027; it's December 2027 now.
    const later = schedule(400000, 6, 2398.2, 6);
    const est = yearInterestEstimate(later[5].after, 6, 2398.2, 2027, { originalBalance: 400000, today: new Date(2027, 11, 2) });
    expect(est).toBeCloseTo(later.reduce((t, p) => t + p.interest, 0), 1);
  });

  it("needs a rate and a payment that covers the interest", () => {
    expect(yearInterestEstimate(300000, 0, 2000, 2027)).toBeNull();
    expect(yearInterestEstimate(300000, 6, 0, 2027)).toBeNull();
    expect(yearInterestEstimate(300000, 6, 1000, 2027)).toBeNull();
    expect(yearInterestEstimate(0, 6, 1000, 2027)).toBe(0);
  });
});

describe("mortgage interest on the Taxes tab", () => {
  const today = new Date(2027, 5, 15);

  it("counts the main home and a second home, not a rental", () => {
    const debts = [debt("main"), debt("cabin"), debt("duplex"), debt("visa", { type: "credit_card" })];
    const assets = [
      home("House", ["main"], { residence: "primary" }),
      home("Cabin", ["cabin"], { residence: "second_home" }),
      home("Duplex", ["duplex"], { residence: "rental" }),
    ];
    const m = mortgageInterest(debts, assets, 2027, null, today);
    expect(m.rows.map((r) => r.debt.id)).toEqual(["main", "cabin", "duplex"]);
    const each = m.rows[0].interest;
    expect(each).toBeGreaterThan(0);
    expect(m.total).toBeCloseTo(each * 2, 2);
    expect(m.rental).toBeCloseTo(each, 2);
    // 600k on the two homes is under the limit; the rental doesn't count toward it.
    expect(m.todo.map((t) => t.key)).not.toContain("mortgage-limit");
    const big = mortgageInterest([debt("main", { balance: 400000, minimum_payment: 3000 }), debt("cabin", { balance: 400000, minimum_payment: 3000 })], assets, 2027, null, today);
    expect(big.todo.map((t) => t.key)).toContain("mortgage-limit");
  });

  it("uses the Form 1098 figure when there is one", () => {
    const m = mortgageInterest([debt("main")], [home("House", ["main"], { residence: "primary" })], 2027, { main: 17123.45 }, today);
    expect(m.rows[0].form1098).toBe(17123.45);
    expect(m.total).toBe(17123.45);
    expect(m.todo.map((t) => t.key)).not.toContain("form-1098");
  });

  it("lists what's missing", () => {
    const debts = [debt("main", { interest_rate: 0 }), debt("loose")];
    const assets = [home("House", ["main"]), home("Other", [], { residence: "primary" }), home("Third", [], { residence: "primary" })];
    const keys = mortgageInterest(debts, assets, 2027, null, today).todo.map((t) => t.key);
    expect(keys).toEqual(expect.arrayContaining(["mortgage-home", "residence", "two-primary", "mortgage-rate"]));
    // An unset or unlinked home doesn't count yet.
    expect(mortgageInterest(debts, assets, 2027, null, today).total).toBe(0);
  });

  it("adds to the itemized total", () => {
    const settings = { ...settingsFor(2027), agi: 150000 };
    const m = mortgageInterest([debt("main")], [home("House", ["main"], { residence: "primary" })], 2027, { main: 18000 }, today);
    const r = yearReport([], settings, m);
    expect(r.itemized).toBe(18000);
    expect(r.mortgage.total).toBe(18000);
  });
});
