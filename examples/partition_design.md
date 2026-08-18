# Partition design: parcel scan events

This is the working document that `schema.cql` and `access_patterns.cql` are generated from. It
exists because in Cassandra the schema is a *consequence* of the query list, and a schema whose
reasoning was never written down cannot be safely changed later.

The domain: parcels move through sorting facilities. Every handling event — arrival, sort, load,
delivery attempt, exception — is a scan. Volumes below are stated as planning assumptions, not
measurements; substitute your own before trusting any of the arithmetic.

---

## 1. The access patterns, before any table exists

| # | Question the application asks | Frequency | Latency it needs |
|---|---|---|---|
| Q1 | Every scan for parcel P, newest first | per tracking-page view | interactive |
| Q2 | Current status and location of parcel P | very high — polled by the app and the website | interactive, cheap |
| Q3 | Every scan at facility F in the last N hours | ops dashboard, refreshed continuously | interactive |
| Q4 | The parcel for customer-facing tracking code T | every tracking-page view, before Q1 | interactive |
| Q5 | Today's exceptions at facility F, filtered by type | ops, on demand | seconds acceptable |
| Q6 | Parcels assigned to courier C for date D | once per courier per day, plus refreshes | interactive |

Nothing else. If a seventh question appears later, it gets a seventh table or a documented reason it
can reuse one. Adding a `WHERE` clause to an existing query is how Cassandra schemas rot.

---

## 2. Planning assumptions

| Quantity | Assumed value |
|---|---|
| Parcels handled per day, network-wide | 2,000,000 |
| Scans per parcel over its lifetime | 8–14, call it 10 |
| Facilities | 40 |
| Scans per day at the largest hub | 500,000 |
| Scans per day at a small depot | 15,000 |
| Bytes per scan row, roughly | 250 |

Two rules of thumb, both widely used and neither a hard limit enforced by the database: keep a
partition **under about 100 MB**, and **under about 100,000 rows**. Cassandra will not stop you from
exceeding them. What happens instead is that compaction gets expensive, repair gets slow, a read of
the partition puts the whole thing through the coordinator's heap, and the three replicas holding it
do more work than every other node.

---

## 3. Q1 — scans for a parcel

**Partition key: `parcel_id`.** One parcel's history is one partition.

Size check: 10 rows × 250 bytes = 2.5 KB. Three orders of magnitude below the guideline. The
partition also stops growing once the parcel is delivered, which is the property to look for — a
partition keyed by something with a finite lifetime is a partition that will never surprise you.

**Clustering: `(scanned_at DESC, scan_seq DESC)`.**

- `scanned_at DESC` because the tracking page shows newest first, and the clustering order *is* the
  storage order. Reading in reverse costs nothing, but the declared order is the one you get for
  free.
- `scan_seq` is a tiebreaker. Two handheld scanners in the same building will produce identical
  millisecond timestamps eventually; without a second clustering column, one row silently overwrites
  the other. This is the single most common data-loss bug in Cassandra schemas, and it never shows
  up in testing.

**Rejected:** `PRIMARY KEY ((parcel_id, scanned_at))` — putting the timestamp in the partition key
scatters one parcel's history across ten partitions on up to ten different nodes, so Q1 becomes ten
reads.

---

## 4. Q2 — current status

Same partition as Q1, using **static columns**:

```cql
current_status   text static,
current_facility text static,
updated_at       timestamp static,
```

A static column belongs to the partition, not to the row. `SELECT current_status FROM
scans_by_parcel WHERE parcel_id = ?` reads one value without scanning the clustering rows, and the
write that updates it can be the same statement that inserts the newest scan.

**Rejected:** a separate `parcel_current` table. It would work, but it doubles the write path for
the most frequent write in the system and introduces a second row that can disagree with the first.
Static columns exist for exactly this shape.

**The caveat, stated:** a static column is last-write-wins on timestamp. Two scans processed out of
order can leave `current_status` behind the newest row in the partition. If that matters, either
guard the update with a lightweight transaction (`IF updated_at < ?`, which costs Paxos round trips)
or accept it and derive the true current status from the first clustering row when precision
matters. We accept it, and Q1 already returns the newest row first.

---

## 5. Q3 — scans at a facility (the one that goes wrong)

The obvious design:

```cql
PRIMARY KEY ((facility_id), scanned_at)      -- do not do this
```

Size check at the hub: 500,000 rows/day × 250 bytes = 125 MB **per day**, into a partition with no
end date. After a week: 875 MB and 3.5 million rows in one partition, on three replicas, growing
forever. Reads time out, compaction of that partition dominates the node, and the cluster is
unbalanced no matter how many nodes you add.

**Bucketed design:**

```cql
PRIMARY KEY ((facility_id, hour_bucket), scanned_at, parcel_id)
```

