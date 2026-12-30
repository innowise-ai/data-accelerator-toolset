# Profiling with Spark

Use Spark when the landing files are already read through a cluster, or when one
machine cannot scan them in a reasonable time. The checks and their meaning are
the ones in [duckdb-queries.md](duckdb-queries.md), but its SQL has to be
[translated](#translating-the-other-queries), not pasted. This page covers what
Spark does differently, because its CSV reader is more forgiving, and every
forgiven line is a finding that never appears. The code was run with Spark 4.0 and
4.3 on the same synthetic extracts.

## Never print rows

`df.show()`, `display(df)`, `take` and `head` print records. `describe()` and
`summary()` print the minimum and maximum of each column. Print only aggregated
frames, and only shapes of values:

```python
from pyspark.sql import functions as F

def mask(c):
    c = F.regexp_replace(c, r"\p{N}", "9")
    c = F.regexp_replace(c, r"[\p{L}\p{M}]+", "A")
    return F.regexp_replace(c, r"[\s\x0B\p{Z}]", "·")
```

An exception from an ANSI cast quotes the value, and ANSI mode is on by default
from Spark 4.0. Use `try_cast` and `try_to_timestamp`, which return null.
`try_to_date` exists only from Spark 4.1; `CAST(try_to_timestamp(...) AS DATE)`
does the same on every 4.x version.

## Read each file alone, as text, with a place for bad lines

Do not set `inferSchema`: without it every column is a string. Six defaults hide
defects:

- **A line with too few or too many fields is not an error.** Spark fills the
  missing fields with nulls, or drops the extra ones, and carries on. It records
  the line only when the schema has a column for corrupt records.
- **Even then, only a full parse notices it.** Spark parses just the columns a
  query needs, so a count over two columns reports no bad lines in a file that has
  them. Switch column pruning off for the profile.
- **A broken quote may leave no trace.** A quote inside a value is loaded with
  the quote characters in it, and one that never closes in the last column is
  loaded as an ordinary value, with neither a flag nor a quote to count. So count
  both, as below: the cells that contain a quote, and the raw lines with an odd
  number of them.
- **A quoted line break splits the record.** Without `multiLine` the two halves
  are read as two lines. Usually both are flagged as bad, and if their field
  counts happen to fit, they stay as two wrong rows.
- **Bytes that are not valid UTF-8 become the replacement character** `U+FFFD`
  without a message. Count it.
- **Given several files, Spark takes the columns from one header** and assigns the
  others by position, so a column added in the middle shifts every value after it
  into its neighbour. Read each file with its own header and union by name.

```python
from functools import reduce
from pyspark.sql.types import StringType, StructField, StructType

spark.conf.set("spark.sql.csv.parser.columnPruning.enabled", False)

def read_text_csv(path, sep, encoding="UTF-8", multi_line=False):
    options = dict(header=True, multiLine=multi_line, sep=sep, quote='"', escape='"', encoding=encoding)
    names = spark.read.options(**options).csv(path).columns
    schema = StructType([StructField(n, StringType()) for n in names + ["_bad_line"]])
    return (
        spark.read.options(**options, columnNameOfCorruptRecord="_bad_line")
        .schema(schema).csv(path)
        .withColumn("source_file", F.lit(path.rsplit("/", 1)[-1]))
    )

paths = [f"landing/order_lines_2024-0{m}.csv" for m in (3, 4, 5, 6)]
order_lines = reduce(
    lambda a, b: a.unionByName(b, allowMissingColumns=True),
    [read_text_csv(p, ",") for p in paths],
)
orders = read_text_csv("landing/orders.csv", ";")
suppliers = read_text_csv("landing/suppliers.csv", ";")
```

The raw lines answer the question about quotes. An odd number of quotes in a line
means a quote that never closes or a line break inside a value:

```python
def odd_quote_lines(path):
    quotes = F.length("value") - F.length(F.regexp_replace("value", '"', ""))
    return spark.read.text(path).agg(
        F.count_if(F.trim("value") != "").alias("lines"),
        F.count_if(quotes % 2 == 1).alias("odd_quote_lines"),
    )

for path in paths + ["landing/orders.csv", "landing/suppliers.csv"]:
    print(path, odd_quote_lines(path).first())
```

Where the count is not zero, read the file again with `multi_line=True`. If the
lines, minus the header, equal the rows plus the line breaks inside values, the
breaks were legitimate, and that read is the one to profile. If rows are missing,
an unclosed quote swallowed the lines after it: keep the line-by-line read and
report the defect. `multiLine` also stops Spark from splitting a file between
tasks, so use it only for the files that need it.

`_bad_line` holds the original line, so count it and never select it. Aggregate it
together with another column: Spark refuses a query on the raw CSV that refers to
the corrupt-record column alone.

```python
order_lines.groupBy("source_file").agg(
    F.count("*").alias("rows_read"),
    F.count("_bad_line").alias("bad_lines"),
    F.count("PLANT").alias("plant_filled"),
    F.count("PO_ID").alias("po_id_filled"),
).orderBy("source_file").show(truncate=False)

suppliers.agg(
    F.count("*").alias("rows_read"),
    F.count("SUPPLIER_ID").alias("ids"),
    F.count_if(F.col("SUPPLIER_NAME ").contains("\ufffd")).alias("undecodable_names"),
).show()

orders.agg(F.count_if(F.col("NOTE").contains('"')).alias("notes_with_quotes")).show()
```

The column name `SUPPLIER_NAME ` ends in a space, as it does in the file: Spark
keeps the header as written, where DuckDB trims it.

A bad line stays in the frame as a row, unlike in DuckDB. Filter
`_bad_line IS NULL` for every check after this one, or the trailer is counted as
data and its label turns up as an orphan key. The filter also drops real parents
whose line was bad, so compare orphans with the parent file's bad lines before
calling them missing.

The filtered frame still refers to `_bad_line`, so the restriction above applies
to it as well: a plain `clean_orders.count()` fails. Count a data column in the
same query, `agg(F.count("*"), F.count("PO_ID"))`.

## The checks

A loop over the columns starts one job, and one scan of the files, per column.
Unpivot once instead:

```python
clean_orders = orders.where("_bad_line IS NULL").drop("_bad_line", "source_file")
cells = clean_orders.unpivot([], clean_orders.columns, "col", "v").where("v IS NOT NULL")

cells.groupBy("col").agg(
    F.count("*").alias("filled"),
    F.approx_count_distinct("v").alias("approx_distinct"),
    F.count_if(F.col("v") != F.trim("v")).alias("padded"),
    F.max(F.length("v")).alias("max_len"),
).orderBy("col").show(truncate=False)

(cells.where("col IN ('ORDER_DATE', 'AMOUNT', 'SUPPLIER_ID')")
    .groupBy("col", mask(F.col("v")).alias("shape")).count()
    .orderBy("col", F.desc("count")).show(40, truncate=False))
```

Register the cleaned frames as views for the checks that are easier in SQL: keys,
orphans and dates. As in DuckDB, rows with an empty key part are counted apart,
and empty and placeholder dates have classes of their own.

```python
order_lines.where("_bad_line IS NULL").createOrReplaceTempView("order_lines")
clean_orders.createOrReplaceTempView("orders")
suppliers.where("_bad_line IS NULL").createOrReplaceTempView("suppliers")

spark.sql("""
    SELECT count(*) AS rows_read,
           count_if(PO_ID IS NULL OR LINE_NO IS NULL) AS rows_with_an_empty_key_part
    FROM order_lines
""").show()

spark.sql("""
    SELECT count(*) AS keys, sum(copies) - count(*) AS surplus_rows, max(copies) AS most_copies
    FROM (SELECT count(*) AS copies FROM order_lines
          WHERE PO_ID IS NOT NULL AND LINE_NO IS NOT NULL
          GROUP BY PO_ID, LINE_NO)
    WHERE copies > 1
""").show()

spark.sql(r"""
    SELECT count(*) AS orphans
    FROM orders o
    LEFT ANTI JOIN suppliers s
      ON regexp_replace(trim(s.SUPPLIER_ID), '^0+(?=.)', '')
       = regexp_replace(trim(o.SUPPLIER_ID), '^0+(?=.)', '')
    WHERE o.SUPPLIER_ID IS NOT NULL
""").show()

spark.sql("""
    WITH classed AS (
        SELECT ORDER_DATE, CASE
            WHEN ORDER_DATE IS NULL THEN 'empty'
            WHEN ORDER_DATE IN ('9999-12-31', '31.12.9999', '1900-01-01', '01.01.1900', '0000-00-00')
                THEN 'placeholder'
            WHEN ORDER_DATE RLIKE '^[0-9]{2}[.][0-9]{2}[.][0-9]{4}$' THEN 'dd.MM.yyyy'
            WHEN ORDER_DATE RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN 'yyyy-MM-dd'
            WHEN ORDER_DATE RLIKE '^[0-9]{5}$' THEN 'excel serial'
            ELSE 'other' END AS fmt
        FROM orders
    ), parsed AS (
        SELECT fmt, CASE fmt
            WHEN 'dd.MM.yyyy' THEN CAST(try_to_timestamp(ORDER_DATE, 'dd.MM.yyyy') AS DATE)
            WHEN 'yyyy-MM-dd' THEN CAST(try_to_timestamp(ORDER_DATE, 'yyyy-MM-dd') AS DATE)
            WHEN 'excel serial' THEN date_add(DATE '1899-12-30', try_cast(ORDER_DATE AS INT))
            END AS d
        FROM classed
    )
    SELECT fmt, count(*) AS cells, count(*) - count(d) AS unparsed,
           min(d) AS first_day, max(d) AS last_day
    FROM parsed GROUP BY fmt ORDER BY first_day
""").show()
```

## Translating the other queries

Most of the DuckDB SQL fails in Spark with an error, which is harmless. Three
differences do not fail and give a wrong or unsafe result:

- **`mask(v)` in SQL is Spark's own function.** It replaces letters that
  have an upper and a lower case, and digits, and returns everything else as it is,
  so a name in Chinese is printed. The Python `mask` above is not visible to SQL. Register it
  under another name.
- **`ltrim(x, '0')` has its arguments the other way round** and trims the string
  `'0'` instead of the column. Use the `regexp_replace` above.
- **`'\d'` in a string literal is `d`.** Use a raw literal, `r'\d'`, or a class
  such as `[0-9]`.

```python
spark.sql(r"""
    CREATE OR REPLACE TEMPORARY FUNCTION shape_of(v STRING) RETURNS STRING
    RETURN regexp_replace(regexp_replace(regexp_replace(
        v, r'\p{N}', '9'), r'[\p{L}\p{M}]+', 'A'), r'[\s\x0B\p{Z}]', '·')
""")
spark.sql("""
    SELECT shape_of(CURRENCY) AS shape, count(*) AS cells
    FROM orders GROUP BY shape_of(CURRENCY) ORDER BY cells DESC
""").show()
```

Also different: `UNPIVOT` needs its columns listed, `COLUMNS(*)` and `EXCLUDE`
inside aggregates do not exist, and `regexp_full_match` becomes `RLIKE` with `^`
and `$`. Check a translated query against a count you already know before relying
on it.

A table in the metastore or a Parquet folder needs no reader options. Read it with
`spark.table(...)` or `spark.read.parquet(...)`, note the types, and cast every
column to string before the checks.
