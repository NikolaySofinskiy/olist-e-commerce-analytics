-- ============================================================
-- Аналитические запросы для проекта
-- База: PostgreSQL
-- ============================================================

-- ============================================================
-- 1. GMV, количество заказов, средний чек
-- ============================================================

WITH order_payments_total AS (
    -- Шаг 1: полная сумма оплаты по каждому заказу
    SELECT 
        order_id,
        SUM(payment_value::DECIMAL) AS order_total_value
    FROM 
        order_payments
    GROUP BY 
        order_id
),
orders_with_date AS (
    -- Шаг 2: присоединяем дату покупки и оставляем только реальные заказы
    SELECT 
        o.order_id,
        o.order_purchase_timestamp,
        TO_CHAR(o.order_purchase_timestamp::TIMESTAMP, 'YYYY-MM') AS order_month,
        p.order_total_value
    FROM 
        orders AS o
    LEFT JOIN 
        order_payments_total AS p ON o.order_id = p.order_id
    WHERE 
        o.order_status NOT IN ('canceled', 'unavailable')  -- убираем отмены
)
-- Шаг 3: помесячная агрегация
SELECT 
    order_month,
    ROUND(SUM(order_total_value), 2) AS gmv,
    COUNT(DISTINCT order_id) AS orders_count,
    ROUND(SUM(order_total_value) / COUNT(DISTINCT order_id), 2) AS avg_order_value
FROM 
    orders_with_date
GROUP BY 
    order_month
ORDER BY 
    order_month;

-- ============================================================
-- 2. Cancel rate
-- ============================================================

SELECT TO_CHAR(order_purchase_timestamp::TIMESTAMP, 'YYYY-MM') AS month,
       ROUND(COUNT(DISTINCT order_id) FILTER (WHERE order_status = 'canceled')::DECIMAL /
       COUNT(DISTINCT order_id) * 100, 2) AS cancel_rate
FROM orders
GROUP BY month;

-- ============================================================
-- 3. Payment types
-- ============================================================

SELECT payment_type,
       COUNT(*) AS count
FROM order_payments
GROUP BY payment_type;

-- ============================================================
-- 4. Средний чек у заказов с рассрочкой и без
-- ============================================================

WITH order_payments_agg AS (
    -- Шаг 1: Собираем все платежи по одному заказу
    SELECT 
        order_id,
        SUM(payment_value::DECIMAL) AS order_total_value,
        -- Если хотя бы одна часть оплачена в рассрочку (>1 платежа), считаем заказ "с рассрочкой"
        MAX(payment_installments::DECIMAL) AS max_installments
    FROM 
        order_payments
    GROUP BY 
        order_id
)
-- Шаг 2: Считаем средний чек по двум группам
SELECT 
    CASE 
        WHEN max_installments > 1 THEN 'С рассрочкой'
        ELSE 'Без рассрочки'
    END AS installment_group,
    COUNT(order_id) AS orders_count,
    ROUND(AVG(order_total_value), 2) AS avg_order_value
FROM 
    order_payments_agg
GROUP BY 
    installment_group;

-- ============================================================
-- 5. Retention
-- ============================================================