`hour_bucket` is a `timestamp` truncated to the hour, computed by the writer — never by the
database, because Cassandra cannot compute a partition key for you.

Size check per bucket:

| Facility | Scans/hour | Rows/partition | Bytes/partition |
|---|---|---|---|
| Large hub | ~21,000 | 21,000 | ~5 MB |
| Small depot | ~600 | 600 | ~150 KB |

Both comfortably inside the guidelines, and both bounded — an hour cannot get longer.

Reading "the last four hours" is four single-partition reads. Issue them concurrently from the
driver; do not use `IN` on the partition key for more than a handful of values, because `IN` makes
one coordinator wait for all of them serially-ish and inflates its heap.

**Peak-hour check:** the assumption above is a daily average spread over 24 hours. A sort hub does
not work that way — the overnight peak might be 3× the mean, so plan against 60,000 rows and ~15 MB.
Still fine. If it were not, the next step is not a shorter bucket (fifteen-minute buckets mean four
times as many reads for the same dashboard) but a shard component:

```cql
PRIMARY KEY ((facility_id, hour_bucket, shard), scanned_at, parcel_id)
-- shard = abs(hash(parcel_id)) % 4, computed by the writer
```

which splits the hot partition across four replica sets at the cost of turning each dashboard read
into four. That is the trade: **spread writes by fanning out reads.** Only pay it when the
arithmetic says you must.

---

## 6. Q4 — tracking code lookup

```cql
CREATE TABLE parcel_by_tracking_code (
  tracking_code text PRIMARY KEY,
  parcel_id     uuid,
  ...
);
```

A one-row partition per code. This is a denormalised index maintained by the application: the code
that creates a parcel writes both this row and the parcel row.

**Rejected:** `CREATE INDEX ON parcels (tracking_code)`. A Cassandra secondary index is local to
each node, so a lookup by an indexed column that is not in the partition key fans out to every node
in the cluster and returns at the speed of the slowest. On a single free instance it will look
instant. That is precisely why this decision has to be made from the model, not from a stopwatch.

**Consistency note:** two writes, no transaction between them. A crash between them leaves a parcel
with no tracking-code row. The reconciliation job that fixes that is application code, and it is
part of the cost of choosing this database.

---

## 7. Q5 — exceptions by type

```cql
PRIMARY KEY ((facility_id, day_bucket), exception_type, scanned_at, parcel_id)
```

Clustering columns can be restricted from the left, contiguously. Putting `exception_type` first
means:

```cql
WHERE facility_id = ? AND day_bucket = ? AND exception_type = 'damaged'
```

is a range read inside one partition. Reverse the order — `(scanned_at, exception_type)` — and the
same query has to read the day and filter in memory, which CQL will only do if you write `ALLOW
FILTERING`.

Bucket is a **day** here, not an hour, because exceptions are a small fraction of scans (assume
under 2%: ~10,000 rows/day at the hub, ~2.5 MB) and the query is "today", so a day bucket makes it
one read rather than 24.

Note that this is the same event stored a third time, with a different key. That is the expected
outcome of query-first modelling and not a sign that something went wrong.

---

## 8. Q6 — courier manifest

```cql
PRIMARY KEY ((courier_id, delivery_date), stop_sequence, parcel_id)
```

Partition per courier per day: a van holds a few hundred parcels, so a few hundred rows. Clustering
by `stop_sequence` returns the manifest in the order the driver will work through it, which is the
order the application wants to display and the one thing a relational `ORDER BY` would have been
asked to do at query time.

---

## 9. The write path

One scan event produces writes to three tables:

```
scan arrives
  ├─ INSERT INTO scans_by_parcel          (Q1, and the static columns for Q2)
  ├─ INSERT INTO scans_by_facility_hour   (Q3)
  └─ IF exception: INSERT INTO exceptions_by_facility_day  (Q5)
```

Three writes per event instead of one. Cassandra is designed for that — writes are appends to a
commit log and a memtable, and write throughput is what it is good at. Trading write amplification
for single-partition reads is the whole bargain.

Do **not** wrap those in a `BATCH`. They belong to different partitions, so a batch forces one
coordinator to own writes destined for different replica sets, which is slower than sending three
independent writes and adds a batchlog write if it is logged. Batches are for atomicity within one
partition.

---

## 10. Checklist for the next table somebody adds

1. Which numbered question does it answer? If none, it does not get created.
2. What is the partition key, and what bounds the partition's size — a finite lifetime, or a time
   bucket? "It will be fine" is not a bound.
3. Do the arithmetic: rows per partition at peak, bytes per partition. Write it in a comment.
4. Does the clustering order match the order the application displays results in?
5. Is there a tiebreaker clustering column, so two rows with the same timestamp cannot overwrite
   each other?
6. Does any query against it need `ALLOW FILTERING`? Then the table is wrong.
7. Which existing write path gains a statement? Who fixes it when that statement fails and the
   others succeeded?
