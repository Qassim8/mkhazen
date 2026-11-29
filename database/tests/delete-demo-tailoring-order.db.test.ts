/**
 * 20261126_01 preview / 20261126_02 apply — حذف طلب تفصيل تجريبي وكل تبعاته نهائيًا،
 * فتعود القاعدة كأن الطلب لم يكن: القيود، المخزون ومتوسط التكلفة، الدفعات، دفعة الخياط، العميل.
 */
import { describe, it, before, after } from "node:test";
import assert from "node:assert/strict";

import type { PGliteInterface } from "@electric-sql/pglite";

import {
  BRANCH_ID,
  M,
  RELEASE_SEQUENCE,
  asRole,
  createLiveDb,
  createProduct,
  fundAccount,
  num,
  releaseTemplate,
  seedBase,
  sql,
  type Users,
} from "./db-harness";

after(releaseTemplate);

type Row = Record<string, unknown>;
const PLACEHOLDER = "ضع-رقم-الطلب-هنا";

describe("delete a demo tailoring order and everything it caused (20261126)", () => {
  let db: PGliteInterface;
  let users: Users;
  let fabric: string;

  before(async () => {
    db = await createLiveDb({ migrations: RELEASE_SEQUENCE });
    users = await seedBase(db);
    fabric = (await createProduct(db, { stock: 50, averageCost: 4 })).variantId;
    await fundAccount(db, "CASH", 1_000_000, "SDG");
  });
  after(() => db.close());

  const svc = <T,>(text: string, params: unknown[] = []) => asRole(db, "service_role", () => db.query<T>(text, params));

  const createOrder = async (name: string, phone: string) =>
    (
      await svc<{ r: { id: string; order_number: string } }>(
        `SELECT public.create_tailoring_order($1, $2, $3, 'CUSTOMER', $4, $5, '[{"label":"الطول","value":150,"unit":"CM"},{"label":"الكم","value":60,"unit":"CM"}]'::jsonb, current_date, current_date + 7,
                $6, 3, 150000, 75000, 25000, 'CASH', NULL, 'جلابية', NULL, NULL) AS r`,
        [BRANCH_ID, users.owner, users.tailor, name, phone, fabric],
      )
    ).rows[0].r;

  /** الطلب كاملًا: عربون، سحب القماش، جاهز، تسليم وتحصيل الباقي، ودفع أجرة الخياط */
  const fullLifecycle = async (name: string, phone: string) => {
    const order = await createOrder(name, phone);
    await svc(`SELECT public.update_tailoring_status($1, $2, $3, 'UNDER_TAILORING')`, [order.id, BRANCH_ID, users.owner]);
    await svc(`SELECT public.update_tailoring_status($1, $2, $3, 'READY_FOR_PICKUP')`, [order.id, BRANCH_ID, users.owner]);
    await svc(`SELECT public.complete_tailoring_pickup($1, $2, $3, 'CASH')`, [order.id, BRANCH_ID, users.owner]);
    await svc(`SELECT public.pay_tailor_payment($1, $2, $3, $4, 25000, 'CASH', NULL, 'SDG')`, [BRANCH_ID, users.owner, users.tailor, order.id]);
    return order;
  };

  const snapshot = async () => {
    const counts = await db.query<Row>(
      `SELECT (SELECT count(*) FROM public.journal_entries) AS journals,
              (SELECT count(*) FROM public.inventory_movements) AS movements,
              (SELECT count(*) FROM public.sales_orders) AS orders,
              (SELECT count(*) FROM public.sales_order_payments) AS payments,
              (SELECT count(*) FROM public.tailor_commission_payments) AS tailor_payments,
              (SELECT count(*) FROM public.customers) AS customers`,
    );
    const balances = await db.query<{ k: string; a: string }>(
      `SELECT account || '|' || currency AS k, round(sum(amt), 2) AS a FROM (
         SELECT debit_account AS account, currency, amount AS amt FROM public.journal_entries
         UNION ALL SELECT credit_account, currency, -amount FROM public.journal_entries
       ) t GROUP BY 1 HAVING round(sum(amt), 2) <> 0 ORDER BY 1`,
    );
    const variant = await db.query<{ s: string; a: string }>(
      `SELECT "stockQuantity" AS s, "averageCost" AS a FROM public.product_variants WHERE id = $1`,
      [fabric],
    );
    return {
      counts: Object.fromEntries(Object.entries(counts.rows[0]).map(([k, v]) => [k, Number(v)])),
      balances: Object.fromEntries(balances.rows.map((row) => [row.k, num(row.a)])),
      stock: num(variant.rows[0].s),
      averageCost: num(variant.rows[0].a),
    };
  };

  const preview = (orderNumber: string) => db.query<Row>(sql(M.deleteDemoTailoringPreview).replace(PLACEHOLDER, orderNumber));

  const apply = async (orderNumber: string) => {
    try {
      await db.exec(sql(M.deleteDemoTailoringApply).replace(PLACEHOLDER, orderNumber));
    } catch (error) {
      await db.exec("ROLLBACK").catch(() => undefined);
      throw error;
    }
  };

  it("after apply the database is exactly as before the demo order (journals, balances, stock, average cost, customer)", async () => {
    // طلب حقيقي سابق يجب ألا يتأثر
    const real = await fullLifecycle("عميل حقيقي", "0911111111");

    const before = await snapshot();
    const demo = await fullLifecycle("عميل تجريبي", "0922222222");
    const during = await snapshot();
    assert.notDeepEqual(during, before, "the demo order changed journals, stock and customers");

    const { rows } = await preview(demo.order_number);
    assert.equal(rows.filter((row) => row.section === "0_BLOCKER").length, 0);
    assert.ok(rows.some((row) => row.section === "1_ORDER" && /سيُحذف: لا طلبات أخرى له/.test(String(row.detail))));
    assert.ok(rows.filter((row) => row.section === "2_JOURNAL").length >= 5);
    assert.ok(rows.some((row) => row.section === "3_STOCK" && num(row.amount) === 3));

    // الأثر المتوقع في preview = الفرق بين قبل وأثناء
    const balanceRows = rows.filter((row) => row.section === "5_BALANCE");
    for (const row of balanceRows) {
      const key = `${row.item}|${row.currency}`;
      const expected = Math.round(((before.balances[key] ?? 0) - (during.balances[key] ?? 0)) * 100) / 100;
      assert.equal(num(row.amount), expected, `preview balance change for ${key}`);
    }

    await apply(demo.order_number);

    assert.deepEqual(await snapshot(), before);

    // الطلب الحقيقي سليم
    const realOrder = await db.query(`SELECT 1 FROM public.sales_orders WHERE id = $1`, [real.id]);
    assert.equal(realOrder.rows.length, 1);
  });

  it("apply refuses an unknown or already deleted order and changes nothing", async () => {
    const before = await snapshot();
    await assert.rejects(apply("TLR-0000-999"), /لم يُعثر على طلب واحد بالرقم/);
    assert.deepEqual(await snapshot(), before);
  });

  it("a customer who has other orders is kept", async () => {
    await createOrder("عميل متكرر", "0933333333");
    const demo = await createOrder("عميل متكرر", "0933333333");
    const customerId = (await db.query<{ c: string }>(`SELECT customer_id AS c FROM public.sales_orders WHERE id = $1`, [demo.id])).rows[0].c;

    await apply(demo.order_number);

    const customer = await db.query(`SELECT 1 FROM public.customers WHERE id = $1`, [customerId]);
    assert.equal(customer.rows.length, 1);
    const gone = await db.query(`SELECT 1 FROM public.sales_orders WHERE id = $1`, [demo.id]);
    assert.equal(gone.rows.length, 0);
  });

  it("refuses when the order's effect reaches outside it (deposit moved to another order) and deletes nothing", async () => {
    const order = await createOrder("عميل نقل عربون", "0944444444");
    const other = await createOrder("عميل آخر", "0955555555");
    await db.query(
      `INSERT INTO public.tailoring_customer_advance_transfers (from_order_id, to_order_id, amount, created_by) VALUES ($1, $2, 1000, $3)`,
      [order.id, other.id, users.owner],
    );

    const before = await snapshot();
    const { rows } = await preview(order.order_number);
    assert.ok(rows.some((row) => row.section === "0_BLOCKER" && /عربون منقول/.test(String(row.item))));
    await assert.rejects(apply(order.order_number), /أثر الطلب يمتد خارجه/);
    assert.deepEqual(await snapshot(), before);
  });
});
