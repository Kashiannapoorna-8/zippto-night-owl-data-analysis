-- Zippto Night Owl: Night Delivery Business & Profitability Analysis
-- SQL analysis queries for the India AI Open Round 2 project.
--
-- Dialect: DuckDB SQL
-- Expected source files:
--   orders.csv, customers.csv, stores.csv,
--   experiment_assignment.csv, cost_rider_by_hour.csv
--
-- Run from the directory containing the CSV files, or update the paths below.
-- The script creates cleaned analysis tables and answers the 12 business questions.

-- ============================================================
-- 1. Load source data
-- ============================================================

CREATE OR REPLACE TABLE raw_orders AS
SELECT *
FROM read_csv_auto('orders.csv', header = true);

CREATE OR REPLACE TABLE stores AS
SELECT *
FROM read_csv_auto('stores.csv', header = true);

CREATE OR REPLACE TABLE experiment_assignment AS
SELECT *
FROM read_csv_auto('experiment_assignment.csv', header = true);

CREATE OR REPLACE TABLE rider_costs AS
SELECT *
FROM read_csv_auto('cost_rider_by_hour.csv', header = true);

-- ============================================================
-- 2. Clean orders
--    - Remove exact duplicate rows
--    - Keep one record per order_id (refund rows have -R suffix)
--    - Exclude test orders
--    - Standardize city spellings
--    - Convert UTC timestamps to IST; naive timestamps are treated as IST
-- ============================================================

CREATE OR REPLACE TABLE orders_deduplicated AS
SELECT DISTINCT *
FROM raw_orders;

CREATE OR REPLACE TABLE orders_one_row_per_id AS
SELECT * EXCLUDE (row_num)
FROM (
    SELECT *,
           ROW_NUMBER() OVER (
               PARTITION BY order_id
               ORDER BY created_at
           ) AS row_num
    FROM orders_deduplicated
)
WHERE row_num = 1;

CREATE OR REPLACE TABLE clean_orders AS
WITH non_test AS (
    SELECT *
    FROM orders_one_row_per_id
    WHERE COALESCE(is_test, false) = false
),
standardized AS (
    SELECT
        *,
        CASE
            WHEN LOWER(TRIM(city)) IN ('bangalore', 'bengaluru', 'blr') THEN 'Bengaluru'
            WHEN LOWER(TRIM(city)) IN ('mumbai', 'bombay') THEN 'Mumbai'
            WHEN LOWER(TRIM(city)) IN ('gurgaon', 'gurugram') THEN 'Gurugram'
            WHEN LOWER(TRIM(city)) IN ('hyderabad', 'hyd') THEN 'Hyderabad'
            ELSE TRIM(city)
        END AS city_clean,
        CASE
            WHEN RIGHT(CAST(created_at AS VARCHAR), 1) = 'Z'
                THEN CAST(CAST(created_at AS TIMESTAMPTZ) AT TIME ZONE 'Asia/Kolkata' AS TIMESTAMP)
            ELSE CAST(created_at AS TIMESTAMP)
        END AS created_at_ist
    FROM non_test
)
SELECT
    * EXCLUDE (city),
    city_clean AS city,
    EXTRACT(HOUR FROM created_at_ist)::INTEGER AS order_hour,
    CASE
        WHEN EXTRACT(HOUR FROM created_at_ist) >= 0
         AND EXTRACT(HOUR FROM created_at_ist) < 4 THEN 'Night'
        ELSE 'Day'
    END AS time_category,
    created_at_ist >= TIMESTAMP '2026-09-28 00:00:00' AS since_launch
FROM standardized;

CREATE OR REPLACE TABLE delivered_orders AS
SELECT *
FROM clean_orders
WHERE status = 'DELIVERED';

CREATE OR REPLACE TABLE refund_orders AS
SELECT
    *,
    REGEXP_REPLACE(order_id, '-R$', '') AS original_order_id
FROM clean_orders
WHERE status = 'REFUNDED';