WITH user_orders AS (
    -- Шаг 1: все заказы с привязкой к реальному покупателю и датой
    SELECT 
        c.customer_unique_id AS user_id,
        DATE_TRUNC('month', o.order_purchase_timestamp::TIMESTAMP)::DATE AS order_month,
        o.order_purchase_timestamp
    FROM 
        orders AS o
    LEFT JOIN 
        customers AS c ON o.customer_id = c.customer_id
    WHERE 
        o.order_status NOT IN ('canceled', 'unavailable')
),
first_order AS (
    -- Шаг 2: месяц первого заказа = когорта
    SELECT 
        user_id,
        MIN(order_month) AS cohort_month
    FROM 
        user_orders
    GROUP BY 
        user_id
),
cohort_activity AS (
    -- Шаг 3: для каждого заказа считаем номер месяца от когорты (0 = месяц первого заказа)
    SELECT 
        f.cohort_month,
        u.user_id,
        u.order_month,
        -- разница в месяцах между текущим заказом и когортой
        (EXTRACT(YEAR FROM u.order_month) - EXTRACT(YEAR FROM f.cohort_month)) * 12
        + (EXTRACT(MONTH FROM u.order_month) - EXTRACT(MONTH FROM f.cohort_month)) AS month_number
    FROM 
        user_orders AS u
    LEFT JOIN 
        first_order AS f ON u.user_id = f.user_id
),
cohort_size AS (
    -- Шаг 4: размер когорты (сколько уникальных юзеров в месяце 0)
    SELECT 
        cohort_month,
        COUNT(DISTINCT user_id) AS cohort_users
    FROM 
        cohort_activity
    WHERE 
        month_number = 0
    GROUP BY 
        cohort_month
),
monthly_active AS (
    -- Шаг 5: сколько уникальных юзеров из когорты вернулись в месяц N
    SELECT 
        cohort_month,
        month_number,
        COUNT(DISTINCT user_id) AS active_users
    FROM 
        cohort_activity
    GROUP BY 
        cohort_month, month_number
),
-- Шаг 6: retention = активные в месяц N / размер когорты
retention_table AS (
SELECT 
    TO_CHAR(m.cohort_month, 'YYYY-MM') AS cohort_month,
    m.month_number,
    s.cohort_users,
    m.active_users,
    ROUND(m.active_users::decimal / s.cohort_users, 4) AS retention
FROM 
    monthly_active AS m
LEFT JOIN 
    cohort_size AS s ON m.cohort_month = s.cohort_month
ORDER BY 
    m.cohort_month ASC, m.month_number ASC)
-- Шаг 7. Посмотрим на три когорты
SELECT *
FROM retention_table
WHERE cohort_month IN ('2017-09', '2017-10', '2017-11')
ORDER BY cohort_month ASC,
         month_number ASC;

-- ============================================================
-- 6. Повторные покупки
-- ============================================================

WITH customer_orders AS (
    SELECT
        c.customer_unique_id,
        COUNT(DISTINCT o.order_id) AS orders_count
    FROM orders o
    JOIN customers c ON c.customer_id = o.customer_id
    WHERE o.order_status NOT IN ('canceled', 'unavailable')
    GROUP BY c.customer_unique_id
)
SELECT
    COUNT(*) AS total_customers,
    COUNT(*) FILTER (WHERE orders_count >= 2) AS repeat_customers,
    COUNT(*) FILTER (WHERE orders_count = 1) AS one_time_customers,
    ROUND(
        COUNT(*) FILTER (WHERE orders_count >= 2)::decimal
        / NULLIF(COUNT(*), 0) * 100, 2
    ) AS repeat_rate_pct
FROM customer_orders;

-- ============================================================
-- 7. Этапы заказа
-- ============================================================

WITH parsed AS (
    -- Шаг 1: текст -> timestamp, пустые строки -> NULL
    SELECT
        NULLIF(order_purchase_timestamp, '')::timestamp       AS purchase_ts,
        NULLIF(order_approved_at, '')::timestamp              AS approved_ts,
        NULLIF(order_delivered_carrier_date, '')::timestamp   AS carrier_ts,
        NULLIF(order_delivered_customer_date, '')::timestamp  AS customer_ts
    FROM orders
),
valid_orders AS (
    -- Шаг 2: только заказы, где все 4 даты заполнены
    SELECT purchase_ts, approved_ts, carrier_ts, customer_ts
    FROM parsed
    WHERE purchase_ts IS NOT NULL
      AND approved_ts IS NOT NULL
      AND carrier_ts  IS NOT NULL
      AND customer_ts IS NOT NULL
),
stages AS (
    -- Шаг 3: длительность каждого этапа в секундах
    SELECT
        EXTRACT(EPOCH FROM (approved_ts - purchase_ts)) AS purchase_to_approval_sec,
        EXTRACT(EPOCH FROM (carrier_ts  - approved_ts)) AS approval_to_carrier_sec,
        EXTRACT(EPOCH FROM (customer_ts - carrier_ts))  AS carrier_to_customer_sec
    FROM valid_orders
),
stage_stats AS (
    -- Шаг 4: среднее и медиана по каждому этапу + номер этапа для порядка
    SELECT
        1 AS stage_order,
        'order_purchase_timestamp -> order_approved_at' AS stage,
        AVG(purchase_to_approval_sec)::numeric AS avg_sec,
        PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY purchase_to_approval_sec)::numeric AS median_sec
    FROM stages
    UNION ALL
    SELECT
        2,
        'order_approved_at -> order_delivered_carrier_date',
        AVG(approval_to_carrier_sec)::numeric,
        PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY approval_to_carrier_sec)::numeric
    FROM stages
    UNION ALL
    SELECT
        3,
        'order_delivered_carrier_date -> order_delivered_customer_date',
        AVG(carrier_to_customer_sec)::numeric,
        PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY carrier_to_customer_sec)::numeric
    FROM stages
)
-- Шаг 5: секунды -> дни, округление, флаг узкого места, сортировка по этапам
SELECT
    stage,
    ROUND(avg_sec / 86400.0, 2)    AS avg_days,
    ROUND(median_sec / 86400.0, 2) AS median_days,
    CASE
        WHEN avg_sec = MAX(avg_sec) OVER () THEN 'BOTTLENECK'
        ELSE ''
    END AS flag
