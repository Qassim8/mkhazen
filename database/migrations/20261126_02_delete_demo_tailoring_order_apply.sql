/* =====================================================================
   20261126_02_delete_demo_tailoring_order_apply.sql — حذف طلب تفصيل تجريبي وكل تبعاته نهائيًا

   ⚠️ يحذف قيودًا وحركات مخزون نهائيًا (استثناء مقصود من قاعدة "لا تُحذف القيود"، بطلب صريح
   من صاحب النظام، لطلب تجريبي واحد أُنشئ بالخطأ على الإنتاج). لا يُستخدم لأي طلب حقيقي.

   قبل التشغيل:
     1) نسخة احتياطية كاملة للقاعدة.
     2) شغّل 20261126_01_..._preview.sql بنفس رقم الطلب وراجع النتيجة (لا يوجد 0_BLOCKER).
     3) ضع رقم الطلب في سطر _params أدناه (المكان الوحيد).

   ما يفعله (كله في معاملة واحدة، أي خطأ يلغي الكل):
     • يُرجع مخزون الأصناف (القماش المسحوب يعود، وما أُنتج للمخزون يُطرح) ويعيد متوسط التكلفة بالوزن.
     • يحذف: إشعارات الطلب، تعديلات الذمة، استرداد/نقل العربون، دفعات الخياط للطلب، حركات المخزون،
       دفعات الطلب وأصنافه، الطلب نفسه، ثم كل قيوده (العربون، القماش، الأجرة، الإيراد، التكلفة،
       فروق الصرف، دفعات العميل والخياط).
     • يحذف العميل فقط لو لم يبقَ له أي طلب آخر.
   يرفض لو: الطلب غير موجود (أو حُذف سابقًا)، أو ليس طلب تفصيل، أو أثره يمتد خارجه (0_BLOCKER).
   ===================================================================== */

BEGIN;

CREATE TEMP TABLE _params ON COMMIT DROP AS SELECT 'ضع-رقم-الطلب-هنا'::text AS order_number;  -- ← رقم الطلب هنا

CREATE TEMP TABLE _t ON COMMIT DROP AS
SELECT o.* FROM public.sales_orders o JOIN _params p ON o.order_number = p.order_number;

DO $guard$
BEGIN
  IF (SELECT count(*) FROM _t) <> 1 THEN
    RAISE EXCEPTION 'لم يُعثر على طلب واحد بالرقم % (الرقم غير صحيح أو حُذف سابقًا). لم يُحذف شيء.', (SELECT order_number FROM _params);
  END IF;
END
$guard$;

CREATE TEMP TABLE _je ON COMMIT DROP AS
SELECT DISTINCT x.id
FROM (
  SELECT j.id FROM public.journal_entries j JOIN _t t ON j.sales_order_id = t.id
  UNION ALL
  SELECT unnest(ARRAY[
    t.sales_journal_entry_id, t.cogs_journal_entry_id, t.tailoring_cogs_journal_entry_id,
    t.production_material_journal_entry_id, t.production_labor_journal_entry_id, t.production_inventory_journal_entry_id,
    t.tailoring_material_journal_entry_id, t.tailoring_labor_journal_entry_id,
    t.customer_advance_journal_entry_id, t.customer_advance_recognition_journal_entry_id
  ]) FROM _t t
  UNION ALL
  SELECT p.journal_entry_id FROM public.sales_order_payments p JOIN _t t ON p.sales_order_id = t.id
  UNION ALL
  SELECT c.journal_entry_id FROM public.tailor_commission_payments c JOIN _t t ON c.sales_order_id = t.id
  UNION ALL
  SELECT r.journal_entry_id FROM public.tailoring_customer_advance_refunds r JOIN _t t ON r.sales_order_id = t.id
) x
WHERE x.id IS NOT NULL;

CREATE TEMP TABLE _mov ON COMMIT DROP AS
SELECT m.* FROM public.inventory_movements m JOIN _t t ON m.sales_order_id = t.id;

