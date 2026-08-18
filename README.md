# free-cassandra-hosting

[![Cassandra](https://img.shields.io/badge/Apache%20Cassandra-4.1.4-1287b1?style=flat-square)](https://cassandra.apache.org/doc/4.1/)
[![CQL](https://img.shields.io/badge/CQL-3.4-6d4c9f?style=flat-square)](examples/schema.cql)
[![Design doc](https://img.shields.io/badge/every%20query-justified-critical?style=flat-square)](examples/partition_design.md)
[![License](https://img.shields.io/badge/license-MIT-4c9f4c?style=flat-square)](LICENSE)

## Start with the disappointing part

Cassandra's value is operational. Replication factor, tunable consistency, hinted handoff, read
repair, coordinator routing by token, adding a node and having data move to it without downtime —
that is the product. Almost none of it can be demonstrated on one instance, free or otherwise. If
you spin up a free single node and benchmark it against PostgreSQL, PostgreSQL will win, and you
will have learned nothing except that a distributed database is not a fast single-node database.

So be clear about what [a free Cassandra instance](https://freebase.cloud/free-cassandra-cloud-instance)
is for:

- **Learning CQL properly** — including the parts that are restrictions rather than features.
- **Designing and iterating on a data model**, which is where Cassandra projects succeed or fail,
  and which costs nothing to get right and a migration to get wrong.
- **Writing and testing application code** against a real coordinator and a real storage engine,
  rather than an in-memory fake that accepts queries production will reject.

What it is not for: benchmarking, capacity planning, or forming opinions about latency. Those
require the cluster, and the cluster is the expensive part.

This repo is a data-modelling exercise you can run end to end on a free instance, plus an honest map
of the free options.

---

## Query-first modelling, in one paragraph

In a relational database you model the entities, normalise, and let the query planner work out how
to answer questions. In Cassandra there is no planner worth the name and no joins. You start from
the list of questions the application asks, and you build one table per question, shaped so that
each answer lives in exactly one partition on one node. Data is duplicated across those tables
deliberately, and consistency between them is the application's problem. That inversion is the
entire skill.

The two-part primary key is how you express it:

```
PRIMARY KEY ( (partition key) , clustering columns... )
             ^^^^^^^^^^^^^^^^   ^^^^^^^^^^^^^^^^^^^^
             which node has it   the order rows sit in, on that node
```

Everything below follows from those two choices. Both are cheap to redo on [the free Cassandra 4.1.4
engine](https://freebase.cloud/free-cassandra-cloud-instance) and expensive to redo once a cluster holds
real data.

---

## The worked example: parcel scans

A parcel moves through facilities. Every handling event is a scan. The application asks six
questions, and [`examples/partition_design.md`](examples/partition_design.md) derives a table for
each — with the arithmetic for partition size, the rejected alternatives, and why they were
rejected. The short version:

**Q1. "Where has parcel X been?"** — full history, newest first.

```cql
PRIMARY KEY ((parcel_id), scanned_at, scan_seq)
WITH CLUSTERING ORDER BY (scanned_at DESC, scan_seq DESC)
```

Partition per parcel. A parcel gets tens of scans in its life, so the partition is naturally bounded
and it dies when the parcel is delivered. `scan_seq` breaks ties when two scanners fire in the same
millisecond, which they do.

**Q2. "What is the current status of parcel X?"** — one row, cheap, called constantly.

Same partition, using a `static` column. Static columns belong to the partition rather than the row,
so `current_status` is written once per parcel and read without touching the history:

```cql
current_status text static,
current_facility text static,
```

**Q3. "What happened at facility F in the last hour?"** — the ops dashboard.

This is where people design the outage. `PRIMARY KEY ((facility_id), scanned_at)` is the obvious
answer and it is wrong: a hub scanning half a million parcels a day accumulates a partition that
grows forever, on the same three replicas, until reads time out. Bucket it:

```cql
PRIMARY KEY ((facility_id, hour_bucket), scanned_at, parcel_id)
```

`hour_bucket` is a `timestamp` truncated to the hour, supplied by the writer. The partition is now
bounded by one hour of one facility's throughput, and "the last four hours" is four single-partition
reads that the driver can issue in parallel. The design doc does the row-count arithmetic and shows
where an hour is still too coarse — at which point you add a shard component, and read four
partitions instead of one.

**Q4. "Find the parcel with tracking code ABC123."** — a lookup table, not an index.

```cql
CREATE TABLE parcel_by_tracking_code (
  tracking_code text PRIMARY KEY,
  parcel_id uuid, ...
);
```

Written in the same code path that creates the parcel. A secondary index would be simpler to write
and worse to run: it makes the read a scatter-gather across every node in the cluster, which is
exactly the property you adopted Cassandra to avoid.

**Q5. "Show me today's exceptions at facility F, by type."**

```cql
PRIMARY KEY ((facility_id, day_bucket), exception_type, scanned_at, parcel_id)
```

`exception_type` first in the clustering order means you can filter on it — clustering columns can
be restricted left to right, so `WHERE facility_id = ? AND day_bucket = ? AND exception_type =
'damaged'` is a range read inside one partition. Put it after `scanned_at` and the same query needs
`ALLOW FILTERING`, which is Cassandra asking whether you know what you are doing.

**Q6. "What is on courier C's van today?"** — one more table, one more write.

Six questions, five tables, and the same scan written to three of them. That is not a failure of
normalisation. It is the design. `schema.cql` creates all five on [a single free
instance](https://freebase.cloud/free-cassandra-cloud-instance) in one pass.

---

## What is in `examples/`

| file | what it does |
|---|---|
| `partition_design.md` | The derivation. Access patterns, partition sizing arithmetic, rejected designs, hotspot handling. Read this first. |
| `schema.cql` | The keyspace and five tables, each with a comment naming the query it exists for. |
| `access_patterns.cql` | Every query the application runs, annotated with the partition it touches. If a query is not in here, no table was designed for it. |
| `apply_cql.mjs` | Node 18+, no dependencies. Applies a `.cql` file statement by statement over [the MCP endpoint](https://freebase.cloud/how-to-connect-claude-to-cassandra), with `--dry-run` and `--list`. |

The rule the two CQL files enforce between them: **every query names its partition key, or it does
not ship**. Grep `access_patterns.cql` for `ALLOW FILTERING` — there are two occurrences, both in
comments explaining what would need it and why that query was given its own table instead.

---

## Free wide-column options

**Last verified: 2026-08-18.** These change; confirm before you plan around any row.

| Option | What is published | Where it stops |
|---|---|---|
| **DataStax Astra DB** (now part of IBM watsonx.data) | A Free plan giving a fixed amount of credits each month, up to five serverless databases | DataStax's docs state that inactive databases are hibernated and scheduled for deletion, that metrics export is unavailable, and that premium features such as private endpoints and multi-region are not included. When credits run out for the month, databases hibernate until the balance refreshes. It is serverless Cassandra with a genuinely good developer experience, and the data API and drivers are first-rate. |
| **Amazon Keyspaces** | AWS publishes a free tier for the first three months: 30 million on-demand write request units, 30 million read request units and 1 GB of storage per month, one free tier per payer account | Keyspaces is CQL-compatible, not Cassandra — no `nodetool`, no compaction strategy to choose, no repair. For learning the data model that is fine, and the IAM integration is better than anything else here. It is a three-month window, not a free tier. |
| **ScyllaDB** | A C++ reimplementation that speaks CQL, with a cloud offering that includes a trial | ScyllaDB moved to source-available licensing, and the vendor publishes an FAQ about the change — worth reading before you build on it. CQL compatibility is high but not total. |
| **Instaclustr** | Offers a free trial of managed Apache Cassandra | The product page does not publish the trial's duration or node size; read the terms at signup. Their managed service is real Cassandra with real support, which is the point of it. |
| **Self-hosted, one node** | `docker run cassandra:4.1` and you have a database | Also has none of the distributed behaviour. But see the next section — locally is the one place you can cheaply run *three* nodes. |
| **[freebase.cloud](https://freebase.cloud)** | Free tier running Apache Cassandra 4.1.4, CQL over HTTP and MCP, no credit card and no cluster to size | Single instance. Development, prototyping and small production workloads. It will teach you the model and run your application's queries; it will not teach you operations, and this README is not going to pretend otherwise. |

---

## The things one node cannot teach you

Worth knowing that you do not know them:

- **Replication factor and consistency levels.** With RF=1 every consistency level behaves
  identically. `QUORUM`, `LOCAL_QUORUM`, `ONE` and the read-your-writes arithmetic
  (`R + W > RF`) only become real with replicas.
- **Hinted handoff and read repair.** These exist to reconcile replicas that missed a write. One
  replica, nothing to reconcile.
- **Token ranges, vnodes and coordinator routing.** A single node owns everything, so a badly
  distributed partition key looks fine right up until it does not.
- **`nodetool repair`, and how long it takes.** The operational cost that surprises teams most.
- **Compaction under sustained write pressure**, and the choice between size-tiered, leveled and
  time-window strategies. You can set the strategy on a free instance; you cannot see it hurt.
- **Multi-datacentre replication**, which is a major reason to choose Cassandra at all.

**How to actually see those:** run three nodes locally. A `docker-compose.yml` with three Cassandra
containers, or `ccm` (Cassandra Cluster Manager), will run a real cluster on a developer laptop.
Create a keyspace with `RF=3`, stop one node, watch writes at `QUORUM` succeed and writes at `ALL`
fail, restart it, run `nodetool repair`, and read the logs. That afternoon teaches more about
Cassandra than any managed free tier, including this one.

Use [a free hosted instance](https://freebase.cloud) for the model, a local cluster for the mechanics,
and a paid cluster for anything with users on it.

---

## Connecting

```bash
# Sign up at freebase.cloud, create a session, choose Cassandra.
# Settings -> MCP -> New Token -> pick the connection -> copy the URL.
export FREEBASE_MCP_URL="https://freebase.cloud/api/mcp/YOUR_TOKEN"
export FREEBASE_CONN="parcels"

cd examples
node apply_cql.mjs schema.cql --dry-run     # print the statements, send nothing
node apply_cql.mjs schema.cql               # create the keyspace and tables
node apply_cql.mjs --list                   # what exists now
node apply_cql.mjs access_patterns.cql --queries-only
```

The token is carried in the path of the URL, so nothing sets an `Authorization` header. With the
connection named `parcels`, you get `parcels_query`, `parcels_store`, `parcels_list_tables` and
`parcels_annotate_table`.

`parcels_annotate_table` earns its keep on a Cassandra schema more than on most. Five tables holding
overlapping copies of the same scans look like a normalisation mistake to anything that has not read
the design doc — human or model. One sentence per table (*"denormalised copy of scans, partitioned
by facility and hour, exists for the ops dashboard"*) stops an assistant from helpfully proposing to
merge them.

Instance page: [what the Cassandra engine
provides](https://freebase.cloud/free-cassandra-cloud-instance). Client setup for MCP: [the Claude
connector walkthrough](https://freebase.cloud/how-to-connect-claude-to-cassandra).

---

## CQL traps, in the order they usually bite

1. **`ALLOW FILTERING` is not a hint, it is a confession.** It tells the coordinator to read rows it
   cannot address and discard most of them. On one node during development it returns instantly. On
   a cluster with real data it is a full scan. If a query needs it, the correct fix is a table.
2. **Secondary indexes are not the relational kind.** They are local to each node, so a query using
   one fans out to every node and waits for the slowest. Occasionally right for a low-cardinality
   column inside a known partition. Usually a lookup table is right instead.
3. **`BATCH` is not a performance feature.** An unlogged batch spanning partitions makes one
   coordinator responsible for writes belonging to many nodes, which is slower than sending them
   separately. A logged batch adds a durability write on top. Batches are for atomicity within a
   single partition — that is the whole use case.
4. **Writing `null` creates a tombstone.** So does deleting, and so does overwriting a collection
   column wholesale. Tombstones live until `gc_grace_seconds` passes and a compaction removes them,
   and reads have to skip past them. A queue-shaped table — insert, read, delete — is the classic way
   to build something that gets slower every day.
5. **`IF NOT EXISTS` and `IF` conditions are Paxos.** Lightweight transactions take four round trips
   between replicas. Correct, occasionally necessary, and not something to put on a hot path.
6. **`ORDER BY` can only follow the clustering order.** You are choosing, at `CREATE TABLE` time, the
   one order the rows will ever be returned in. Both directions are free; anything else is another
   table.
7. **`TTL` is per column value, not per row.** Rows with all values expired disappear, but a row
   with one non-TTL'd column keeps a shell behind. Set TTL consistently at insert time.

---

## FAQ

**Will the CQL here run on real Cassandra?**
Yes. It is CQL 3.4 against Cassandra 4.1, with no vendor extensions. It should also run on Astra and
mostly on Keyspaces, though Keyspaces does not implement everything.

**What replication factor do the examples use?**
`SimpleStrategy` with `replication_factor: 1`, because that is what a single instance can honour.
`schema.cql` says so in a comment right above the statement, along with what to change for a real
cluster: `NetworkTopologyStrategy` and an RF per datacentre. Copying the dev keyspace definition into
production is the mistake this note exists to prevent.

**Can I use `cqlsh` or the DataStax drivers against freebase.cloud?**
[The Cassandra engine there](https://freebase.cloud/free-cassandra-cloud-instance) is reached over HTTP
and MCP rather than an open port 9042 — the CQL
dialect is what carries over, not the binary protocol. If exercising the driver itself is the
objective, a local container is the right tool.

**How much data should I load?**
Enough to make the model real; not enough to draw performance conclusions. [Free tiers
here](https://freebase.cloud) suit development, prototyping and small production workloads.

**Is Cassandra the right choice for my project?**
If you are asking, probably not yet. Cassandra pays off when a single node genuinely cannot hold the
write volume, or when you need multi-region writes with no primary. Below that, its constraints cost
more than its guarantees are worth.

---

## Sources and further reading

- [Apache Cassandra 4.1 documentation](https://cassandra.apache.org/doc/4.1/) — the data modelling and CQL sections
- [Model Context Protocol](https://modelcontextprotocol.io)
- [Free Cassandra cloud instance](https://freebase.cloud/free-cassandra-cloud-instance)
- [Connecting Claude to Cassandra](https://freebase.cloud/how-to-connect-claude-to-cassandra)

---

freebase.cloud is an independent service and is not affiliated with the Apache Software Foundation,
DataStax, IBM, Amazon Web Services, ScyllaDB, or Instaclustr. Apache Cassandra is a trademark of the
Apache Software Foundation.
