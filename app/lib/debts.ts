import type { Debt, DebtType } from "~/backend/types";
import { round2 } from "./money";

export const DEBT_LABELS: Record<DebtType, string> = {
  credit_card: "Credit card",
  auto: "Car loan",
  student: "Student loan",
  medical: "Medical",
  personal: "Personal loan",
  mortgage: "Mortgage",
  heloc: "HELOC",
  "401k_loan": "401(k) loan",
  other: "Other",
};

export const DEBT_EMOJI: Record<DebtType, string> = {
  credit_card: "💳",
  auto: "🚗",
  student: "🎓",
  medical: "🩺",
  personal: "🤝",
  mortgage: "🏡",
  heloc: "🔑",
  "401k_loan": "🌳",
  other: "📄",
};

export function isMortgage(d: Pick<Debt, "type">): boolean {
  return d.type === "mortgage" || d.type === "heloc";
}

/** 401(k) loans are repaid by payroll deduction, before the paycheck hits the bank. */
export function isPayrollLoan(d: Pick<Debt, "type">): boolean {
  return d.type === "401k_loan";
}

/**
 * A credit card with no monthly payment is paid in full every month: it works like a debit
 * card for the budget (the envelopes already paid for the spending), not like a loan with a
 * payoff date. Giving a card a monthly payment treats it as a balance being paid down.
 */
export function isPaidMonthly(d: Pick<Debt, "type" | "minimum_payment">): boolean {
  return d.type === "credit_card" && !(d.minimum_payment > 0);
}

/**
 * Months until one loan is paid off at a fixed monthly payment, with interest
 * compounding monthly. 0 if already paid; null if the payment never covers the
 * interest (or there is no payment).
 */
export function payoffMonths(balance: number, aprPercent: number, monthlyPayment: number, maxMonths = 1200): number | null {
  if (balance <= 0) return 0;
  if (!monthlyPayment || monthlyPayment <= 0) return null;
  const r = (aprPercent || 0) / 100 / 12;
  if (r > 0 && monthlyPayment <= balance * r) return null;
  let b = balance;
  for (let m = 1; m <= maxMonths; m++) {
    b = b * (1 + r) - monthlyPayment;
    if (b <= 0.005) return m;
  }
  return null;
}

/** Interest still to pay on a loan at its monthly payment. */
export function interestLeft(balance: number, aprPercent: number, monthlyPayment: number): number | null {
  const months = payoffMonths(balance, aprPercent, monthlyPayment);
  if (months === null) return null;
  const r = (aprPercent || 0) / 100 / 12;
  let b = balance, interest = 0;
  for (let m = 0; m < months; m++) {
    const i = b * r;
    interest += i;
    b = Math.max(0, b + i - monthlyPayment);
  }
  return round2(interest);
}

/** Share of the original balance already paid, 0..1. */
export function paidShare(d: Pick<Debt, "balance" | "original_balance">): number {
  const start = Math.max(d.original_balance || 0, d.balance);
  if (start <= 0) return d.balance <= 0 ? 1 : 0;
  return Math.max(0, Math.min(1, 1 - d.balance / start));
}

export function addMonthsLabel(months: number, from: Date = new Date()): string {
  const d = new Date(from.getFullYear(), from.getMonth() + months, 1);
  return d.toLocaleDateString(undefined, { month: "long", year: "numeric" });
}

/**
 * Estimated interest paid on an amortizing loan in a calendar year: the interest
 * part of the monthly payments made from January to December, as a lender's
 * Form 1098 would report it. Works from today's balance: payments already made
 * are walked back to January, the rest of the year is projected forward.
 *
 * `monthlyPayment` is principal and interest only (no escrow). Months whose
 * walked-back balance is above `originalBalance` were before the loan began, so
 * they add nothing. Returns null when the rate or payment is missing, or the
 * payment doesn't cover the interest.
 */
export function yearInterestEstimate(
  balance: number, aprPercent: number, monthlyPayment: number, year: number,
  { dueDay = 1, originalBalance = 0, today = new Date() }: { dueDay?: number; originalBalance?: number; today?: Date } = {},
): number | null {
  const r = (aprPercent || 0) / 100 / 12;
  if (r <= 0 || !monthlyPayment || monthlyPayment <= 0) return null;
  if (balance <= 0) return 0;
  if (monthlyPayment <= balance * r) return null;

  // Payments made since January 1 of `year`, up to today (negative: the year is still ahead).
  const paidThisYear = today.getMonth() + (today.getDate() >= Math.min(Math.max(dueDay || 1, 1), 28) ? 1 : 0);
  const made = (today.getFullYear() - year) * 12 + paidThisYear;

  // The balance before the year's first payment.
  let b = balance;
  for (let m = 0; m < made; m++) b = (b + monthlyPayment) / (1 + r);
  for (let m = 0; m < -made && b > 0; m++) b = Math.max(0, b * (1 + r) - monthlyPayment);

  let interest = 0;
  const start = originalBalance > balance ? originalBalance + 0.01 : Infinity;
  for (let m = 0; m < 12 && b > 0.005; m++) {
    const i = b * r;
    if (b <= start) interest += i;
    b = Math.max(0, b + i - monthlyPayment);
  }
  return round2(interest);
}
