-- =============================================================
-- 07_otf_writeback.sql
-- Write NEW data from Teradata INTO the Iceberg OTF table.
--
-- This is the OTF counterpart to 04_nos_writeback.sql. Where 04
-- wrote raw Parquet via the WRITE_NOS TVF, here Teradata performs a
-- native INSERT directly into the Iceberg-format DATALAKE table. The
-- Hive-Metastore-registered Iceberg table gains a brand-new snapshot
-- that was committed by Teradata itself — so any other Iceberg reader
-- (pyiceberg, Spark, Trino) sees the Teradata-written rows immediately.
--
-- Table reference: lakehouse_iceberg.demo.sales_events
-- Prerequisites:   05_otf_setup.sql          (DATALAKE created)
--                  06_otf_read_validation.sql (sales_events_td holds
--                                             the July-01 Iceberg rows)
--
-- Marker convention: rows written here use channel = 'TD_WRITE' (the
-- generated data only uses ONLINE/STORE/APP) and a new event_date of
-- 2024-07-02 (no generated slot uses it). event_ids are offset well
-- beyond any generated id to avoid primary-key collisions.
-- =============================================================

DATABASE lakehouse_demo;

-- 1. Baseline BEFORE the Teradata write: snapshot count and row count.
SELECT COUNT(*) AS snapshots_before
FROM   TD_SNAPSHOTS(ON lakehouse_iceberg.demo.sales_events) AS s;

SELECT COUNT(*) AS rows_before
FROM   lakehouse_iceberg.demo.sales_events;

-- 2. Idempotency: remove any rows a previous run of THIS step wrote, so
--    re-running converges instead of duplicating. This is itself an OTF
--    write (a delete commits its own Iceberg snapshot).
DELETE FROM lakehouse_iceberg.demo.sales_events
WHERE  channel = 'TD_WRITE';

-- 3. Write NEW rows from the native Teradata table INTO Iceberg.
--    Source: the July-01 rows already sitting in sales_events_td (loaded
--    from Iceberg in step 06). We restamp them onto a new event_date and
--    tag them with the TD_WRITE channel marker.
--
--    OTF tables require a POSITIONAL insert — no explicit column list is
--    allowed (error 3706 "OTF tables do not support non-positional
--    inserts"). The SELECT below therefore lists every column in exact
--    Iceberg schema order: event_id, event_ts, event_date, event_hour,
--    customer_id, product_id, amount, channel, region.
INSERT INTO lakehouse_iceberg.demo.sales_events
SELECT event_id + 900000000        AS event_id,
       event_ts,
       DATE '2024-07-02'           AS event_date,
       event_hour,
       customer_id,
       product_id,
       amount,
       'TD_WRITE'                  AS channel,
       region
FROM   lakehouse_demo.sales_events_td
WHERE  event_date = DATE '2024-07-01';

-- 4. Verify AFTER the write: the row count has grown by the number of
--    rows written (10,000 July-01 rows → 10,000 new TD_WRITE rows).
SELECT COUNT(*) AS rows_after
FROM   lakehouse_iceberg.demo.sales_events;

-- 5. Read back ONLY the Teradata-written rows through the OTF table,
--    proving the round-trip Teradata → Iceberg → Teradata.
SELECT region,
       COUNT(*)    AS td_written_events,
       SUM(amount) AS td_written_amount,
       AVG(amount) AS td_avg_amount
FROM   lakehouse_iceberg.demo.sales_events
WHERE  channel = 'TD_WRITE'
GROUP BY region
ORDER BY td_written_amount DESC;

-- 6. Confirm Teradata created a new Iceberg snapshot (count is higher
--    than snapshots_before: +1 for the DELETE in step 2 when prior rows
--    existed, +1 for the INSERT in step 3).
SELECT COUNT(*) AS snapshots_after
FROM   TD_SNAPSHOTS(ON lakehouse_iceberg.demo.sales_events) AS s;

-- 7. Operation history — the newest entries are the write(s) Teradata
--    just committed to the Iceberg table.
SELECT * FROM TD_HISTORY(ON lakehouse_iceberg.demo.sales_events) AS h;