CREATE TEMP TABLE _stock ON COMMIT DROP AS
SELECT s.variant_id, s.restore_qty, v."stockQuantity" AS stock_before, v."averageCost" AS avg_before,
       round(v."stockQuantity" + s.restore_qty, 2) AS stock_after,
       CASE
         WHEN s.returned_qty > 0 AND v."stockQuantity" > 0
           THEN round((v."stockQuantity" * v."averageCost" + s.returned_value) / (v."stockQuantity" + s.returned_qty), 2)
         WHEN s.returned_qty > 0
           THEN round(s.returned_value / s.returned_qty, 2)
         ELSE v."averageCost"
       END AS avg_after
FROM (
  SELECT m.variant_id,
         sum(CASE WHEN m.movement_type IN ('PURCHASE', 'SALE_RETURN', 'ADJUSTMENT_IN', 'PRODUCTION_RECEIPT', 'OPENING_STOCK') THEN -m.quantity ELSE m.quantity END) AS restore_qty,
         sum(CASE WHEN m.movement_type IN ('PURCHASE', 'SALE_RETURN', 'ADJUSTMENT_IN', 'PRODUCTION_RECEIPT', 'OPENING_STOCK') THEN 0 ELSE m.quantity END)          AS returned_qty,
         sum(CASE WHEN m.movement_type IN ('PURCHASE', 'SALE_RETURN', 'ADJUSTMENT_IN', 'PRODUCTION_RECEIPT', 'OPENING_STOCK') THEN 0
                  ELSE m.quantity * COALESCE(m.unit_cost_usd, m.unit_cost) END)           AS returned_value
  FROM _mov m
  GROUP BY m.variant_id
) s
JOIN public.product_variants v ON v.id = s.variant_id;

DO $blockers$
DECLARE
  v_reasons text;
BEGIN
  SELECT string_agg(reason, ' | ') INTO v_reasons FROM (
SELECT 'الطلب ليس طلب تفصيل (' || t.order_type || ')' AS reason FROM _t t WHERE t.order_type <> 'TAILORING'
UNION ALL
SELECT 'عربون منقول من/إلى طلب آخر'
FROM public.tailoring_customer_advance_transfers x JOIN _t t
  ON (x.from_order_id = t.id AND x.to_order_id <> t.id) OR (x.to_order_id = t.id AND x.from_order_id <> t.id)
UNION ALL
SELECT 'قيد مرتبط بمستحق على المحل: ' || j.entry_number
FROM public.payables p JOIN public.journal_entries j ON j.id IN (p.recognition_entry_id, p.fx_entry_id)
WHERE j.id IN (SELECT id FROM _je)
UNION ALL
SELECT 'قيد مرتبط بدفعة مستحق: ' || j.entry_number
FROM public.payable_payments p JOIN public.journal_entries j ON j.id = p.journal_entry_id
WHERE j.id IN (SELECT id FROM _je)
UNION ALL
SELECT 'قيد مرتبط بحركة سلفة خياط'
FROM public.tailor_advance_movements a
WHERE a.fx_entry_id IN (SELECT id FROM _je) OR a.journal_entry_ids && ARRAY(SELECT id FROM _je)
UNION ALL
SELECT 'خصم من سلفة الخياط بنفس مرجع دفعة لهذا الطلب: ' || a.reference
FROM public.tailor_advance_movements a
WHERE a.reference IN (SELECT j.reference FROM public.journal_entries j WHERE j.id IN (SELECT id FROM _je) AND j.reference IS NOT NULL)
UNION ALL
SELECT 'قيد مرتبط بدفعة موظف'
FROM public.employee_payments e
WHERE e.journal_entry_id IN (SELECT id FROM _je) OR e.deduction_entry_id IN (SELECT id FROM _je) OR e.fx_entry_id IN (SELECT id FROM _je)
UNION ALL
SELECT 'قيد تصحيح يشير لقيد من الطلب: ' || c.entry_number
FROM public.journal_entries c
WHERE c.correction_of_id IN (SELECT id FROM _je) AND c.id NOT IN (SELECT id FROM _je)
UNION ALL
SELECT 'قيد يحمل رقم الطلب وغير مربوط به: ' || j.entry_number
FROM public.journal_entries j CROSS JOIN _t t
WHERE j.id NOT IN (SELECT id FROM _je)
  AND (j.reference = t.order_number
       OR j.description ~ ('(^|[^[:alnum:]])' || regexp_replace(t.order_number, '([^[:alnum:]])', '\\\1', 'g') || '($|[^[:alnum:]])'))
UNION ALL
SELECT 'حركة مخزون تحمل رقم الطلب وغير مربوطة به'
FROM public.inventory_movements m CROSS JOIN _t t
WHERE m.reference = t.order_number AND m.sales_order_id IS DISTINCT FROM t.id
UNION ALL
SELECT 'المخزون سيصبح سالبًا للصنف ' || s.variant_id::text || ' (' || s.stock_after || ')'
FROM _stock s WHERE s.stock_after < 0
  ) b;

  IF v_reasons IS NOT NULL THEN
    RAISE EXCEPTION 'لا يمكن الحذف التلقائي لأن أثر الطلب يمتد خارجه: %. لم يُحذف شيء.', v_reasons;
  END IF;
