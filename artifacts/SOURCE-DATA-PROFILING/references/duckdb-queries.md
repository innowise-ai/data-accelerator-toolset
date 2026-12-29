# Profiling queries for DuckDB

The queries behind the checks in [SKILL.md](../SKILL.md), written for a small
purchasing extract: `suppliers.csv`, `orders.csv` and one `order_lines_<month>.csv`
per month. Replace the table and column names, the delimiters and the formats
with what the source shows. Every block was run in this order on a synthetic
extract with known defects, with DuckDB 2.0; [1.x differs in one
option](#lines-the-parser-rejects).

Contents: [running safely](#run-them-without-printing-the-data) ·
[bytes](#bytes-before-the-engine) · [rejected lines](#lines-the-parser-rejects) ·
[views](#one-view-per-table-every-column-as-text) ·
[all columns](#every-column-at-once) · [dates](#dates-and-where-the-format-switches) ·
[amounts](#amounts) · [keys](#keys-and-duplicates) · [codes](#code-columns) ·
[lengths](#truncated-text) · [orphans](#orphans) ·
[completeness](#missing-days-trailers-and-deletes) ·
[personal data](#columns-that-hold-personal-data)

## Run them without printing the data

Put the statements in a script and print results through one function. DuckDB's
error messages quote the source: a CSV error carries the original line and a cast
error carries the value, so an uncaught exception puts a customer's row in the
agent's context. The function prints the kind of error and the line number only.

```python
import re
import duckdb

con = duckdb.connect()  # in memory: views over the files, no copy of the data

def run(name, sql):
    print(f"-- {name}")
    try:
        cursor = con.execute(sql)
        print([column[0] for column in cursor.description or []])
        for row in cursor.fetchmany(200):
            print(row)
    except duckdb.Error as error:
        line = re.search(r"on Line: (\d+)", str(error))
        print("failed:", type(error).__name__, "line", line.group(1) if line else "unknown")
```

Set the limits first. An aggregation that does not fit in memory spills to
`temp_directory`, and the spill files hold source values, so the directory needs
the same access rules as the landing files, without being inside them.

```sql
SET memory_limit = '4GB';
SET temp_directory = 'profiling_tmp';
SET preserve_insertion_order = false;
```

`mask` turns a value into its shape: every digit becomes `9`, every run of letters
becomes `A`, every whitespace character becomes `·`, and punctuation stays.
`Müller GmbH 12` is shown as `A·A·99`, and `1.234,56-` as `9.999,99-`. Shapes are
enough to see formats, padding and trailing spaces.

```sql
CREATE MACRO mask(v) AS
    regexp_replace(regexp_replace(regexp_replace(
        v, '\p{N}', '9', 'g'), '[\p{L}\p{M}]+', 'A', 'g'), '\s', '·', 'g');
```

Two convenient commands print real values and are left out for that reason:
`SUMMARIZE` returns the minimum, maximum and quartiles of every column, and
`FROM table LIMIT 10` returns rows.

## Bytes, before the engine

These stream the file and print no content. They run in any POSIX shell,
including Git Bash.

```bash
for f in landing/*.csv; do
  bom=$(head -c 3 "$f" | od -An -tx1 | tr -d ' \n')
  if iconv -f UTF-8 -t UTF-8 "$f" > /dev/null 2>&1; then utf8=yes; else utf8=no; fi
  cr=$(tr -cd '\r' < "$f" | wc -c)
  c1=$(LC_ALL=C grep -a -c $'[\x80-\x9f]' "$f")
  echo "$f bom=$([ "$bom" = efbbbf ] && echo yes || echo no) utf8=$utf8 lines=$(wc -l < "$f") cr=$cr bytes80_9f=$c1"
done
```

`cr` equal to `lines` means Windows line endings, zero means Unix, and anything
between means the file was assembled from both.

`bytes80_9f` matters only where `utf8=no`. Those bytes are control characters in
Latin-1 and printable ones (`€`, curly quotes) in Windows-1252, so a file that has
them is Windows-1252, and DuckDB refuses to read it as `latin-1`. Read it through
the `encodings` extension (`INSTALL encodings; LOAD encodings;`, then
`encoding = 'windows-1252-2000'`).

The first, second and last line, masked. When the first two have the same shape
there is no header, and printing "the header" would print a record. A last line
with a different shape is a trailer.

```bash
for f in landing/*.csv; do
  echo "$f"
  { head -n 2 "$f"; tail -n 1 "$f"; } | LC_ALL=C sed -E $'s/[0-9]/9/g; s/[A-Za-z\x80-\xff]+/A/g'
done
```

Once every file is known to have a header, compare the headers. `sed` makes
spaces visible, because DuckDB trims them and the finding would be lost.

```bash
for f in landing/*.csv; do echo "$f: $(head -n 1 "$f" | tr -d '\r' | sed 's/ /·/g')"; done
```

## Lines the parser rejects

Read each file alone, with its options stated. Three details decide whether the
count is right:

- **Pass `quote` and `escape` explicitly.** Left to detection, DuckDB may settle
  on "no quoting" for a file with broken quotes. It then reports no errors and
  leaves the quote characters inside the values.
- **Count the columns, not only the rows.** `count(*)` alone never decodes the
  text, so a Latin-1 file read as UTF-8 comes back with every row and no
  rejects. `count(COLUMNS(*))` forces every value to be read.
- **Count distinct lines.** One short line is recorded once per missing column.

```sql
SELECT count(*) AS rows_read, count(COLUMNS(*))
FROM read_csv('landing/orders.csv',
    all_varchar = true, header = true, delim = ';', quote = '"', escape = '"',
    store_rejects = true, rejects_line_size_limit = 1,
    rejects_table = 'orders_rejects', rejects_scan = 'orders_scans');

SELECT error_type, count(DISTINCT line) AS lines, min(line) AS first_line, max(line) AS last_line
FROM orders_rejects GROUP BY error_type;

SELECT count(*) AS rows_read, count(COLUMNS(*))
FROM read_csv('landing/suppliers.csv',
    all_varchar = true, header = true, delim = ';', quote = '"', escape = '"',
    store_rejects = true, rejects_line_size_limit = 1,
    rejects_table = 'suppliers_rejects', rejects_scan = 'suppliers_scans');

SELECT error_type, count(DISTINCT line) AS lines FROM suppliers_rejects GROUP BY error_type;

SELECT count(*) AS rows_read, count(COLUMNS(*))
FROM read_csv('landing/order_lines_2024-06.csv',
    all_varchar = true, header = true, delim = ',', quote = '"', escape = '"',
    store_rejects = true, rejects_line_size_limit = 1,
    rejects_table = 'lines_rejects', rejects_scan = 'lines_scans');

SELECT error_type, count(DISTINCT line) AS lines, min(line) AS first_line, max(line) AS last_line
FROM lines_rejects GROUP BY error_type;
```

The rejects tables have a `csv_line` column with the original line. Never select
it. `rejects_line_size_limit = 1` keeps one character of it and exists from
DuckDB 2.0; on 1.x remove the option and rely on not selecting the column.

`null_padding = true` makes short lines load instead of being rejected, which
turns a trailer into a data row. Leave it off while profiling.

## One view per table, every column as text

The rejected lines are counted by now, so the views may skip them with
`ignore_errors`. `union_by_name` matches columns of the monthly files by name,
ignoring case. Without it the first file decides the columns: one that is missing
from a later file stops the query, and one that a later file adds is dropped
without a message. DuckDB does not combine
`union_by_name` with a rejects table, which is the other reason the previous step
reads file by file.

```sql
CREATE VIEW suppliers AS
SELECT * FROM read_csv('landing/suppliers.csv',
    all_varchar = true, header = true, delim = ';', quote = '"', escape = '"',
    encoding = 'latin-1', ignore_errors = true);

CREATE VIEW orders AS
SELECT * FROM read_csv('landing/orders.csv',
    all_varchar = true, header = true, delim = ';', quote = '"', escape = '"',
    ignore_errors = true);

CREATE VIEW order_lines AS
SELECT *, parse_filename(filename) AS source_file
FROM read_csv('landing/order_lines_*.csv',
    all_varchar = true, header = true, delim = ',', quote = '"', escape = '"',
    union_by_name = true, filename = true, ignore_errors = true);
```

Rows and filled values per file show where a column appears, disappears or
changes its name:

```sql
SELECT source_file, count(*) AS rows_read,
       count(COLUMNS(* EXCLUDE (filename, source_file)))
FROM order_lines GROUP BY source_file ORDER BY source_file;
```

A view parses the files again for every query. When tens of gigabytes make that
too slow, write each view once to Parquet, still as text, and point the views at
it. That is a second copy of the source's personal data: ask first, keep it under
the same access rules as the landing files, and delete it at the end.

## Every column at once

`UNPIVOT` turns a table into one row per filled cell, so one query covers all the
columns. Empty fields are already null here and do not appear, which is why
`filled` is compared with the row count.

```sql
CREATE VIEW orders_cells AS
FROM (UNPIVOT (FROM orders) ON COLUMNS(*) INTO NAME col VALUE v);

CREATE VIEW suppliers_cells AS
FROM (UNPIVOT (FROM suppliers) ON COLUMNS(*) INTO NAME col VALUE v);

SELECT c.column_name AS col,
       (SELECT count(*) FROM orders) - coalesce(p.filled, 0) AS empty,
       coalesce(p.filled, 0) AS filled,
       p.approx_distinct, p.padded, p.min_len, p.max_len
FROM (DESCRIBE orders) c
LEFT JOIN (
    SELECT col, count(*) AS filled, approx_count_distinct(v) AS approx_distinct,
           count(*) FILTER (v <> trim(v)) AS padded,
           min(length(v)) AS min_len, max(length(v)) AS max_len
    FROM orders_cells GROUP BY col
) p ON p.col = c.column_name;
```

A column with no filled cells is empty, and one with a single distinct value is
constant. `approx_distinct` is an estimate: use it to choose key candidates and
code columns, never to state that a key is unique.

Null tokens and placeholders come from a fixed list, so the token itself is safe
to print:

```sql
SELECT col, v AS token, count(*) AS cells
FROM orders_cells
WHERE upper(trim(v)) IN ('NULL', '\N', 'N/A', 'NA', 'NONE', 'NAN', '-', '?', 'UNKNOWN',
                         '0000-00-00', '1900-01-01', '9999-12-31', '-1', '0')
GROUP BY ALL ORDER BY col, cells DESC;
```

The list finds only what is on it. The most frequent values of a column find the
rest: a placeholder is one value far ahead of the next. They are printed as
shapes, because in a name column the most frequent value can be a person.

```sql
SELECT mask(v) AS shape, cells
FROM (SELECT v, count(*) AS cells FROM suppliers_cells WHERE col = 'SUPPLIER_NAME' GROUP BY v)
ORDER BY cells DESC LIMIT 5;
```

The shapes of every column are the most useful single result of the profile:

```sql
SELECT col, shape, cells
FROM (SELECT col, mask(v) AS shape, count(*) AS cells FROM orders_cells GROUP BY ALL)
QUALIFY row_number() OVER (PARTITION BY col ORDER BY cells DESC) <= 6
ORDER BY col, cells DESC;
```

## Dates, and where the format switches

Classify by pattern, then parse each class with its own format. `try_strptime`
returns null where `strptime` would stop with the value in the error message.
An Excel serial number counts days from 1899-12-30.

```sql
CREATE VIEW order_dates AS
SELECT PO_ID, AMOUNT, fmt,
       CASE fmt
           WHEN 'dd.MM.yyyy' THEN try_strptime(ORDER_DATE, '%d.%m.%Y')::DATE
           WHEN 'yyyy-MM-dd' THEN try_strptime(ORDER_DATE, '%Y-%m-%d')::DATE
           WHEN 'excel serial' THEN DATE '1899-12-30' + TRY_CAST(ORDER_DATE AS INTEGER)
       END AS order_date
FROM (
    SELECT *, CASE
        WHEN regexp_full_match(ORDER_DATE, '\d{2}\.\d{2}\.\d{4}') THEN 'dd.MM.yyyy'
        WHEN regexp_full_match(ORDER_DATE, '\d{4}-\d{2}-\d{2}') THEN 'yyyy-MM-dd'
        WHEN regexp_full_match(ORDER_DATE, '\d{5}') THEN 'excel serial'
        ELSE 'other' END AS fmt
    FROM orders
);

SELECT fmt, count(*) AS cells, count(*) - count(order_date) AS unparsed,
       min(order_date) AS first_day, max(order_date) AS last_day
FROM order_dates GROUP BY fmt ORDER BY first_day;
```

Ranges that meet at one day are a switch, and the day is a fact for the contract.
Overlapping ranges mean two writers.

`99.99.9999` does not say which part is the day. A first part above 12 proves
day-first, a second part above 12 proves month-first, both above 12 in different
rows prove a mixture, and neither leaves a question for the source:

```sql
SELECT count(*) FILTER (TRY_CAST(split_part(ORDER_DATE, '.', 1) AS INTEGER) > 12) AS first_over_12,
       count(*) FILTER (TRY_CAST(split_part(ORDER_DATE, '.', 2) AS INTEGER) > 12) AS second_over_12
FROM orders WHERE regexp_full_match(ORDER_DATE, '\d{2}\.\d{2}\.\d{4}');
```

## Amounts

Crossing the number format with the date format shows whether both switched on
the same day, which points at a system change rather than at dirty rows.

```sql
SELECT fmt, CASE
           WHEN regexp_full_match(AMOUNT, '[-+]?\d{1,3}[.,]\d{3}-?') THEN 'ambiguous'
           WHEN regexp_full_match(AMOUNT, '[-+]?[\d.]*,\d+-?') THEN 'decimal comma'
           WHEN regexp_full_match(AMOUNT, '[-+]?[\d,]*\.\d+-?') THEN 'decimal dot'
           WHEN regexp_full_match(AMOUNT, '[-+]?\d+-?') THEN 'integer'
           ELSE 'other' END AS number_format,
       count(*) AS cells,
       count(*) FILTER (AMOUNT LIKE '%-') AS trailing_minus,
       count(*) FILTER (AMOUNT LIKE '-%') AS leading_minus
FROM order_dates WHERE AMOUNT IS NOT NULL
GROUP BY ALL ORDER BY fmt, cells DESC;
```

`1.234` is ambiguous: one thousand two hundred and thirty-four, or one and a bit.
The other rows of the same file and period decide it.

## Keys and duplicates

Compare three counts for a key: rows, distinct values as written, and distinct
values after normalising. `GROUP BY` is exact and spills to disk.

```sql
CREATE MACRO norm_id(v) AS ltrim(trim(v), '0');

SELECT count(*) AS rows_read, count(DISTINCT SUPPLIER_ID) AS ids_as_written,
       count(DISTINCT norm_id(SUPPLIER_ID)) AS ids_normalised
FROM suppliers;

SELECT mask(SUPPLIER_ID) AS shape, count(*) AS ids
FROM suppliers GROUP BY shape ORDER BY ids DESC;
```

Stripping zeros is a guess about the source: `0012` and `12` can be two suppliers.
Look at the rows the normalised ID brings together before proposing it.

```sql
SELECT count(*) AS ids_on_several_rows,
       count(*) FILTER (names > 1) AS with_different_names
FROM (SELECT norm_id(SUPPLIER_ID) AS id, count(DISTINCT trim(SUPPLIER_NAME)) AS names
      FROM suppliers GROUP BY id HAVING count(*) > 1);
```

For a transaction table, count the surplus rows and say where the copies sit:

```sql
SELECT count(*) AS keys, sum(copies) - count(*) AS surplus_rows, max(copies) AS most_copies,
       count(*) FILTER (files = copies) AS every_copy_in_its_own_file
FROM (SELECT PO_ID, LINE_NO, count(*) AS copies, count(DISTINCT source_file) AS files
      FROM order_lines GROUP BY PO_ID, LINE_NO)
WHERE copies > 1;
```

Which columns differ between the copies of one key decides what the copies are.
Nothing differs in a re-sent row, only a load timestamp differs in a repeated
period, and a business column differs in a correction.

```sql
SELECT count_if(COLUMNS(* EXCLUDE (PO_ID, LINE_NO)))
FROM (
    SELECT PO_ID, LINE_NO,
           min(COLUMNS(* EXCLUDE (PO_ID, LINE_NO, filename, source_file)))
             IS DISTINCT FROM
           max(COLUMNS(* EXCLUDE (PO_ID, LINE_NO, filename, source_file)))
    FROM (SELECT * EXCLUDE (NET_AMOUNT, net_amount_doc),
                 coalesce(NET_AMOUNT, net_amount_doc) AS net_amount FROM order_lines)
    GROUP BY PO_ID, LINE_NO HAVING count(*) > 1
);
```

`min` and `max` ignore nulls, so a column filled in one copy and empty in the
other is not counted here. A column added by drift is exactly that case, and the
per-file counts above already show it.

## Code columns

Values are worth printing for a code column, because the spellings are the
finding. Do it only for a column that has few distinct values and holds no
personal attribute, and show rare values as shapes: a value that occurs twice may
be something typed into the wrong field.

```sql
SELECT CASE WHEN cells >= 10 THEN '"' || v || '"' ELSE mask(v) END AS written_as,
       sum(cells) AS cells
FROM (SELECT CURRENCY AS v, count(*) AS cells FROM orders WHERE CURRENCY IS NOT NULL GROUP BY v)
GROUP BY written_as ORDER BY cells DESC;
```

## Truncated text

Text cut at a field length piles up at the maximum. Compare the rows at the
longest length with the rows at the next length below it:

```sql
SELECT col, len AS max_len, cells AS at_max, next_len, at_next
FROM (
    SELECT col, len, cells,
           lag(len) OVER (PARTITION BY col ORDER BY len) AS next_len,
           lag(cells) OVER (PARTITION BY col ORDER BY len) AS at_next,
           row_number() OVER (PARTITION BY col ORDER BY len DESC) AS rn
    FROM (SELECT col, length(v) AS len, count(*) AS cells FROM suppliers_cells GROUP BY ALL)
) WHERE rn = 1 ORDER BY at_max DESC;
```

Natural text thins out towards its longest value. A free-text column with more
rows at the maximum than just below it, or with a round maximum such as 35 or 40
far above the next length, was cut. A fixed-length code piles up there too and is
not a finding.

## Orphans

Count the empty foreign keys apart from the orphans, and count orphans before and
after normalising. The difference is the size of the ID problem, not of the
missing data.

```sql
SELECT count(*) AS child_rows,
       count(*) FILTER (o.SUPPLIER_ID IS NULL) AS no_reference,
       count(*) FILTER (o.SUPPLIER_ID IS NOT NULL AND NOT EXISTS (
           FROM suppliers s WHERE s.SUPPLIER_ID = o.SUPPLIER_ID)) AS orphans_as_written,
       count(*) FILTER (o.SUPPLIER_ID IS NOT NULL AND NOT EXISTS (
           FROM suppliers s WHERE norm_id(s.SUPPLIER_ID) = norm_id(o.SUPPLIER_ID))) AS orphans_normalised
FROM orders o;
```

Then place the orphans in time or by file. All of them in the oldest period is an
archive cutoff; an even spread is a real loss or a wrong key.

```sql
SELECT source_file, count(*) AS child_rows, count(*) FILTER (NOT EXISTS (
           FROM orders o WHERE o.PO_ID = l.PO_ID)) AS orphans
FROM order_lines l GROUP BY source_file ORDER BY source_file;
```

## Missing days, trailers and deletes

Working days without a row between the first and the last day. Take public
holidays off the list by hand, with the calendar of the country the source runs
in.

```sql
WITH days AS (
    SELECT unnest(generate_series(min(order_date), max(order_date), INTERVAL 1 DAY))::DATE AS day
    FROM order_dates
)
SELECT day FROM days
WHERE isodow(day) < 6 AND day NOT IN (SELECT order_date FROM order_dates WHERE order_date IS NOT NULL)
ORDER BY day;
```

A trailer states a count. Compare it with the rows that were read, and expect it
to include the header or itself. The file is read as one column by naming a
delimiter that does not occur in it.

```sql
SELECT t.declared, r.data_rows, t.declared - r.data_rows AS difference
FROM (SELECT regexp_extract(line, '^TOTAL,(\d+)$', 1)::BIGINT AS declared
      FROM read_csv('landing/order_lines_2024-06.csv', columns = {'line': 'VARCHAR'},
          auto_detect = false, header = false, delim = e'\x01', quote = '', escape = '')
      WHERE regexp_matches(line, '^TOTAL,\d+$')) t,
     (SELECT count(*) AS data_rows FROM order_lines
      WHERE source_file = 'order_lines_2024-06.csv') r;
```

When each delivery repeats the previous period, a row that is absent from the
repeat was deleted at the source without a flag. Restrict the comparison to the
period both files cover, or every row outside the overlap looks deleted.

```sql
WITH l AS (
    SELECT l.PO_ID, l.LINE_NO, date_trunc('month', d.order_date) AS order_month,
           strptime(regexp_extract(l.source_file, '\d{4}-\d{2}'), '%Y-%m')::DATE AS file_month
    FROM order_lines l JOIN order_dates d USING (PO_ID)
)
SELECT a.file_month, count(*) AS absent_from_next_file
FROM l a
WHERE a.order_month = a.file_month
  AND a.file_month < (SELECT max(file_month) FROM l)
  AND NOT EXISTS (FROM l b WHERE b.PO_ID = a.PO_ID AND b.LINE_NO = a.LINE_NO
                    AND b.file_month = a.file_month + INTERVAL 1 MONTH)
GROUP BY a.file_month ORDER BY a.file_month;
```

## Columns that hold personal data

Search the values, not only the names, and return counts. A free-text column with
a few e-mail addresses in it is the case a name search misses.

```sql
SELECT col, count(*) AS filled,
       count(*) FILTER (regexp_matches(v, '[^@\s]+@[^@\s]+\.[A-Za-z]{2,}')) AS email,
       count(*) FILTER (regexp_full_match(replace(v, ' ', ''), '[A-Z]{2}\d{2}[A-Z0-9]{11,30}')) AS iban,
       count(*) FILTER (regexp_full_match(v, '\+?[\d ()/.-]{9,20}')
                        AND length(regexp_replace(v, '\D', '', 'g')) BETWEEN 9 AND 15) AS phone_like
FROM suppliers_cells GROUP BY col
HAVING email + iban + phone_like > 0 ORDER BY col;
```

`phone_like` also matches long numeric IDs. It selects columns to look at, and the
column's name and shapes decide.
