---
name: sql-review
description: "Checklist for reviewing SQL in BigQuery (including Dataform SQLX) and Postgres (including Supabase migrations and RLS): wrong results, cost and latency, and over-engineering. Use when reviewing or optimizing a query, a mart, a migration, or a query embedded in application code, and when asked whether SQL is slow, expensive, or more complex than it needs to be."
---

# SQL review

Review in this order: a wrong number outranks a slow query, and a slow query outranks an elaborate one. Skip
style. Read the schema, the models a query selects from, and the code that calls it, not only the changed lines.

## Wrong results

- Join fan-out: a join to a table that is not unique on the join key, followed by `SUM` or `COUNT`. Name the grain
  of each side. `DISTINCT` or `GROUP BY` added after a join usually hides one.
- `LEFT JOIN` whose right-side column is filtered in `WHERE`: it became an inner join.
- `NULL`: `<>` and `NOT IN` drop or empty the result when a `NULL` is present, `COUNT(col)` skips it, and `SUM`
  over no rows is `NULL`. Prefer `NOT EXISTS`.
- Time: a timestamp cut to a date without a time zone, and `BETWEEN` on timestamps. Ask for half-open ranges
  (`>= start AND < end`) in the business time zone.
- Order: `LIMIT`, `ROW_NUMBER`, or `ARRAY_AGG ... LIMIT 1` without an order that breaks ties gives a different row
  on each run.
- Money in floating point, rounding before summing, and integer division in Postgres.
- `UNION` where rows may legitimately repeat, and `UNION ALL` where they may not.

## Cost and latency: BigQuery

- The filter must reach the partition column as a constant or parameter. A function around the column, or a
  filter that comes from a subquery or join, scans every partition. `LIMIT` does not reduce the bytes billed.
- Named columns only; `SELECT *` bills every column, also inside a CTE or view.
- Filter and aggregate before joining. A CTE referenced several times may be computed each time; a costly one
  belongs in a table.
- Views stacked on views recompute on every read. A mart that screens read is a table, incremental when its
  source is append-mostly, with the incremental filter on the target's partition column.
- `ORDER BY` only at the outermost level, with a `LIMIT` when the result is large.
- Dedup with `QUALIFY ROW_NUMBER() = 1` over a wide partition sorts everything; filter the partition first.
- JavaScript UDFs and regular expressions where a native function does the job.
- In application code: a query per row or per widget, a job on every page load, and non-deterministic functions
  (`CURRENT_TIMESTAMP()`) that defeat the result cache. Every BigQuery job costs around a second before it reads
  anything, so request paths read pre-aggregated or served data.

## Cost and latency: Postgres

- Each predicate and `ORDER BY` on a large table needs an index it can use. A function or cast on the column, a
  type mismatch, or a leading-wildcard `LIKE` disables it. Foreign key columns need their own index.
- `OFFSET` pagination and `COUNT(*)` for a page total grow with the table; ask for keyset pagination.
- A query in a loop (N+1) instead of one join or `= ANY($1)`.
- Migrations: `CREATE INDEX` without `CONCURRENTLY`, a constraint added without `NOT VALID` then `VALIDATE`, a
  rewrite of a large table, or a backfill in the same transaction as the schema change. Each takes a lock that
  blocks writes for the duration.
- RLS: a policy that calls a function per row. Wrap it as `(select auth.uid())` and index the policy's columns.

## Over-engineering

- CTEs or model layers that only rename or pass through, and a view or model with a single consumer.
- `DISTINCT`, `COALESCE`, casts, or `GROUP BY` added just in case, with no row that needs them.
- A self-join or correlated subquery where one window function works, or the reverse.
- Macros, JavaScript, dynamic SQL, flags, or parameters written for a second case that does not exist.
- Partitioning, clustering, materializing, or indexing a table too small to benefit; an index no query uses still
  slows every write.
- An optimization with no stated table size or plan. Ask for the dry-run bytes or `EXPLAIN (ANALYZE, BUFFERS)`
  before accepting complexity bought for speed.

## Findings

Give each finding its file and line, the concrete rows or sizes that make it wrong or costly, the rewritten SQL,
and the trade-off of the rewrite. Label a size or saving as estimated unless a plan or dry-run measured it.