CREATE OR REPLACE TABLE refunds_linked AS
SELECT
    r.*,
    o.city AS original_city,
    o.created_at_ist AS original_order_date,
    o.time_category AS original_time_category
FROM refund_orders r
LEFT JOIN clean_orders o
    ON r.original_order_id = o.order_id;

-- ============================================================
-- 3. Question 1: Cleaned delivered order count across all 16 weeks
-- ============================================================

SELECT COUNT(*) AS cleaned_delivered_orders
FROM delivered_orders;

-- ============================================================
-- 4. Question 2: Net GMV by city since launch
--    Refund rows are attributed to the original order's city/date.
-- ============================================================

WITH delivered AS (
    SELECT city, SUM(gmv) AS delivered_gmv
    FROM delivered_orders
    WHERE since_launch
    GROUP BY city
),
refunds AS (
    SELECT original_city AS city, SUM(gmv) AS refund_gmv
    FROM refunds_linked
    WHERE original_order_date >= TIMESTAMP '2026-09-28 00:00:00'
    GROUP BY original_city
)
SELECT
    d.city,
    d.delivered_gmv,
    COALESCE(r.refund_gmv, 0) AS refund_gmv,
    d.delivered_gmv + COALESCE(r.refund_gmv, 0) AS net_gmv
FROM delivered d
LEFT JOIN refunds r USING (city)
ORDER BY net_gmv DESC;

-- ============================================================
-- 5. Question 3: Percentage of night orders since launch
-- ============================================================

SELECT
    COUNT(*) FILTER (WHERE time_category = 'Night') AS night_orders,
    COUNT(*) AS total_delivered_orders,
    100.0 * COUNT(*) FILTER (WHERE time_category = 'Night')
        / NULLIF(COUNT(*), 0) AS night_order_percentage
FROM delivered_orders
WHERE since_launch;

-- ============================================================
-- 6. Question 4: AOV (GMV per delivered order), day vs night
-- ============================================================

SELECT
    time_category,
    COUNT(*) AS total_orders,
    SUM(gmv) AS total_gmv,
    AVG(gmv) AS average_order_value
FROM delivered_orders
WHERE since_launch
GROUP BY time_category
ORDER BY time_category;

-- ============================================================
-- 7. Question 5: On-time delivery percentage, day vs night
-- ============================================================

SELECT
    time_category,
    COUNT(*) AS total_orders,
    COUNT(*) FILTER (
        WHERE delivered_minutes <= promised_minutes
    ) AS on_time_orders,
    100.0 * COUNT(*) FILTER (
        WHERE delivered_minutes <= promised_minutes
    ) / NULLIF(COUNT(*), 0) AS on_time_percentage
FROM delivered_orders
WHERE since_launch
GROUP BY time_category
ORDER BY time_category;

-- ============================================================
-- 8. Question 6: Contribution margin per order, day vs night
--    Cost sheet:
--      net revenue = 22% * (GMV - discount) + delivery fee
--      packaging = INR 7/order
--      night store cost = INR 2,300 per enabled store per night
--    Night store costs include zero-order store-nights.
-- ============================================================

