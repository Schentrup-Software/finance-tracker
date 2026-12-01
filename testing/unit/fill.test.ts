import { describe, expect, it } from "vitest";
import type { Envelope } from "~/backend/types";
import { availableNow, bankAvailable, budgetedAmount, fillAdds, fillShare, fillTarget, reviewFill, type AvailableMonth } from "~/lib/fill";

const row = (month: string, extra: Partial<AvailableMonth> = {}): AvailableMonth => ({
  month, budget: true, imported: false, adjust: 0, assigned: 0, income: 0, unassigned_spent: 0, lapsed: 0, ...extra,
});
const env = (extra: Partial<Envelope> = {}): Envelope => ({
  id: "e", owner: "u", created: "", updated: "", name: "E", group: "", color: "", emoji: "", default_amount: 0, rollover: false,
  sort: 0, archived: false, external_id: "", period: "", goal: 0, opening_balance: 0, opening_date: "", tax_category: "", ...extra,
});

describe("Available", () => {
  it("has nothing to count from before the first fill", () => {
    expect(availableNow([row("2026-11", { imported: true, income: 9000 })], "2026-12")).toEqual({ amount: 0, since: null, counted: false });
  });

  it("starts after the last imported month, counting a fill that's about to make a month", () => {
    const rows = [
      row("2026-10", { imported: true, income: 8000, assigned: 50 }),
      row("2026-11", { imported: true, income: 9000 }),
      row("2026-12", { budget: false, income: 2500 }),
    ];
    expect(availableNow(rows, "2026-12", "2026-12")).toEqual({ amount: 2500, since: "2026-12", counted: false });
  });

  it("adds income and corrections, takes away fills and spending with no envelope", () => {
    const rows = [
      row("2026-12", { adjust: 12000, assigned: 9000, income: 3000, unassigned_spent: 40 }),
      row("2027-01", { assigned: 5000 }),
    ];
    expect(availableNow(rows, "2026-12").amount).toBe(12000 + 3000 - 9000 - 40 - 5000);
  });

  it("gets back what plain monthly envelopes had left once their month is over", () => {
    const rows = [row("2026-12", { adjust: 1000, assigned: 800, lapsed: 120 })];
    expect(availableNow(rows, "2026-12").amount).toBe(200);
    expect(availableNow(rows, "2027-01").amount).toBe(320);
  });

  it("ignores months before the first budget", () => {
    const rows = [row("2026-10", { budget: false, income: 999 }), row("2026-11", { adjust: 10 })];
    expect(availableNow(rows, "2026-12")).toEqual({ amount: 10, since: "2026-11", counted: true });
  });
});

describe("Available with no bank figure", () => {
  it("isn't counted when a month was filled without telling the app what was in the bank", () => {
    // A month started before fills asked for the bank: $0 in, $10,935.20 into envelopes.
    const rows = [row("2026-11", { imported: true, income: 9000 }), row("2026-12", { assigned: 10935.2 })];
    expect(availableNow(rows, "2026-12")).toEqual({ amount: -10935.2, since: "2026-12", counted: false });
  });

  it("is counted once a first fill or a Fix gives the bank figure", () => {
    expect(availableNow([row("2026-12", { start: true, assigned: 500 })], "2026-12").counted).toBe(true);
    expect(availableNow([row("2026-12", { assigned: 500 }), row("2027-01", { adjust: 20 })], "2027-01").counted).toBe(true);
  });

  it("works out the bank figure: checking less card balances less what's in envelopes", () => {
    const fig = bankAvailable(
      [{ type: "checking", value: 20720.88 }, { type: "savings", value: 5000 }, { type: "401k", value: 90000 }],
      [{ type: "credit_card", balance: 12 }, { type: "credit_card", balance: 733.73 }, { type: "credit_card", balance: 6496.84 },
        { type: "mortgage", balance: 250000 }],
      [12160.94, 1500],
    );
    expect(fig).toEqual({ cash: 20720.88, cards: 7242.57, inEnvelopes: 13660.94, available: -182.63 });
  });
});

describe("filling an envelope", () => {
  it("adds the amount, or tops the envelope up (or down) to it", () => {
    expect(fillAdds("add", 200, 151.64)).toBe(200);
    expect(fillAdds("set", 200, 151.64)).toBe(48.36);
    expect(fillAdds("set", 200, 351.64)).toBe(-151.64);
  });

  it("uses the envelope's budget, else last month, else what reaches an annual goal", () => {
    expect(budgetedAmount(env({ default_amount: 800 }), 500, 0, "2026-12")).toBe(800);
    expect(budgetedAmount(env(), 500, 0, "2026-12")).toBe(500);
    expect(budgetedAmount(env({ period: "annual", goal: 3600 }), 0, 3300, "2026-12")).toBe(300);
    expect(budgetedAmount(env(), 0, 0, "2026-12")).toBe(0);
  });

  it("measures annual envelopes against their goal", () => {
    expect(fillTarget(env({ period: "annual", goal: 3600 }), 300)).toBe(3600);
    expect(fillTarget(env({ goal: 3600 }), 300)).toBe(300);
    expect(fillShare(150, 300)).toBe(0.5);
    expect(fillShare(450, 300)).toBe(1);
    expect(fillShare(5, 0)).toBe(1);
    expect(fillShare(-5, 100)).toBe(0);
  });

  it("reviews what's used and what's still available", () => {
    expect(reviewFill(12383.88, [800, 48.36, 0, -10])).toEqual({ available: 12383.88, used: 838.36, left: 11545.52, filled: 3 });
  });
});
