# Example report

A shortened report for a made-up PostgreSQL audit `demo-pg-20261214T073550Z`
of a demo shop database. Every name is invented. It shows the shape, not a
complete set of findings: a real report has a row for every finding the
thresholds produce.

## `reports/summary.md`

```markdown
# Audit report: demo-pg-20261214T073550Z

PostgreSQL 16.16 · audit demo-pg-20261214T073550Z · collected 2026-12-14T07:35:50Z

## Run health

12 of 14 metrics ok, 1 failed, 0 rejected, 1 skipped.

- pg-top-queries: failed, `relation "pg_stat_statements" does not exist`
  (the extension is not created in this database).
- pg-security-roles.superuser: skipped, the audit account has pg_monitor only.

## Findings

| id | severity | finding | evidence | impact | fix |
|---|---|---|---|---|---|
| F1 | high | Extra login superuser `app_admin` | pg-security-roles: app_admin rolsuper=true, rolcanlogin=true | Anyone with its password bypasses every permission check | text, see below |
| F2 | medium | `order_events` is 46.7 % dead rows and was never vacuumed | pg-dead-tuples: n_dead_tup 70000, n_live_tup 80000, dead_pct 46.7, last_vacuum null, last_autovacuum null | Table and scans grow; probably autovacuum is disabled for this table (inference) | fixes/02-vacuum-order-events.sql |
| F3 | medium | Duplicate index on `customers(email)` | pg-duplicate-indexes: customers_email_idx, customers_email_idx2, 2818048 bytes together; pg-unused-indexes: customers_email_idx idx_scan 0 | Every write to customers maintains two identical indexes | fixes/01-drop-duplicate-customers-email-index.sql |
| F4 | medium | `orders` is read by sequential scans only | pg-missing-indexes: seq_scan 61, idx_scan 0, avg_rows_per_seq_scan 196721, n_live_tup 200000 | Each scan reads the whole table; which column needs an index is not in the data | fixes/03-index-orders-candidate.sql |
| F5 | medium | `orders` has no primary key | pg-tables-without-pk: orders est_rows 200000 | No row identity for logical replication or tools | fixes/04-orders-primary-key.sql |
| F6 | info | `orders_created_at_idx` shows no scans | pg-unused-indexes: idx_scan 0, index_bytes 8093696, stats_reset null | Counter age unknown, so not graded | none |

F1, as text: revoke superuser from `app_admin` once its owner confirms what it
needs (`ALTER ROLE app_admin NOSUPERUSER;`, run as a superuser). Rollback:
`ALTER ROLE app_admin SUPERUSER;`. Whether a password is set is not visible to
this audit account.

## What is fine

- Replication: standalone, no slots (pg-replication).
- Connections at 2.0 % of max_connections (pg-connections).
- Wraparound: highest xid_age 41 (pg-wraparound-age).
- Cache hit ratio 99.97 % for the application database (pg-cache-hit-ratio).
- No session idle in transaction past 5 minutes; the longest is 116 s (pg-long-sessions).

## Changes since previous audit

Skipped: no earlier audit of profile `demo-pg`.

## Cannot tell from the data

- Statement statistics: pg-top-queries failed, so F4 cannot name the query or
  column.
- Login roles without a password: pg-security-roles.superuser was skipped.
- Counter age: stats_reset is null in pg-unused-indexes and pg-cache-hit-ratio,
  so F6 stays at info and the hit ratio may cover only a short period.
- Whether autovacuum is disabled on order_events: the per-table setting is not
  in the data (inference from last_autovacuum being null).
```

## `reports/fixes/01-drop-duplicate-customers-email-index.sql`

```sql
-- finding:       F3 Duplicate index on customers(email)
-- audit:         demo-pg-20261214T073550Z
-- evidence:      pg-duplicate-indexes: customers_email_idx, customers_email_idx2 (2818048 bytes together);
--                pg-unused-indexes: customers_email_idx idx_scan 0, stats_reset null
-- risk:          DROP INDEX CONCURRENTLY does not block reads or writes, but waits for transactions
--                that use the table. Queries that named customers_email_idx in a hint or a
--                monitoring rule lose it; customers_email_idx2 serves the same lookups.
-- preconditions: run the two queries below and check the results first.
-- rollback:      CREATE INDEX CONCURRENTLY customers_email_idx ON public.customers (email);
-- run as:        a role allowed to change the schema, not the audit account

-- Must run outside a transaction block: no BEGIN, and autocommit on in the client.
SET lock_timeout = '5s';

-- 1. Both indexes still exist and are identical:
SELECT indexrelid::regclass, indisvalid, pg_get_indexdef(indexrelid)
  FROM pg_index
 WHERE indrelid = 'public.customers'::regclass;

-- 2. The copy being kept is the one in use (idx_scan should be above 0 for customers_email_idx2):
SELECT indexrelname, idx_scan FROM pg_stat_user_indexes
 WHERE relname = 'customers' AND indexrelname IN ('customers_email_idx', 'customers_email_idx2');

-- Enable deliberately after the checks:
-- DROP INDEX CONCURRENTLY public.customers_email_idx;
```
