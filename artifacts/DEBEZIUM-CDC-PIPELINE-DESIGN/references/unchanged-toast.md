# Unchanged TOAST values: a position per large column

With PostgreSQL's default replica identity, an update that does not change a
TOASTed column carries a placeholder instead of its value. The placeholder means
"unchanged since this key's previous change", so the value to keep is the one
from the newest event that did carry it, whichever batch that event arrived in.
`REPLICA IDENTITY FULL` removes the problem at the source; this is the
alternative when the source's owner will not set it.

## The shape

Each large column gets its own order next to it, here `notes` and
`notes_order`. The row's `src_order` decides the ordinary columns and the delete
flag; `notes_order` decides `notes`. They differ when the newest event for a key
carries the placeholder, or when an older event with a real value arrives after
a newer one without.

Text, `json`, `jsonb` and `xml` columns receive the placeholder as text, which
the comparison below matches. `bytea` columns receive it as bytes (with
`binary.handling.mode=bytes` and the JSON converter, the base64 string
`X19kZWJleml1bV91bmF2YWlsYWJsZV92YWx1ZQ==` for the default placeholder), and
array columns as an array built from it. Match those forms explicitly if you
apply this to such columns, or prefer `REPLICA IDENTITY FULL` for those tables.
Match the placeholder the connector actually uses
(`unavailable.value.placeholder`).

## The merge

```sql
MERGE INTO replica.customers t
USING (
    SELECT ranked.id, ranked.name, ranked.email, ranked.op, ranked.src_order,
           n.notes, n.notes_order
    FROM (
        SELECT e.*,
               ROW_NUMBER() OVER (PARTITION BY e.id ORDER BY e.src_order DESC) AS rn
        FROM raw.customers_events e
        WHERE e.batch_id = :batch_id
          AND e.op IN ('c', 'r', 'u', 'd')
    ) ranked
    LEFT JOIN (
        -- per key, the newest event in the batch that carries a real value
        SELECT id, notes, src_order AS notes_order
        FROM (
            SELECT e.id, e.notes, e.src_order,
                   ROW_NUMBER() OVER (PARTITION BY e.id ORDER BY e.src_order DESC) AS rn
            FROM raw.customers_events e
            WHERE e.batch_id = :batch_id
              AND e.op IN ('c', 'r', 'u')
              AND e.notes IS DISTINCT FROM '__debezium_unavailable_value'
        ) x
        WHERE rn = 1
    ) n ON n.id = ranked.id
    WHERE ranked.rn = 1
) s
ON t.id = s.id
WHEN MATCHED AND s.src_order > t.src_order AND s.op = 'd' THEN UPDATE SET
    is_deleted = TRUE, src_order = s.src_order
WHEN MATCHED AND s.src_order > t.src_order THEN UPDATE SET
    name = s.name, email = s.email, is_deleted = FALSE, src_order = s.src_order,
    notes       = CASE WHEN s.notes_order > COALESCE(t.notes_order, '') THEN s.notes       ELSE t.notes       END,
    notes_order = CASE WHEN s.notes_order > COALESCE(t.notes_order, '') THEN s.notes_order ELSE t.notes_order END
WHEN MATCHED AND s.notes_order > COALESCE(t.notes_order, '') THEN UPDATE SET
    notes = s.notes, notes_order = s.notes_order
WHEN NOT MATCHED THEN INSERT (id, name, email, notes, is_deleted, src_order, notes_order)
    VALUES (s.id, s.name, s.email, s.notes, s.op = 'd', s.src_order, s.notes_order);
```

What each part is for:

- **The inner query skips placeholders, not nulls.** `IS DISTINCT FROM` keeps a
  real null, which is a value the column was set to.
- **The second matched branch compares the column's order, not the row's.** In
  a batch with an update at 20 that sets `notes` and one at 30 that does not,
  the row takes 30's columns and `notes` takes 20's value. If the target's
  `notes` came from an event newer than 20, it stays.
- **The third matched branch runs when the row's guard rejects the event.** An
  update at 30 with the placeholder for a key the target has not seen inserts
  the row with `notes` null and `notes_order` null; a create at 10 that arrives
  later is older than the row but is the only real value of `notes`, so this
  branch applies it.
- **A key inserted without a real value holds null in `notes`** until an event
  with one arrives. Readers who must not see that state can filter on
  `notes_order IS NOT NULL`.

Add a column and its order for each large column, with its own subquery or a
single subquery that ranks each column separately. The cases in the skill's
"Prove it" section, test 9, were run on DuckDB 2.0 against this merge with
`src_order` built as epoch, phase and zero-padded position.