FROM stage_stats
ORDER BY stage_order;

-- ============================================================
-- 8. Конверсия заказа оформлен → доставлен
-- ============================================================

WITH parsed AS (
    -- Приводим текст к timestamp, пустые строки -> NULL
    SELECT
        NULLIF(order_purchase_timestamp, '')::timestamp AS purchase_ts,
        order_status
    FROM orders
),
counts AS (
    SELECT
        -- Знаменатель: все оформленные заказы
        COUNT(*) FILTER (WHERE purchase_ts IS NOT NULL) AS total_orders,
        -- Числитель: из оформленных — со статусом delivered
        COUNT(*) FILTER (
            WHERE purchase_ts IS NOT NULL
              AND order_status = 'delivered'
        ) AS delivered_orders
    FROM parsed
)
SELECT
    total_orders,
    delivered_orders,
    ROUND(
        delivered_orders::numeric / NULLIF(total_orders, 0) * 100,
        2
    ) AS conversion_percent
FROM counts;

-- ============================================================
-- 9. Выручка по группам селлеров
-- ============================================================

WITH seller_revenue AS (
    -- Шаг 1: выручка по каждому селлеру
    SELECT
        oi.seller_id,
        SUM(oi.price::DECIMAL) AS seller_revenue
    FROM order_items AS oi
    JOIN orders AS o ON oi.order_id = o.order_id
    WHERE o.order_status NOT IN ('canceled', 'unavailable')
    GROUP BY oi.seller_id
),
seller_quintiles AS (
    -- Шаг 2: разбиваем на 5 групп по 20%
    SELECT
        seller_id,
        seller_revenue,
        NTILE(5) OVER (ORDER BY seller_revenue DESC) AS quintile
    FROM seller_revenue
)
-- Шаг 3: агрегируем по группам
SELECT
    quintile,
    CASE quintile
        WHEN 1 THEN '1. Топ-20% (крупнейшие)'
        WHEN 2 THEN '2. 20–40%'
        WHEN 3 THEN '3. 40–60%'
        WHEN 4 THEN '4. 60–80%'
        WHEN 5 THEN '5. 80–100% (мельчайшие)'
    END AS seller_group,
    COUNT(*) AS sellers_count,
    ROUND(SUM(seller_revenue), 2) AS group_revenue,
    ROUND(SUM(seller_revenue) / SUM(SUM(seller_revenue)) OVER () * 100, 2) AS revenue_share_pct
FROM seller_quintiles
GROUP BY quintile
ORDER BY quintile;

-- ============================================================
-- 10. Выручка по штатам
-- ============================================================

WITH order_revenue AS (
    -- Суммируем все платежи по каждому заказу (один заказ = одна итоговая сумма)
    SELECT
        order_id,
        SUM(payment_value::NUMERIC) AS order_value
    FROM order_payments
    GROUP BY order_id
),
revenue_by_state AS (
    SELECT
        c.customer_state,
        SUM(r.order_value) AS revenue
    FROM order_revenue r
    JOIN orders o    ON o.order_id = r.order_id
    JOIN customers c ON c.customer_id = o.customer_id
    WHERE o.order_status = 'delivered'
    GROUP BY c.customer_state
),
total AS (
    SELECT SUM(revenue) AS total_revenue
    FROM revenue_by_state
)
SELECT
    r.customer_state,
    ROUND(r.revenue, 2) AS revenue,
    ROUND(r.revenue::numeric / t.total_revenue * 100, 2) AS share_percent,
    ROUND(
        SUM(r.revenue) OVER (ORDER BY r.revenue DESC)::numeric
        / t.total_revenue * 100,
        2
    ) AS cumulative_share_percent
FROM revenue_by_state r
CROSS JOIN total t
ORDER BY r.revenue DESC;


