-- Runs against a free Cassandra instance from https://freebase.cloud
-- access_patterns.cql - every query the application is allowed to run.
--
--   node apply_cql.mjs access_patterns.cql --queries-only
--
-- The rule: each statement names the partition it addresses. If a query cannot
-- name one, it does not belong in the application - it belongs in a design
-- discussion that ends with a new table.
--
-- Search this file for ALLOW FILTERING. There are two hits, both in comments,
-- both explaining a query that was given its own table instead.


-- ===========================================================================
-- Q1. Full scan history for a parcel, newest first.
-- Partition: (parcel_id). One partition, one node, ~10 rows.
-- ===========================================================================

SELECT scanned_at, scan_seq, facility_id, scan_type, exception_type, scanner_id
FROM logistics.scans_by_parcel
WHERE parcel_id = 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01;

-- Already in the clustering order, so no ORDER BY is needed or wanted. If you
-- want the oldest first, ORDER BY scanned_at ASC is free - reversing the
-- declared clustering order is the one reordering Cassandra will do.


-- ===========================================================================
-- Q2. Current status only.
-- Partition: (parcel_id). Static columns, so this reads partition-level state
-- without touching a single clustering row - which matters because this is the
-- most frequent read in the system.
-- ===========================================================================

SELECT parcel_id, current_status, current_facility, updated_at
FROM logistics.scans_by_parcel
WHERE parcel_id = 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01;

-- The newest row, if you want the authoritative version rather than the static
-- projection. Same partition, one clustering row.

SELECT scanned_at, facility_id, scan_type
FROM logistics.scans_by_parcel
WHERE parcel_id = 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01
LIMIT 1;


-- ===========================================================================
-- Q3. Everything at a facility in one hour.
-- Partition: (facility_id, hour_bucket). One partition per hour.
-- ===========================================================================

SELECT scanned_at, parcel_id, scan_type, scanner_id
FROM logistics.scans_by_facility_hour
WHERE facility_id = 'HUB-LEEDS'
  AND hour_bucket = '2026-08-16 07:00:00+0000';

-- The last four hours = four single-partition reads. Issue them concurrently
-- from the driver rather than as one query.
--
-- IN on the partition key works, and is fine for a handful of values:

SELECT scanned_at, parcel_id, scan_type
FROM logistics.scans_by_facility_hour
WHERE facility_id = 'HUB-LEEDS'
  AND hour_bucket IN ('2026-08-16 07:00:00+0000', '2026-08-16 08:00:00+0000');

-- ...but one coordinator now waits for every partition in the list and holds
-- all the results in its heap. Past a few values, parallel single-partition
-- queries from the client are faster and put the pressure where it belongs.
--
-- A time range WITHIN a bucket is a clustering restriction, and free:

SELECT scanned_at, parcel_id, scan_type
FROM logistics.scans_by_facility_hour
WHERE facility_id = 'HUB-LEEDS'
  AND hour_bucket = '2026-08-16 07:00:00+0000'
  AND scanned_at >= '2026-08-16 07:30:00+0000';

-- NOT POSSIBLE, and deliberately so:
--
--   SELECT * FROM scans_by_facility_hour
--   WHERE scan_type = 'exception' ALLOW FILTERING;
--
-- That reads every partition on every node and discards most of it. On a free
-- single instance it returns instantly, which is exactly why this decision is
-- made from the model rather than from a stopwatch. The supported version of
-- that question is Q5, which has its own table.


-- ===========================================================================
-- Q4. Tracking code -> parcel. Single-row partition.
-- ===========================================================================

SELECT parcel_id, service_level, created_at
FROM logistics.parcel_by_tracking_code
WHERE tracking_code = 'TRK-8842-QX';

-- The tracking page is therefore two round trips: this, then Q1 with the
-- parcel_id it returns. Two single-partition reads beat one scatter-gather.


-- ===========================================================================
-- Q5. Today's exceptions at a facility, by type.
-- Partition: (facility_id, day_bucket). exception_type is the first clustering
-- column, so restricting it is a range read inside the partition.
-- ===========================================================================

SELECT exception_type, scanned_at, parcel_id, notes
FROM logistics.exceptions_by_facility_day
WHERE facility_id = 'DEPOT-YORK'
  AND day_bucket = '2026-08-16';

SELECT scanned_at, parcel_id, notes
FROM logistics.exceptions_by_facility_day
WHERE facility_id = 'DEPOT-YORK'
  AND day_bucket = '2026-08-16'
  AND exception_type = 'damaged';

