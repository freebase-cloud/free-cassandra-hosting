-- Setup guide: https://freebase.cloud/how-to-connect-claude-to-cassandra  |  Free instance: https://freebase.cloud/free-cassandra-cloud-instance
-- schema.cql - the tables derived in partition_design.md.
--
-- Apply with:  node apply_cql.mjs schema.cql
-- Or paste into cqlsh against any Apache Cassandra 4.x.
--
-- Every table names the question it exists to answer. A table without one is a
-- table nobody can safely change later.
--
-- Statements are separated by a semicolon at the end of a line.


-- ===========================================================================
-- Keyspace.
--
-- SimpleStrategy with RF=1 is what a single instance can honour, and it is the
-- right setting for development. It is the WRONG setting for anything with
-- users on it, and copying it into production is the mistake this comment
-- exists to prevent.
--
-- On a real cluster:
--
--   CREATE KEYSPACE logistics WITH replication = {
--     'class': 'NetworkTopologyStrategy', 'dc-east': 3, 'dc-west': 3
--   };
--
-- With RF=3 you can write at LOCAL_QUORUM, lose a node, and still serve reads.
-- With RF=1 every consistency level means the same thing, which is why a single
-- node teaches you nothing about consistency.
-- ===========================================================================

CREATE KEYSPACE IF NOT EXISTS logistics
WITH replication = {'class': 'SimpleStrategy', 'replication_factor': 1};


-- ===========================================================================
-- Q1 + Q2: every scan for a parcel, newest first, plus its current state.
--
-- Partition: one parcel. ~10 rows, ~2.5 KB, and it stops growing when the
-- parcel is delivered. A partition with a finite lifetime is the safest kind.
--
-- scan_seq is the tiebreaker. Two handhelds in the same building WILL produce
-- the same millisecond, and without a second clustering column one row silently
-- overwrites the other.
--
-- The static columns belong to the partition rather than to any row, so Q2 is
-- one cheap read that never touches the history. They are last-write-wins on
-- timestamp: a scan processed out of order can leave them stale, which we
-- accept because Q1 returns the true newest row first.
-- ===========================================================================

CREATE TABLE IF NOT EXISTS logistics.scans_by_parcel (
    parcel_id         uuid,
    scanned_at        timestamp,
    scan_seq          int,
    facility_id       text,
    scan_type         text,          -- arrive | sort | load | deliver | exception
    exception_type    text,          -- null unless scan_type = 'exception'
    courier_id        text,
    scanner_id        text,
    scan_meta         map<text, text>,
    current_status    text static,
    current_facility  text static,
    updated_at        timestamp static,
    PRIMARY KEY ((parcel_id), scanned_at, scan_seq)
) WITH CLUSTERING ORDER BY (scanned_at DESC, scan_seq DESC)
  AND comment = 'Q1 tracking history, Q2 current status via static columns';

-- scan_meta is a map for scanner firmware and device details that nobody wants
-- a column for. Two things to know about collections: overwriting one whole
-- (SET scan_meta = {...}) writes a range tombstone first, while updating a
-- single key (SET scan_meta['fw'] = '2.1') does not. Prefer the second form.


-- ===========================================================================
-- Q3: everything that happened at a facility, in an hour.
--
-- Partition: (facility_id, hour_bucket). The bucket is the entire point - keyed
-- on facility_id alone this partition grows forever, and at 500k scans a day
-- the largest hub adds ~125 MB per day to a single partition on three replicas.
--
-- hour_bucket is computed by the writer. Cassandra will not derive a partition
-- key for you, which is a feature: the key is the physical layout and it should
-- not be implicit.
--
-- Sized at ~21,000 rows and ~5 MB per bucket at the hub, ~3x that at the
-- overnight peak. Both well inside the ~100 MB / ~100k row guidelines.
-- ===========================================================================

CREATE TABLE IF NOT EXISTS logistics.scans_by_facility_hour (
    facility_id   text,
    hour_bucket   timestamp,      -- scanned_at truncated to the hour, by the writer
    scanned_at    timestamp,
    parcel_id     uuid,
    scan_type     text,
    courier_id    text,
    scanner_id    text,
    PRIMARY KEY ((facility_id, hour_bucket), scanned_at, parcel_id)
) WITH CLUSTERING ORDER BY (scanned_at DESC, parcel_id ASC)
  AND compaction = {
      'class': 'TimeWindowCompactionStrategy',
      'compaction_window_unit': 'HOURS',
      'compaction_window_size': 6
  }
  AND default_time_to_live = 7776000
  AND comment = 'Q3 ops dashboard. TTL 90 days.';

-- TimeWindowCompactionStrategy groups SSTables by write time, so expired data
-- leaves in whole files instead of being compacted away row by row. For an
-- append-only time-bucketed table with a TTL it is almost always the right
-- choice, and the default size-tiered strategy is almost always the wrong one.


-- ===========================================================================
-- Q5: today's exceptions at a facility, filtered by type.
--
-- exception_type comes FIRST in the clustering order. Clustering columns are
-- restricted left to right, so filtering by type is a range read inside one
-- partition. Put it after scanned_at and the same query needs ALLOW FILTERING.
--
-- Day bucket rather than hour: exceptions are a small fraction of scans
-- (~10,000/day at the hub, ~2.5 MB) and the question is always "today", so one
-- read beats 24.
-- ===========================================================================

