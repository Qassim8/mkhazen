/* =====================================================================
   20261126_01_delete_demo_tailoring_order_preview.sql — قراءة فقط (لا يكتب شيئًا)

   معاينة الحذف الكامل لطلب تفصيل أُنشئ بالخطأ (عرض توضيحي على الإنتاج) وكل ما ترتب عليه.
   ⚠️ هذا استثناء مقصود من قاعدة "لا تُحذف القيود": بطلب صريح من صاحب النظام، لطلب تجريبي واحد.

   ضع رقم الطلب في سطر _params أدناه (المكان الوحيد)، ثم شغّل. النتيجة جدول واحد (عمود section):
     0_BLOCKER  أسباب تمنع الحذف التلقائي (لو وُجدت فـ apply سيرفض — أرسلها للمراجعة)
     1_ORDER    الطلب والعميل (وهل سيُحذف العميل: فقط لو لا طلبات أخرى له)
     2_JOURNAL  كل قيد سيُحذف (رقمه، المدين/الدائن، المبلغ والعملة والقيمة بالدولار)
     3_STOCK    الأصناف التي سيُعاد مخزونها: الرصيد ومتوسط التكلفة قبل وبعد
     4_ROWS     عدد الصفوف التي ستُحذف من كل جدول
     5_BALANCE  أثر الحذف على كل حساب وعملة (الرصيد سيتغير بهذا المقدار)
   ===================================================================== */

WITH
_params AS (SELECT 'ضع-رقم-الطلب-هنا'::text AS order_number),  -- ← رقم الطلب هنا
_t AS (SELECT o.* FROM public.sales_orders o JOIN _params p ON o.order_number = p.order_number),
_je AS (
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
WHERE x.id IS NOT NULL
),
_mov AS (
SELECT m.* FROM public.inventory_movements m JOIN _t t ON m.sales_order_id = t.id
),
_stock AS (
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
JOIN public.product_variants v ON v.id = s.variant_id
),
_blockers AS (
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
),
_lines AS (
  SELECT j.debit_account AS account, j.currency, -j.amount AS amt, -j.amount_usd AS usd
  FROM public.journal_entries j WHERE j.id IN (SELECT id FROM _je)
  UNION ALL
  SELECT j.credit_account, j.currency, j.amount, j.amount_usd
  FROM public.journal_entries j WHERE j.id IN (SELECT id FROM _je)
)
SELECT '0_BLOCKER'::text AS section, 'لا يوجد طلب بهذا الرقم' AS item, NULL::text AS detail, NULL::numeric AS amount, NULL::text AS currency, NULL::numeric AS amount_usd
WHERE NOT EXISTS (SELECT 1 FROM _t)
UNION ALL
SELECT '0_BLOCKER', reason, NULL, NULL, NULL, NULL FROM _blockers
UNION ALL
SELECT '1_ORDER', t.order_number,
       'نوع: ' || t.order_type || ' — حالة: ' || COALESCE(t.tailoring_status::text, t.status::text)
         || ' — العميل: ' || COALESCE(c.name || ' ' || c.whatsapp_number, 'بدون')
         || CASE WHEN c.id IS NULL THEN ''
                 WHEN EXISTS (SELECT 1 FROM public.sales_orders o WHERE o.customer_id = c.id AND o.id <> t.id)
                   THEN ' (له طلبات أخرى: لن يُحذف)'
                 ELSE ' (سيُحذف: لا طلبات أخرى له)' END,
       t.total_amount, 'SDG', NULL
FROM _t t LEFT JOIN public.customers c ON c.id = t.customer_id
UNION ALL
SELECT '2_JOURNAL', j.entry_number, j.entry_type || ': ' || j.debit_account || ' / ' || j.credit_account, j.amount, j.currency, j.amount_usd
FROM public.journal_entries j WHERE j.id IN (SELECT id FROM _je)
UNION ALL
SELECT '3_STOCK', COALESCE(pt.name, s.variant_id::text),
       'الرصيد ' || s.stock_before || ' ← ' || s.stock_after || ' — متوسط التكلفة ' || s.avg_before || ' ← ' || s.avg_after,
       s.restore_qty, NULL, NULL
FROM _stock s
JOIN public.product_variants v ON v.id = s.variant_id
LEFT JOIN public.product_templates pt ON pt.id = v."templateId"
UNION ALL
SELECT '4_ROWS', r.tbl, NULL, r.n, NULL, NULL
FROM (
  SELECT 'journal_entries' AS tbl, (SELECT count(*) FROM _je)::numeric AS n
  UNION ALL SELECT 'inventory_movements', (SELECT count(*) FROM _mov)
  UNION ALL SELECT 'sales_order_items', (SELECT count(*) FROM public.sales_order_items WHERE sales_order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'sales_order_payments', (SELECT count(*) FROM public.sales_order_payments WHERE sales_order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'tailor_commission_payments', (SELECT count(*) FROM public.tailor_commission_payments WHERE sales_order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'tailoring_customer_advance_refunds', (SELECT count(*) FROM public.tailoring_customer_advance_refunds WHERE sales_order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'tailoring_customer_advance_transfers', (SELECT count(*) FROM public.tailoring_customer_advance_transfers WHERE from_order_id IN (SELECT id FROM _t) OR to_order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'credit_adjustments', (SELECT count(*) FROM public.credit_adjustments WHERE order_id IN (SELECT id FROM _t))
  UNION ALL SELECT 'notifications', (SELECT count(*) FROM public.notifications n, _t t WHERE n.link LIKE '%' || t.id::text || '%' OR n.metadata::text LIKE '%' || t.id::text || '%')
  UNION ALL SELECT 'sales_orders', (SELECT count(*) FROM _t)
  UNION ALL SELECT 'customers', (SELECT count(*) FROM _t t JOIN public.customers c ON c.id = t.customer_id
                                 WHERE NOT EXISTS (SELECT 1 FROM public.sales_orders o WHERE o.customer_id = c.id AND o.id <> t.id))
) r
UNION ALL
SELECT '5_BALANCE', account, 'تغيّر الرصيد بعد الحذف', round(sum(amt), 2), currency, round(sum(usd), 2)
FROM _lines GROUP BY account, currency HAVING round(sum(amt), 2) <> 0
ORDER BY 1, 2;