-- Multiple types, still one partition:

SELECT exception_type, scanned_at, parcel_id
FROM logistics.exceptions_by_facility_day
WHERE facility_id = 'DEPOT-YORK'
  AND day_bucket = '2026-08-16'
  AND exception_type IN ('damaged', 'refused');

-- NOT POSSIBLE without ALLOW FILTERING:
--
--   ... AND scanned_at > '2026-08-16 09:00:00+0000'   -- without exception_type
--
-- Clustering restrictions have to be contiguous from the left. Skipping
-- exception_type to filter on scanned_at means reading the whole partition and
-- filtering in memory. Within one day-partition that is survivable; the habit
-- is not.


-- ===========================================================================
-- Q6. Courier manifest, in delivery order.
-- Partition: (courier_id, delivery_date).
-- ===========================================================================

SELECT stop_sequence, parcel_id, address_line, postcode, tracking_code, delivered_at
FROM logistics.manifest_by_courier_day
WHERE courier_id = 'CUR-0031'
  AND delivery_date = '2026-08-17';

-- Remaining stops only - a clustering range, still one partition:

SELECT stop_sequence, parcel_id, address_line
FROM logistics.manifest_by_courier_day
WHERE courier_id = 'CUR-0031'
  AND delivery_date = '2026-08-17'
  AND stop_sequence > 12;


-- ===========================================================================
-- The write path. One scan event, three statements, no BATCH.
--
-- These partitions live on different replica sets. Batching them makes one
-- coordinator responsible for writes belonging to several nodes, and a logged
-- batch adds a batchlog write on top of that. Send them independently and
-- handle partial failure in application code - which you have to do anyway,
-- because a batch is not a transaction and gives you no isolation.
-- ===========================================================================

INSERT INTO logistics.scans_by_parcel (
    parcel_id, scanned_at, scan_seq, facility_id, scan_type, scanner_id,
    current_status, current_facility, updated_at
) VALUES (
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, '2026-08-16 14:05:00+0000', 1, 'DEPOT-YORK',
    'load', 'SCN-511', 'out_for_delivery', 'DEPOT-YORK', '2026-08-16 14:05:00+0000'
);

INSERT INTO logistics.scans_by_facility_hour (
    facility_id, hour_bucket, scanned_at, parcel_id, scan_type, scanner_id
) VALUES (
    'DEPOT-YORK', '2026-08-16 14:00:00+0000', '2026-08-16 14:05:00+0000',
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, 'load', 'SCN-511'
);

-- Updating one key of a collection does not write a tombstone. Replacing the
-- whole map does - it writes a range tombstone first, then the new entries.
UPDATE logistics.scans_by_parcel
   SET scan_meta['firmware'] = '4.2.1'
 WHERE parcel_id = 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01
   AND scanned_at = '2026-08-16 14:05:00+0000'
   AND scan_seq = 1;

-- A lightweight transaction, for the one case that needs it: claiming a
-- tracking code exactly once. Four round trips of Paxos between replicas.
-- Correct, and not something to put on a hot path.
INSERT INTO logistics.parcel_by_tracking_code (tracking_code, parcel_id, created_at, service_level)
VALUES ('TRK-9001-ZZ', 3d9f77aa-52b0-4e77-8a11-9f0e5b2c7d02, '2026-08-17 06:00:00+0000', 'economy')
IF NOT EXISTS;


-- ===========================================================================
-- Introspection worth knowing.
-- ===========================================================================

-- When was a column actually written, and how long does it have left? Useful
-- when a TTL surprises somebody.
SELECT scan_type, WRITETIME(scan_type), TTL(scan_type)
FROM logistics.scans_by_facility_hour
WHERE facility_id = 'HUB-LEEDS'
  AND hour_bucket = '2026-08-16 07:00:00+0000';

-- The schema as the server understands it.
SELECT table_name, comment FROM system_schema.tables WHERE keyspace_name = 'logistics';

SELECT table_name, column_name, kind, position, clustering_order
FROM system_schema.columns
WHERE keyspace_name = 'logistics'
ORDER BY table_name;

-- 'kind' is the column that matters: partition_key, clustering, static or
-- regular. It is the fastest way to check that a table you inherited is keyed
-- the way its name implies.
--
-- In cqlsh, TRACING ON before a SELECT prints the coordinator's plan - how many
-- SSTables it touched, how many tombstones it skipped. There is no better
-- teacher for why a query is slow, and it is the first thing to reach for when
-- a partition has grown past what the design assumed.