CREATE TABLE IF NOT EXISTS logistics.exceptions_by_facility_day (
    facility_id     text,
    day_bucket      date,
    exception_type  text,          -- damaged | misrouted | refused | address_bad
    scanned_at      timestamp,
    parcel_id       uuid,
    scan_seq        int,
    notes           text,
    PRIMARY KEY ((facility_id, day_bucket), exception_type, scanned_at, parcel_id)
) WITH CLUSTERING ORDER BY (exception_type ASC, scanned_at DESC, parcel_id ASC)
  AND default_time_to_live = 31536000
  AND comment = 'Q5 exception report. TTL 365 days.';


-- ===========================================================================
-- Q4: customer tracking code -> parcel.
--
-- A denormalised lookup table maintained by the application, not a secondary
-- index. A secondary index on tracking_code would be local to each node, so the
-- lookup would fan out across the cluster and return at the speed of the
-- slowest replica. On one node it would look instant, which is the trap.
--
-- The cost is honest: two writes with no transaction between them. A crash in
-- the middle leaves a parcel with no tracking row, and a reconciliation job is
-- part of the price of this database.
-- ===========================================================================

CREATE TABLE IF NOT EXISTS logistics.parcel_by_tracking_code (
    tracking_code  text PRIMARY KEY,
    parcel_id      uuid,
    created_at     timestamp,
    service_level  text
) WITH comment = 'Q4 lookup. Written alongside the parcel, never derived.';


-- ===========================================================================
-- Q6: a courier's manifest for a day.
--
-- Partition per courier per day - a few hundred rows, bounded by how many
-- parcels fit in a van. Clustered by stop_sequence so the manifest comes back
-- in the order the driver works through it.
-- ===========================================================================

CREATE TABLE IF NOT EXISTS logistics.manifest_by_courier_day (
    courier_id     text,
    delivery_date  date,
    stop_sequence  int,
    parcel_id      uuid,
    address_line   text,
    postcode       text,
    tracking_code  text,
    delivered_at   timestamp,
    PRIMARY KEY ((courier_id, delivery_date), stop_sequence, parcel_id)
) WITH CLUSTERING ORDER BY (stop_sequence ASC, parcel_id ASC)
  AND comment = 'Q6 courier manifest, in delivery order.';


-- ===========================================================================
-- Seed rows, so access_patterns.cql returns something.
--
-- Note that each scan is inserted into more than one table, by hand, in the
-- same order the application would. There is deliberately no BATCH here: these
-- partitions live on different replica sets and batching them makes one
-- coordinator responsible for all of it. Batches are for atomicity within a
-- single partition, not for grouping unrelated writes.
-- ===========================================================================

INSERT INTO logistics.parcel_by_tracking_code (tracking_code, parcel_id, created_at, service_level)
VALUES ('TRK-8842-QX', 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, '2026-08-16 07:12:00+0000', 'next_day');

INSERT INTO logistics.scans_by_parcel (
    parcel_id, scanned_at, scan_seq, facility_id, scan_type, scanner_id,
    current_status, current_facility, updated_at
) VALUES (
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, '2026-08-16 07:12:00+0000', 1, 'HUB-LEEDS',
    'arrive', 'SCN-114', 'at_facility', 'HUB-LEEDS', '2026-08-16 07:12:00+0000'
);

INSERT INTO logistics.scans_by_facility_hour (
    facility_id, hour_bucket, scanned_at, parcel_id, scan_type, scanner_id
) VALUES (
    'HUB-LEEDS', '2026-08-16 07:00:00+0000', '2026-08-16 07:12:00+0000',
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, 'arrive', 'SCN-114'
);

INSERT INTO logistics.scans_by_parcel (
    parcel_id, scanned_at, scan_seq, facility_id, scan_type, scanner_id,
    current_status, current_facility, updated_at
) VALUES (
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, '2026-08-16 09:40:00+0000', 1, 'HUB-LEEDS',
    'sort', 'SCN-207', 'in_transit', 'HUB-LEEDS', '2026-08-16 09:40:00+0000'
);

INSERT INTO logistics.scans_by_facility_hour (
    facility_id, hour_bucket, scanned_at, parcel_id, scan_type, scanner_id
) VALUES (
    'HUB-LEEDS', '2026-08-16 09:00:00+0000', '2026-08-16 09:40:00+0000',
    8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01, 'sort', 'SCN-207'
);

INSERT INTO logistics.scans_by_parcel (
    parcel_id, scanned_at, scan_seq, facility_id, scan_type, exception_type,
    scanner_id, current_status, current_facility, updated_at
) VALUES (
    3d9f77aa-52b0-4e77-8a11-9f0e5b2c7d02, '2026-08-16 11:02:00+0000', 1, 'DEPOT-YORK',
    'exception', 'damaged', 'SCN-902', 'held', 'DEPOT-YORK', '2026-08-16 11:02:00+0000'
);

INSERT INTO logistics.exceptions_by_facility_day (
    facility_id, day_bucket, exception_type, scanned_at, parcel_id, scan_seq, notes
) VALUES (
    'DEPOT-YORK', '2026-08-16', 'damaged', '2026-08-16 11:02:00+0000',
    3d9f77aa-52b0-4e77-8a11-9f0e5b2c7d02, 1, 'Corner crushed, contents rattling'
);

INSERT INTO logistics.manifest_by_courier_day (
    courier_id, delivery_date, stop_sequence, parcel_id, address_line, postcode, tracking_code
) VALUES (
    'CUR-0031', '2026-08-17', 1, 8f14e45f-ea1a-4a4c-9c3c-1a2b3c4d5e01,
    '14 Kirkgate', 'LS1 6BY', 'TRK-8842-QX'
);
