import { describe, it } from "node:test";
import assert from "node:assert/strict";

import { computePerformance, sudanMonthRange, sudanYearRange } from "@/app/api/accounting/_lib/ledger";
import { entriesBetween, totalsToEntries, type TotalsRow } from "@/app/api/accounting/_lib/ledger-aggregate";

// مجاميع شهرية كما ترجعها ledger_period_totals (month_key بتوقيت السودان)
const row = (month_key: string, debit: string, credit: string, amount: number): TotalsRow => ({
  debit_account: debit,
  credit_account: credit,
  currency: "USD",
  entry_type: "EXPENSE",
  month_key,
  amount,
  amount_usd: amount,
});

describe("فلتر الشهر مع السنة في المحاسبة", () => {
  const entries = totalsToEntries([
    row("2026-01", "SALES_PLACEHOLDER", "CASH", 0),
    row("2026-03", "CASH", "SALES", 1000),
    row("2026-03", "COGS", "INVENTORY", 400),
    row("2026-03", "UTILITIES", "CASH", 50),
    row("2026-04", "CASH", "SALES", 700),
    row("2026-04", "COGS", "INVENTORY", 300),
    row("2025-03", "CASH", "SALES", 9999),
  ]);

  const perf = (range: { start: string; end: string }) => computePerformance(entriesBetween(entries, range.start, range.end));

  it("حدود الشهر بتوقيت السودان داخل حدود السنة ومتصلة", () => {
    assert.equal(sudanMonthRange(2026, 3).end, sudanMonthRange(2026, 4).start);
    assert.equal(sudanMonthRange(2026, 1).start, sudanYearRange(2026).start);
    assert.equal(sudanMonthRange(2026, 12).end, sudanYearRange(2026).end);
  });

  it("شهر محدد يعرض أرقامه فقط، والسنة كاملة تجمع كل الشهور", () => {
    const march = perf(sudanMonthRange(2026, 3));
    assert.deepEqual([march.revenue, march.cogs, march.expenses, march.netProfit], [1000, 400, 50, 550]);

    const april = perf(sudanMonthRange(2026, 4));
    assert.deepEqual([april.revenue, april.cogs, april.expenses, april.netProfit], [700, 300, 0, 400]);

    const year = perf(sudanYearRange(2026));
    assert.deepEqual([year.revenue, year.cogs, year.expenses, year.netProfit], [1700, 700, 50, 950]);
  });

  it("نفس الشهر في سنة أخرى لا يختلط، وشهر بلا قيود صفر", () => {
    assert.equal(perf(sudanMonthRange(2025, 3)).revenue, 9999);
    assert.equal(perf(sudanMonthRange(2026, 2)).revenue, 0);
  });
});

describe("صافي الربح = الإيرادات − إجمالي التكاليف − المصروفات", () => {
  const e = (debit: string, credit: string, value: number) => ({
    amount: value,
    amount_usd: value,
    currency: "USD" as const,
    debit_account: debit,
    credit_account: credit,
    entry_type: "OTHER",
    created_at: "2026-06-15T10:00:00Z",
  });

  it("المعادلة تتحقق حتى مع فروق عملة محققة وقيود عكسية وإيراد آخر ومرتجعات", () => {
    const perf = computePerformance([
      e("CASH", "SALES", 1000),
      e("SALES", "CASH", 100), // مرتجع بيع
      e("CASH", "OTHER_INCOME", 40),
      e("COGS", "INVENTORY", 500),
      e("INVENTORY", "COGS", 50), // عكس تكلفة
      e("UTILITIES", "CASH", 80),
      e("CASH", "UTILITIES", 30), // عكس تصحيحي
      e("CURRENCY_EXCHANGE", "CASH", 25), // خسارة صرف
      e("CASH", "CURRENCY_EXCHANGE", 5),
    ]);

    assert.equal(perf.revenue, 940);
    assert.equal(perf.cogs, 450);
    assert.equal(perf.expenses, 50);
    assert.equal(perf.realizedFx, -20);
    assert.equal(perf.netProfit, perf.revenue - perf.cogs - perf.expenses);
    assert.equal(perf.netProfit, 440);
  });
});