WITH order_economics AS (
    SELECT
        d.*,
        0.22 * (d.gmv - d.discount) + d.delivery_fee AS net_revenue,
        rc.rider_cost_per_order,
        7.0 AS packaging_cost,
        s.night_enabled,
        (
            0.22 * (d.gmv - d.discount) + d.delivery_fee
            - rc.rider_cost_per_order - 7.0
        ) AS contribution_before_store_cost
    FROM delivered_orders d
    LEFT JOIN rider_costs rc
        ON d.order_hour = rc.hour
    LEFT JOIN stores s
        ON d.store_id = s.store_id
    WHERE d.since_launch
),
night_count AS (
    SELECT COUNT(DISTINCT CAST(created_at_ist AS DATE)) AS number_of_nights
    FROM clean_orders
    WHERE since_launch
),
store_cost AS (
    SELECT
        COUNT(*) FILTER (WHERE night_enabled = true) AS enabled_stores,
        2300.0 * COUNT(*) FILTER (WHERE night_enabled = true)
            * (SELECT number_of_nights FROM night_count) AS total_night_store_cost
    FROM stores
)
SELECT
    time_category,
    COUNT(*) AS total_orders,
    SUM(net_revenue) AS net_revenue,
    SUM(rider_cost_per_order) AS rider_cost,
    SUM(packaging_cost) AS packaging_cost,
    SUM(contribution_before_store_cost) AS contribution_before_store_cost,
    CASE WHEN time_category = 'Night'
         THEN (SELECT total_night_store_cost FROM store_cost)
         ELSE 0 END AS night_store_cost,
    SUM(contribution_before_store_cost)
        - CASE WHEN time_category = 'Night'
               THEN (SELECT total_night_store_cost FROM store_cost)
               ELSE 0 END AS total_contribution_margin,
    (
        SUM(contribution_before_store_cost)
        - CASE WHEN time_category = 'Night'
               THEN (SELECT total_night_store_cost FROM store_cost)
               ELSE 0 END
    ) / NULLIF(COUNT(*), 0) AS contribution_margin_per_order
FROM order_economics
GROUP BY time_category
ORDER BY time_category;

-- ============================================================
-- 9. Question 7: City with lowest night contribution margin/order
--    City-level night store costs include every enabled store-night.
-- ============================================================

WITH night_orders AS (
    SELECT
        d.city,
        d.store_id,
        d.order_id,
        0.22 * (d.gmv - d.discount) + d.delivery_fee
            - rc.rider_cost_per_order - 7.0 AS contribution_before_store_cost
    FROM delivered_orders d
    LEFT JOIN rider_costs rc ON d.order_hour = rc.hour
    WHERE d.since_launch
      AND d.time_category = 'Night'
),
city_orders AS (
    SELECT
        city,
        COUNT(*) AS night_orders,
        SUM(contribution_before_store_cost) AS contribution_before_store_cost
    FROM night_orders
    GROUP BY city
),
city_store_cost AS (
    SELECT
        city,
        COUNT(*) FILTER (WHERE night_enabled = true) AS night_enabled_stores
    FROM stores
    GROUP BY city
),
night_count AS (
    SELECT COUNT(DISTINCT CAST(created_at_ist AS DATE)) AS number_of_nights
    FROM clean_orders
    WHERE since_launch
)
SELECT
    co.city,
    co.night_orders,
    co.contribution_before_store_cost,
    COALESCE(csc.night_enabled_stores, 0) AS night_enabled_stores,
    COALESCE(csc.night_enabled_stores, 0) * 2300.0
        * (SELECT number_of_nights FROM night_count) AS night_store_cost,
    co.contribution_before_store_cost
        - COALESCE(csc.night_enabled_stores, 0) * 2300.0
          * (SELECT number_of_nights FROM night_count) AS total_contribution_margin,
    (
        co.contribution_before_store_cost
        - COALESCE(csc.night_enabled_stores, 0) * 2300.0
          * (SELECT number_of_nights FROM night_count)
    ) / NULLIF(co.night_orders, 0) AS contribution_margin_per_order
FROM city_orders co
LEFT JOIN city_store_cost csc USING (city)
ORDER BY contribution_margin_per_order ASC;

-- ============================================================
-- 10. Question 8: Night repeat customer rate
-- ============================================================

WITH customer_night_orders AS (
    SELECT customer_id, COUNT(*) AS night_order_count
    FROM delivered_orders
    WHERE since_launch
      AND time_category = 'Night'
    GROUP BY customer_id
)
SELECT
    COUNT(*) AS customers_with_night_order,
    COUNT(*) FILTER (WHERE night_order_count >= 2) AS repeat_night_customers,
    100.0 * COUNT(*) FILTER (WHERE night_order_count >= 2)
        / NULLIF(COUNT(*), 0) AS night_repeat_rate_percentage
FROM customer_night_orders;

