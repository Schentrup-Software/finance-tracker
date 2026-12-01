// Filling envelopes, the way Goodbudget does it: money comes out of "Available" (cash that
// isn't in an envelope yet) or out of a new deposit, and each envelope either gets an amount
// added or is topped up to an amount.

import type { Envelope, FillMode } from "~/backend/types";
import { isAnnual, monthlyToGoal } from "./budget";
import { round2 } from "./money";

/** One month of what moved money in or out of Available (GET /api/finance/available). */
export interface AvailableMonth {
  month: string;
  /** The month has a budget. */
  budget: boolean;
  /** The month came from a history import: fills before it aren't known. */
  imported: boolean;
  /** Someone told the app what was in the bank in this month (budgets.available_start). */
  start?: boolean;
  /** Corrections made by hand so Available matches the bank. */
  adjust: number;
  /** Put into envelopes (allocations). */
  assigned: number;
  /** Income with no envelope. */
  income: number;
  /** Spending with no envelope. */
  unassigned_spent: number;
  /** What monthly envelopes that don't roll over had left: it comes back to Available when the month ends. */
  lapsed: number;
}

export interface Available {
  amount: number;
  /** The first month counted, or null when there's nothing to count from yet. */
  since: string | null;
  /**
   * The count starts from a figure someone gave (the bank, on a first fill, or a Fix). Without
   * one it started from $0, so it's missing whatever was already in the bank, and the app asks
   * for that instead of showing the total.
   */
  counted: boolean;
}

/**
 * Money outside the envelopes. It counts from the first budget after the last imported month
 * (an import doesn't know what was filled, so older months can't be added up), plus `fillMonth`
 * when a fill is about to make that month's budget. `since` is null when there's nothing to
 * count from yet. A month's leftover in monthly envelopes comes back only once it's over.
 */
export function availableNow(rows: AvailableMonth[], thisMonth: string, fillMonth?: string): Available {
  const lastImported = rows.reduce((m, r) => (r.imported && r.month > m ? r.month : m), "");
  const starts = rows.filter((r) => r.budget && !r.imported && r.month > lastImported).map((r) => r.month);
  if (fillMonth && fillMonth > lastImported) starts.push(fillMonth);
  if (!starts.length) return { amount: 0, since: null, counted: false };
  const since = starts.sort()[0];
  let amount = 0;
  let counted = false;
  for (const r of rows) {
    if (r.month < since) continue;
    amount += r.adjust + r.income - r.assigned - r.unassigned_spent + (r.month < thisMonth ? r.lapsed : 0);
    if (r.start || r.adjust !== 0) counted = true;
  }
  return { amount: round2(amount), since, counted };
}

/** What the bank says is outside the envelopes, from the household's accounts. */
export interface BankFigure {
  /** Checking and cash accounts. */
  cash: number;
  /** What's owed on credit cards: money already spent from envelopes but not yet paid. */
  cards: number;
  /** Everything already in envelopes, monthly and annual. */
  inEnvelopes: number;
  available: number;
}

/**
 * Available as the bank sees it: checking and cash, less what the credit cards owe (spending
 * the envelopes already paid for), less what's already sitting in envelopes. Savings and
 * investments aren't counted: they aren't money the envelopes are filled from.
 */
export function bankAvailable(
  assets: { type: string; value: number }[],
  debts: { type: string; balance: number }[],
  envelopeBalances: number[],
): BankFigure {
  const cash = round2(assets.filter((a) => a.type === "checking" || a.type === "cash").reduce((s, a) => s + (a.value || 0), 0));
  const cards = round2(debts.filter((d) => d.type === "credit_card").reduce((s, d) => s + Math.max(0, d.balance || 0), 0));
  const inEnvelopes = round2(envelopeBalances.reduce((s, b) => s + b, 0));
  return { cash, cards, inEnvelopes, available: round2(cash - cards - inEnvelopes) };
}

/** What a line puts in: "add" puts the amount in; "set" makes the balance equal the amount. */
export function fillAdds(mode: FillMode, amount: number, balance: number): number {
  return mode === "set" ? round2(amount - balance) : round2(amount);
}

/**
 * The envelope's usual monthly amount: its budgeted amount, else what went in last month,
 * else (annual envelopes) what reaches the yearly goal by December.
 */
export function budgetedAmount(envelope: Envelope, lastMonth: number, balance: number, month: string): number {
  if (envelope.default_amount > 0) return round2(envelope.default_amount);
  if (lastMonth > 0) return round2(lastMonth);
  if (isAnnual(envelope) && envelope.goal > 0) return monthlyToGoal(envelope.goal, balance, month);
  return 0;
}

/** What a filled envelope's bar measures against: the yearly goal, or the monthly amount. */
export function fillTarget(envelope: Envelope, budgeted: number): number {
  return isAnnual(envelope) && envelope.goal > 0 ? envelope.goal : budgeted;
}

/** 0..1 share of the target the envelope holds after the fill. */
export function fillShare(after: number, target: number): number {
  if (target > 0) return Math.max(0, Math.min(1, after / target));
  return after > 0 ? 1 : 0;
}

export interface FillReview {
  /** Money to fill from: Available, or the new income. */
  available: number;
  used: number;
  left: number;
  /** Envelopes getting money (or having some taken out) in this fill. */
  filled: number;
}

export function reviewFill(available: number, added: number[]): FillReview {
  const used = round2(added.reduce((s, a) => s + a, 0));
  return { available: round2(available), used, left: round2(available - used), filled: added.filter((a) => a !== 0).length };
}