END
$blockers$;

-- 1) المخزون ومتوسط التكلفة
UPDATE public.product_variants v
SET "stockQuantity" = s.stock_after,
    "averageCost"   = s.avg_after,
    "updatedAt"     = now()
FROM _stock s
WHERE v.id = s.variant_id;

-- 2) كل ما يتبع الطلب (الأبناء قبل الطلب، ثم القيود، ثم العميل)
DELETE FROM public.notifications n
USING _t t
WHERE n.link LIKE '%' || t.id::text || '%' OR n.metadata::text LIKE '%' || t.id::text || '%';

DELETE FROM public.credit_adjustments WHERE order_id IN (SELECT id FROM _t);
DELETE FROM public.tailoring_customer_advance_refunds WHERE sales_order_id IN (SELECT id FROM _t);
DELETE FROM public.tailoring_customer_advance_transfers
WHERE from_order_id IN (SELECT id FROM _t) OR to_order_id IN (SELECT id FROM _t);
DELETE FROM public.tailor_commission_payments WHERE sales_order_id IN (SELECT id FROM _t);
DELETE FROM public.inventory_movements WHERE id IN (SELECT id FROM _mov);
DELETE FROM public.sales_order_payments WHERE sales_order_id IN (SELECT id FROM _t);
DELETE FROM public.sales_order_items WHERE sales_order_id IN (SELECT id FROM _t);
DELETE FROM public.sales_orders WHERE id IN (SELECT id FROM _t);

DELETE FROM public.journal_entries WHERE id IN (SELECT id FROM _je);

DELETE FROM public.customers c
USING _t t
WHERE c.id = t.customer_id
  AND NOT EXISTS (SELECT 1 FROM public.sales_orders o WHERE o.customer_id = c.id);

-- 3) تحقق: لا شيء متبقٍ مرتبط بالطلب
DO $verify$
BEGIN
  IF EXISTS (SELECT 1 FROM public.sales_orders WHERE id IN (SELECT id FROM _t))
     OR EXISTS (SELECT 1 FROM public.journal_entries WHERE id IN (SELECT id FROM _je))
     OR EXISTS (SELECT 1 FROM public.journal_entries WHERE sales_order_id IN (SELECT id FROM _t))
     OR EXISTS (SELECT 1 FROM public.inventory_movements WHERE sales_order_id IN (SELECT id FROM _t))
     OR EXISTS (SELECT 1 FROM public.tailor_commission_payments WHERE sales_order_id IN (SELECT id FROM _t)) THEN
    RAISE EXCEPTION 'فشل التحقق: بقي أثر للطلب بعد الحذف. أُلغي كل شيء.';
  END IF;
END
$verify$;

COMMIT;
