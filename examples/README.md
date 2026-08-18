# examples

A parcel-tracking data model, derived from its access patterns and then written down.

Read them in this order:

1. **`partition_design.md`** — the six questions the application asks, the arithmetic that sizes
   each partition, the designs that were rejected and why. This is the artefact; the CQL is its
   output.
2. **`schema.cql`** — keyspace, five tables, seed rows. Every table's `comment` names the question
   it answers.
3. **`access_patterns.cql`** — every query the application is permitted to run, each annotated with
   the partition it addresses.
4. **`apply_cql.mjs`** — Node 18+, zero dependencies, runs either CQL file over MCP.

## Setup

```bash
export FREEBASE_MCP_URL="https://freebase.cloud/api/mcp/YOUR_TOKEN"
export FREEBASE_CONN="parcels"
```

Create a Cassandra session at
[freebase.cloud](https://freebase.cloud/free-cassandra-cloud-instance), then **Settings → MCP → New
Token**. The token forms part of the URL path, so there is no header and no secret to pass around
separately — treat the whole URL as the credential.

## Running

```bash
node apply_cql.mjs schema.cql --dry-run
node apply_cql.mjs schema.cql
node apply_cql.mjs --list
node apply_cql.mjs access_patterns.cql --queries-only
```

`--queries-only` filters to `SELECT` statements, so you can run the query file repeatedly without
re-inserting the example writes at the bottom of it.

If a statement fails, the script stops, prints the statement, and tells you its index. There is no
rollback in CQL — statements before the failure have already applied — so resume with:

```bash
node apply_cql.mjs schema.cql --from 7
```

That behaviour is deliberate and worth internalising: applying a schema file to Cassandra is not
atomic, and any migration tooling that pretends otherwise is lying to you.

## What to look at, in order

**The partition key of every table.** `SELECT table_name, column_name, kind, position FROM
system_schema.columns WHERE keyspace_name = 'logistics'` (the last query in `access_patterns.cql`)
prints them. `kind` is `partition_key`, `clustering`, `static` or `regular`. On any schema you have
inherited, this is the first query to run.

**The bucketing on `scans_by_facility_hour`.** `hour_bucket` is supplied by the writer, not derived
by the database. That is the load-bearing decision in the whole model: without it, the busiest
facility owns a partition that grows forever on three replicas, and no amount of adding nodes helps.

**The two `ALLOW FILTERING` mentions.** Both are in comments, both describe a query somebody will
eventually want, and both point at the table that exists to serve it properly.

**`TimeWindowCompactionStrategy` on the hourly table.** Time-bucketed, append-only, TTL'd data
should not be compacted with the default size-tiered strategy. TWCS lets whole SSTables expire at
once instead of compacting expired rows away one at a time.

## Trying to break it

Useful things to attempt against your own instance, because the error messages teach the model:

```cql
-- Rejected: partition key not fully specified
SELECT * FROM logistics.scans_by_facility_hour WHERE facility_id = 'HUB-LEEDS';

-- Rejected: clustering columns must be restricted from the left
SELECT * FROM logistics.exceptions_by_facility_day
WHERE facility_id = 'DEPOT-YORK' AND day_bucket = '2026-08-16'
  AND scanned_at > '2026-08-16 09:00:00+0000';

-- Accepted, and a lesson: adding ALLOW FILTERING to either of the above makes
-- them run. On one node with seed data they return instantly. That is the trap.
```

The second one is the most valuable error message in CQL. Cassandra is telling you the physical
layout cannot answer the question, at the moment you write the query, rather than six months later
when the table is large.

## If you have the connection wired into an assistant

The four tools on this connection are `parcels_query`, `parcels_store`, `parcels_list_tables` and
`parcels_annotate_table`. Things worth asking, once the schema is loaded:

- *"Read partition_design.md, then check every table in the keyspace against the checklist at the
  end of it. Which tables fail, and on which point?"*
- *"I need to answer 'which couriers had more than three exceptions this week'. No new query may use
  ALLOW FILTERING. Propose a table, size its partitions, and tell me which write paths change."*
- *"Annotate each table with the question it answers, taken from its comment."*

The second one is the real exercise. The answer involves a new table, a new write, and a decision
about who owns backfilling it — which is exactly the conversation a Cassandra schema change should
be.

## Adapting it

Nothing here is specific to freebase.cloud beyond the transport. `schema.cql` and
`access_patterns.cql` run unchanged in `cqlsh` against Apache Cassandra 4.x, and mostly unchanged on
CQL-compatible services. The one thing to change before any real deployment is the keyspace
definition — `SimpleStrategy` with `replication_factor: 1` is a development setting, and there is a
comment above it saying so.
