# Profiling queries for DuckDB

The queries behind the checks in [SKILL.md](../SKILL.md), written for a small
purchasing extract: `suppliers.csv`, `orders.csv` and one `order_lines_<month>.csv`
per month. Replace the table and column names, the delimiters and the formats
with what the source shows. Every block was run in this order with DuckDB 2.0 and
1.5, on synthetic extracts with known defects.

Contents: [running safely](#run-them-without-printing-the-data) ·
[bytes](#bytes-before-the-engine) · [rejected lines](#lines-the-parser-rejects) ·
[views](#one-view-per-table-every-column-as-text) ·
[all columns](#every-column-at-once) · [dates](#dates-and-where-the-format-switches) ·
[amounts](#amounts) · [keys](#keys-and-duplicates) · [codes](#code-columns) ·
[lengths](#truncated-text) · [orphans](#orphans) ·
[completeness](#missing-days-trailers-and-deletes) ·
[personal data](#columns-that-hold-personal-data) ·
[tables and Parquet](#tables-and-parquet)

## Run them without printing the data

Put the statements in a script and print results through one function. DuckDB's
error messages quote the source: a CSV error carries the original line and a cast
error carries the value, so an uncaught exception puts a customer's row in the
agent's context. The function prints the kind of error, the line number and, for
the errors met most often, a fixed label. It also says when it cut a result short,
because part of a list looks the same as all of it.

```python
import csv
import re
import duckdb

con = duckdb.connect()  # in memory: views over the files, no copy of the data

KNOWN = ("Error when sniffing file", "not utf-8 encoded", "not latin-1 encoded", "Out of Memory")

def run(name, sql, limit=200):
    print(f"-- {name}")
    try:
        cursor = con.execute(sql)
        print([column[0] for column in cursor.description or []])
        rows = cursor.fetchmany(limit + 1)
        for row in rows[:limit]:
            print(row)
        if len(rows) > limit:
            print(f"TRUNCATED: more than {limit} rows, narrow the query or raise the limit")
    except duckdb.Error as error:
        line = re.search(r"on Line: (\d+)", str(error))
        label = next((k for k in KNOWN if k.lower() in str(error).lower()), "message withheld")
        print("failed:", type(error).__name__, "|", label, "| line", line.group(1) if line else "unknown")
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
becomes `A`, every whitespace character becomes `·`, and punctuation stays. The
last pattern names the Unicode separators because `\s` covers ASCII only, and a
non-breaking space inside a number is invisible otherwise.
`Müller GmbH 12` is shown as `A·A·99`, and `1.234,56-` as `9.999,99-`. Shapes are
enough to see formats, padding and trailing spaces.

```sql
CREATE MACRO mask(v) AS
    regexp_replace(regexp_replace(regexp_replace(
        v, '\p{N}', '9', 'g'), '[\p{L}\p{M}]+', 'A', 'g'), '[\s\x0B\p{Z}]', '·', 'g');
```

Two convenient commands print real values and are left out for that reason:
`SUMMARIZE` returns the minimum, maximum and quartiles of every column, and
`FROM table LIMIT 10` returns rows.

## Bytes, before the engine

These stream the file and print no content. They are plain POSIX shell, so they
behave the same in `dash`, `bash` and Git Bash. Keep it that way when changing
them: the `$'...'` quoting of bash is not understood by `dash`, where a masking
expression written with it silently stops masking.

```sh
for f in landing/*.csv; do
  bom=$(head -c 3 "$f" | od -An -tx1 | tr -d ' \n')
  if iconv -f UTF-8 -t UTF-8 "$f" > /dev/null 2>&1; then utf8=yes; else utf8=no; fi
  lf=$(LC_ALL=C tr -cd '\n' < "$f" | wc -c | tr -d ' ')
  cr=$(LC_ALL=C tr -cd '\r' < "$f" | wc -c | tr -d ' ')
  c1=$(LC_ALL=C tr -cd '\200-\237' < "$f" | wc -c | tr -d ' ')
  echo "$f first_bytes_are_bom=$([ "$bom" = efbbbf ] && echo yes || echo no) utf8=$utf8 lf=$lf cr=$cr bytes80_9f=$c1"
done
```

`cr` equal to `lf` means Windows line endings, zero means Unix, and anything
between means the file was assembled from both. A file that starts with `ff fe` or
`fe ff`, or has a zero byte after every letter, is UTF-16.

Where `utf8=no`, the bytes narrow the encoding down and do not prove it.
`bytes80_9f` above zero rules out Latin-1, where those bytes are control
characters, and DuckDB refuses to read such a file as `latin-1`. Windows-1252 is
then the usual candidate in Western Europe, but Windows-1250, Windows-1251 and the
DOS code pages use the same bytes for other letters. Zero does not prove Latin-1
either: Cyrillic text in Windows-1251 may contain none, and loads as `Èâàíîâ`
without an error. Treat the result as a candidate until the
[letters it produces](#every-column-at-once) belong to the source's language or
the source confirms it. Everything beyond UTF-8, UTF-16 and Latin-1 needs the
`encodings` extension (`INSTALL encodings; LOAD encodings;`, then for example
`encoding = 'windows-1252-2000'`).

The first, second and last line, masked:

```sh
for f in landing/*.csv; do
  echo "$f"
  { head -n 2 "$f"; tail -n 1 "$f"; } | LC_ALL=C tr '0-9' '[9*]' | LC_ALL=C tr 'A-Za-z\200-\377' '[A*]' | LC_ALL=C tr -s 'A'
done
```

A last line with a different shape is a trailer. Whether the first line is a
header needs positive evidence: the documentation lists the columns, or the first
line has no digit in fields where the second one does. Equal shapes prove nothing,
since a table of names and cities masks to `A;A` with a header and without one,
and different shapes prove nothing, since two records can differ. When the
evidence is missing, ask the user to look, because printing the "header" of a file
that has none prints a record.

List only the files confirmed to have a header, and compare. `sed` makes spaces
visible.

```sh
for f in landing/suppliers.csv landing/orders.csv landing/order_lines_*.csv; do
  echo "$f: $(head -n 1 "$f" | tr -d '\r' | sed 's/ /·/g')"
done
```

## Lines the parser rejects

Read each file alone, with everything stated and nothing detected. Four details
decide whether the counts are right:

- **Name the columns and switch detection off.** The detector gives up on a file
  with a broken quote in its first couple of thousand lines, or settles on "no
  quoting", reports no errors and leaves the quote characters in the values.
  `strict_mode = false`, which the error message suggests, hides the defect too.
- **Count the columns, not only the rows.** `count(*)` alone never decodes the
  text, so a Latin-1 file read as UTF-8 comes back with every row and no rejects.
- **Count distinct lines.** One short line is recorded once per missing column.
- **Read without parallelism when skipping errors.** With `ignore_errors = true`
  and the default parallel reader, DuckDB 1.5 and 2.0 stop returning rows for the
  rest of a scan range after a broken quote, with no error: a 30,000-line test
  file came back as 5,000 rows.

`scan` builds such a read from the header of a file already confirmed to have one.
It is used for the reject counts and for the views, so both see the same data.

```python
def scan(path, delim, encoding="utf-8", rejects=None):
    # For a header outside ASCII in another encoding, or UTF-16, write the names by hand.
    with open(path, encoding="utf-8-sig" if encoding == "utf-8" else "latin-1", newline="") as f:
        header = next(csv.reader(f, delimiter=delim))
    names, seen = [], set()
    for i, raw in enumerate(header):
        base = name = raw.strip() or f"column{i}"
        n = 0
        while name.lower() in seen:
            n += 1
            name = f"{base}_{n}"
        seen.add(name.lower())
        names.append(name)
    columns = ", ".join("'" + n.replace("'", "''") + "': 'VARCHAR'" for n in names)
    errors = (f"store_rejects = true, rejects_table = '{rejects}', rejects_scan = '{rejects}_scan'"
              if rejects else "ignore_errors = true")
    return (f"read_csv('{path}', auto_detect = false, header = true, columns = {{{columns}}}, "
            f"delim = '{delim}', quote = '\"', escape = '\"', encoding = '{encoding}', "
            f"parallel = false, {errors})")

def reconcile(path, delim, encoding="utf-8"):
    table = "rejects_" + re.sub(r"\W", "_", path)
    try:
        # fetchall, not fetchone: the rejects table exists only once the scan has finished
        rows = con.execute(f"SELECT count(*), count(COLUMNS(*)) FROM {scan(path, delim, encoding, table)}").fetchall()[0][0]
        rejected = con.execute(f"SELECT count(DISTINCT line) FROM {table}").fetchall()[0][0]
        view_rows, breaks = con.execute(f"""
            SELECT count(*), coalesce(sum(length(t) - length(replace(t, chr(10), ''))), 0)
            FROM (SELECT concat_ws('', *COLUMNS(*)) AS t FROM {scan(path, delim, encoding)})""").fetchone()
    except duckdb.Error as error:
        print("failed:", path, type(error).__name__)
        return
    with open(path, "rb") as f:
        lines = sum(1 for line in f if line.strip())
    print(path, dict(lines=lines, rows=rows, rejected=rejected, view_rows=view_rows,
                     line_breaks_in_values=int(breaks),
                     unexplained=lines - 1 - rows - rejected - int(breaks)))
    run("rejects", f"""SELECT error_type::VARCHAR AS error, count(DISTINCT line) AS lines,
                              min(line) AS first_line, max(line) AS last_line
                       FROM {table} GROUP BY error_type""")

FILES = {
    "landing/suppliers.csv": (";", "latin-1"),
    "landing/orders.csv": (";", "utf-8"),
    "landing/order_lines_2024-03.csv": (",", "utf-8"),
    "landing/order_lines_2024-04.csv": (",", "utf-8"),
    "landing/order_lines_2024-05.csv": (",", "utf-8"),
    "landing/order_lines_2024-06.csv": (",", "utf-8"),
}
for path, (delim, encoding) in FILES.items():
    reconcile(path, delim, encoding)
```

`lines` counts lines that are not blank, because the parser skips blank ones
without a message, and it does not depend on a line break at the end of the file.
`unexplained` must be zero, and `view_rows` must equal `rows`. Stop when they do
not, since every later number would be wrong. A quote that is never closed is the
usual cause: the parser takes the lines after it as part of the value and records
one reject for all of them.

The rejects tables have a `csv_line` column with the original line. Never select
it. `null_padding = true` makes short lines load instead of being rejected, which
turns a trailer into a data row. Leave it off while profiling.

## One view per table, every column as text

The rejected lines are counted by now, so the views skip them. `UNION ALL BY NAME`
matches the columns of the monthly files by name, ignoring case. A glob over files
with different headers needs `union_by_name` instead, without which a column that a
later file adds is dropped without a message, but it cannot take named columns.

```python
con.execute(f"CREATE VIEW suppliers AS FROM {scan('landing/suppliers.csv', ';', 'latin-1')}")
con.execute(f"CREATE VIEW orders AS FROM {scan('landing/orders.csv', ';')}")
con.execute("CREATE VIEW order_lines AS " + " UNION ALL BY NAME ".join(
    f"SELECT *, '{path.rsplit('/', 1)[-1]}' AS source_file FROM {scan(path, delim, encoding)}"
    for path, (delim, encoding) in FILES.items() if "order_lines" in path))
```

Rows and filled values per file show where a column appears, disappears or
changes its name:

```sql
SELECT source_file, count(*) AS rows_read,
       count(COLUMNS(* EXCLUDE (source_file)))
FROM order_lines GROUP BY source_file ORDER BY source_file;
```

A view parses the files again for every query, on one thread. When tens of
gigabytes make that too slow, write each view once to Parquet, still as text, and point the views at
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
           count(*) FILTER (regexp_matches(v, '^[\s\p{Z}]|[\s\p{Z}]$')) AS padded,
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

The characters outside ASCII, one by one, are the test of the encoding. They
identify nobody, and a wrong guess shows: `¹` and `Œ` in Polish names, or `Ã`
everywhere, are not letters of the source's language.

```sql
SELECT ch, count(*) AS times
FROM (SELECT unnest(regexp_extract_all(v, '[^\x00-\x7F]')) AS ch FROM suppliers_cells)
GROUP BY ch ORDER BY times DESC LIMIT 40;
```

## Dates, and where the format switches

Classify by pattern, then parse each class with its own format. `try_strptime`
returns null where `strptime` would stop with the value in the error message.
An Excel serial number counts days from 1899-12-30. Empty cells and placeholder
dates get classes of their own: one `9999-12-31` would stretch a range to the year
9999, turn a clean switch into an overlap, and add two million missing days.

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
        WHEN ORDER_DATE IS NULL THEN 'empty'
        WHEN ORDER_DATE IN ('9999-12-31', '31.12.9999', '1900-01-01', '01.01.1900', '0000-00-00')
            THEN 'placeholder'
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

`unparsed` equals `cells` for `empty` and `placeholder` by design; in any other class
it counts dates that do not exist. Ranges that meet at one day are a switch, and the day is a fact for the contract.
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

Compare the rows that have a key with the distinct values as written and after
normalising. Rows with an empty key are a finding of their own and are kept out of
both comparisons: `count(DISTINCT ...)` skips them, which makes a unique key look
repeated, and `GROUP BY` puts them all in one group, which makes different rows
look like copies. `GROUP BY` is exact and spills to disk.

```sql
CREATE MACRO norm_id(v) AS nullif(regexp_replace(trim(v), '^0+(.)', '\1'), '');

SELECT count(*) AS rows_read, count(*) - count(norm_id(SUPPLIER_ID)) AS empty_ids,
       count(DISTINCT SUPPLIER_ID) AS ids_as_written,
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
      FROM suppliers WHERE norm_id(SUPPLIER_ID) IS NOT NULL GROUP BY id HAVING count(*) > 1);
```

For a transaction table, count the surplus rows and say where the copies sit:

```sql
SELECT count(*) AS rows_with_an_empty_key_part
FROM order_lines WHERE PO_ID IS NULL OR LINE_NO IS NULL;

SELECT count(*) AS keys, sum(copies) - count(*) AS surplus_rows, max(copies) AS most_copies,
       count(*) FILTER (files = copies) AS every_copy_in_its_own_file
FROM (SELECT PO_ID, LINE_NO, count(*) AS copies, count(DISTINCT source_file) AS files
      FROM order_lines WHERE PO_ID IS NOT NULL AND LINE_NO IS NOT NULL
      GROUP BY PO_ID, LINE_NO)
WHERE copies > 1;
```

Which columns differ between the copies of one key decides what the copies are.
Nothing differs in a re-sent row, only a load timestamp differs in a repeated
period, and a business column differs in a correction.

```sql
SELECT count_if(COLUMNS(* EXCLUDE (PO_ID, LINE_NO)))
FROM (
    SELECT PO_ID, LINE_NO,
           min(COLUMNS(* EXCLUDE (PO_ID, LINE_NO, source_file)))
             IS DISTINCT FROM
           max(COLUMNS(* EXCLUDE (PO_ID, LINE_NO, source_file)))
    FROM (SELECT * EXCLUDE (NET_AMOUNT, net_amount_doc),
                 coalesce(NET_AMOUNT, net_amount_doc) AS net_amount
          FROM order_lines WHERE PO_ID IS NOT NULL AND LINE_NO IS NOT NULL)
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
archive cutoff; an even spread is a real loss or a wrong key. Before either
conclusion, compare the number of orphaned parents with the rejected lines of the
parent's file: a parent that this profile skipped was sent, and its children are
not the source's defect.

```sql
SELECT source_file, count(*) AS child_rows, count(*) FILTER (l.PO_ID IS NULL) AS no_reference,
       count(*) FILTER (l.PO_ID IS NOT NULL AND NOT EXISTS (
           FROM orders o WHERE norm_id(o.PO_ID) = norm_id(l.PO_ID))) AS orphans,
       count(DISTINCT CASE WHEN NOT EXISTS (
           FROM orders o WHERE norm_id(o.PO_ID) = norm_id(l.PO_ID)) THEN norm_id(l.PO_ID) END) AS orphaned_parents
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
period both files cover, or every row outside the overlap looks deleted, and to
months whose next file arrived, or one missing file makes a whole month look
deleted. Orders are reduced to one date each first, so a repeated header does not
multiply its lines.

```sql
CREATE VIEW dated_lines AS
SELECT DISTINCT norm_id(l.PO_ID) AS PO_ID, norm_id(l.LINE_NO) AS LINE_NO,
       date_trunc('month', d.order_date)::DATE AS order_month,
       strptime(regexp_extract(l.source_file, '\d{4}-\d{2}'), '%Y-%m')::DATE AS file_month
FROM order_lines l
JOIN (SELECT norm_id(PO_ID) AS PO_ID, min(order_date) AS order_date
      FROM order_dates GROUP BY norm_id(PO_ID)) d ON d.PO_ID = norm_id(l.PO_ID)
WHERE l.LINE_NO IS NOT NULL;

WITH files AS (
    SELECT DISTINCT strptime(regexp_extract(source_file, '\d{4}-\d{2}'), '%Y-%m')::DATE AS file_month
    FROM order_lines
)
SELECT month::DATE AS missing_file
FROM (SELECT unnest(generate_series(min(file_month), max(file_month), INTERVAL 1 MONTH)) AS month FROM files)
WHERE month::DATE NOT IN (SELECT file_month FROM files);

SELECT a.file_month, count(*) AS absent_from_next_file
FROM dated_lines a
WHERE a.order_month = a.file_month
  AND (a.file_month + INTERVAL 1 MONTH)::DATE IN (SELECT file_month FROM dated_lines)
  AND NOT EXISTS (FROM dated_lines b WHERE b.PO_ID = a.PO_ID AND b.LINE_NO = a.LINE_NO
                    AND b.file_month = a.file_month + INTERVAL 1 MONTH)
GROUP BY a.file_month ORDER BY a.file_month;
```

## Columns that hold personal data

Look at names and values together, and list every column. A name search misses an
e-mail address in a comment, and a value search cannot recognise a person's name, a
birth date or a street, so a column with zeros in every count is not cleared.

```sql
SELECT c.column_name AS col,
       regexp_matches(lower(c.column_name),
           'name|contact|person|mail|phone|tel|mobil|fax|addr|street|city|zip|post|birth|dob|age|gender|sex|salary|iban|account|card|tax|vat|ssn|passport|user|ip') AS name_hint,
       coalesce(p.filled, 0) AS filled, p.email, p.iban, p.phone_like
FROM (DESCRIBE suppliers) c
LEFT JOIN (
    SELECT col, count(*) AS filled,
           count(*) FILTER (regexp_matches(v, '[^@\s]+@[^@\s]+\.[A-Za-z]{2,}')) AS email,
           count(*) FILTER (regexp_matches(v, '\b[A-Z]{2}\d{2}( ?[A-Z0-9]{4}){2,7}( ?[A-Z0-9]{1,3})?\b')) AS iban,
           count(*) FILTER (regexp_matches(v, '(^|[^\w])\+?\(?\d[\d ()/.-]{7,18}\d($|\W)')) AS phone_like
    FROM suppliers_cells GROUP BY col
) p ON p.col = c.column_name
ORDER BY name_hint DESC, col;
```

Run it for every table. `name_hint` and `phone_like` are deliberately wide: the
first also catches `COMPANY_NAME`, the second long numeric IDs and timestamps. They
select columns to look at. Decide from the column's name, its shapes and the
documentation, and ask about the columns whose names say nothing. Names written in
another language need their own words in the pattern. Birth date, postcode and
gender count as well, because together they identify a person; the categories are in
[sensitive-data-handling](../../SENSITIVE-DATA-HANDLING/SKILL.md).

## Tables and Parquet

Typed sources skip the bytes, the header and the rejected lines, and start at the
views. Look at the types first, because a type chosen by an exporting job may
already have lost something: an ID stored as an integer has no leading zeros left
to find, and a date column cannot show the text it was parsed from. Ask what the
source system stores. Then cast every column to text, and the queries above work
unchanged.

```sql
COPY (SELECT 7 AS SUPPLIER_ID, DATE '2024-03-04' AS SINCE) TO 'example.parquet';

DESCRIBE FROM read_parquet('example.parquet');

CREATE VIEW suppliers_typed AS
SELECT COLUMNS(*)::VARCHAR FROM read_parquet('example.parquet');
```

The first statement only creates a file to try the others on. For several Parquet
files, compare `parquet_schema` per `file_name` before reading them together, and
use `union_by_name = true`.

A database is attached read-only, for example `ATTACH 'dbname=erp host=replica' AS
src (TYPE postgres, READ_ONLY)` with the `postgres` extension, and
`src.public.suppliers` takes the place of `read_parquet(...)`. Keep the password in
the environment or a DuckDB secret, not in the script. The checks scan whole tables
several times, so use a replica or an extract. Checks that compare files need a
load date or a snapshot column instead, and without one, repeated periods and
silent deletes go on the list of what was not checked.