-- ============================================================
-- 11. Question 9: Refund rate (refunded GMV / delivered GMV)
--    Refunds are grouped using the original order's time category.
-- ============================================================

WITH delivered AS (
    SELECT time_category, SUM(gmv) AS delivered_gmv
    FROM delivered_orders
    WHERE since_launch
    GROUP BY time_category
),
refunds AS (
    SELECT original_time_category AS time_category,
           ABS(SUM(gmv)) AS refunded_gmv
    FROM refunds_linked
    WHERE original_order_date >= TIMESTAMP '2026-09-28 00:00:00'
    GROUP BY original_time_category
)
SELECT
    d.time_category,
    d.delivered_gmv,
    COALESCE(r.refunded_gmv, 0) AS refunded_gmv,
    100.0 * COALESCE(r.refunded_gmv, 0)
        / NULLIF(d.delivered_gmv, 0) AS refund_rate_percentage
FROM delivered d
LEFT JOIN refunds r USING (time_category)
ORDER BY d.time_category;

-- ============================================================
-- 12. Question 10: Duplicate rows removed
-- ============================================================

WITH exact_dedup AS (
    SELECT DISTINCT * FROM raw_orders
),
id_dedup AS (
    SELECT *
    FROM (
        SELECT *,
               ROW_NUMBER() OVER (
                   PARTITION BY order_id
                   ORDER BY created_at
               ) AS row_num
        FROM exact_dedup
    )
    WHERE row_num = 1
)
SELECT
    (SELECT COUNT(*) FROM raw_orders) AS original_raw_rows,
    (SELECT COUNT(*) FROM raw_orders)
        - (SELECT COUNT(*) FROM exact_dedup) AS exact_duplicate_rows_removed,
    (SELECT COUNT(*) FROM exact_dedup)
        - (SELECT COUNT(*) FROM id_dedup) AS additional_duplicate_order_id_rows_removed,
    (SELECT COUNT(*) FROM raw_orders)
        - (SELECT COUNT(*) FROM id_dedup) AS total_duplicate_rows_removed;

-- ============================================================
-- 13. Question 11: Raw rows with UTC timestamps
-- ============================================================

SELECT
    COUNT(*) AS total_raw_rows,
    COUNT(*) FILTER (
        WHERE RIGHT(CAST(created_at AS VARCHAR), 1) = 'Z'
    ) AS utc_timestamp_rows,
    100.0 * COUNT(*) FILTER (
        WHERE RIGHT(CAST(created_at AS VARCHAR), 1) = 'Z'
    ) / NULLIF(COUNT(*), 0) AS utc_timestamp_percentage
FROM raw_orders;

-- ============================================================
-- 14. Question 12: Night orders per assigned user and experiment lift
-- ============================================================

WITH night_orders_by_group AS (
    SELECT
        e.experiment_group,
        COUNT(d.order_id) AS night_orders
    FROM experiment_assignment e
    LEFT JOIN delivered_orders d
        ON e.customer_id = d.customer_id
       AND d.since_launch
       AND d.time_category = 'Night'
    GROUP BY e.experiment_group
),
assigned_users AS (
    SELECT experiment_group, COUNT(*) AS assigned_users
    FROM experiment_assignment
    GROUP BY experiment_group
),
rates AS (
    SELECT
        a.experiment_group,
        a.assigned_users,
        n.night_orders,
        n.night_orders * 1.0 / NULLIF(a.assigned_users, 0)
            AS night_orders_per_user
    FROM assigned_users a
    JOIN night_orders_by_group n USING (experiment_group)
)
SELECT
    *,
    100.0 * (
        MAX(night_orders_per_user) FILTER (
            WHERE experiment_group = 'free_delivery'
        )
        - MAX(night_orders_per_user) FILTER (
            WHERE experiment_group = 'control'
        )
    ) / NULLIF(
        MAX(night_orders_per_user) FILTER (
            WHERE experiment_group = 'control'
        ), 0
    ) AS experiment_lift_percentage
FROM rates
ORDER BY experiment_group;

-- End of Zippto Night Owl SQL analysis.
