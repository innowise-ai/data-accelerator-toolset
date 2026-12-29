# Profiling with Spark

Use Spark when the landing files are already read through a cluster, or when one
machine cannot scan them in a reasonable time. The checks and their meaning are
the ones in [duckdb-queries.md](duckdb-queries.md), and most of that SQL carries
over. This page covers what Spark does differently, because its CSV reader is
more forgiving, and every forgiven line is a finding that never appears. The code
was run with Spark 4.3 on the same synthetic extract.

## Never print rows

`df.show()`, `display(df)`, `take` and `head` print records. `describe()` and
`summary()` print the minimum and maximum of each column. Print only aggregated
frames, and only shapes of values:

```python
from pyspark.sql import functions as F

def mask(c):
    c = F.regexp_replace(c, r"\p{N}", "9")
    c = F.regexp_replace(c, r"[\p{L}\p{M}]+", "A")
    return F.regexp_replace(c, r"\s", "·")
```

An exception from an ANSI cast quotes the value, and ANSI mode is on by default
from Spark 4.0. Use `try_cast`, `try_to_date` and `try_to_timestamp`, which return
null.

## Read each file alone, as text, with a place for bad lines

Do not set `inferSchema`: without it every column is a string. Five defaults hide
defects:

- **A line with too few or too many fields is not an error.** Spark fills the
  missing fields with nulls, or drops the extra ones, and carries on. It records
  the line only when the schema has a column for corrupt records.
- **Even then, only a full parse notices it.** Spark parses just the columns a
  query needs, so a count over two columns reports no bad lines in a file that has
  them. Switch column pruning off for the profile.
- **A broken quote is not a bad line.** The value is loaded with the quote
  characters in it. Count the cells that contain `"` for each text column.
- **Bytes that are not valid UTF-8 become the replacement character** `U+FFFD`
  without a message. Count it.
- **Given several files, Spark takes the columns from one header** and assigns the
  others by position, so a column added in the middle shifts every value after it
  into its neighbour. Read each file with its own header and union by name.

```python
from functools import reduce
from pyspark.sql.types import StringType, StructField, StructType

spark.conf.set("spark.sql.csv.parser.columnPruning.enabled", False)

def read_text_csv(path, sep, encoding="UTF-8"):
    options = dict(header=True, sep=sep, quote='"', escape='"', encoding=encoding)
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
data and its label turns up as an orphan key.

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

Register the cleaned frames as views and the rest is SQL. Keys and orphans, the
two that decide the most:

```python
order_lines.where("_bad_line IS NULL").createOrReplaceTempView("order_lines")
clean_orders.createOrReplaceTempView("orders")
suppliers.where("_bad_line IS NULL").createOrReplaceTempView("suppliers")

spark.sql("""
    SELECT count(*) AS keys, sum(copies) - count(*) AS surplus_rows, max(copies) AS most_copies
    FROM (SELECT count(*) AS copies FROM order_lines GROUP BY PO_ID, LINE_NO)
    WHERE copies > 1
""").show()

spark.sql("""
    SELECT count(*) AS orphans
    FROM orders o
    LEFT ANTI JOIN suppliers s
      ON ltrim('0', trim(s.SUPPLIER_ID)) = ltrim('0', trim(o.SUPPLIER_ID))
    WHERE o.SUPPLIER_ID IS NOT NULL
""").show()

spark.sql("""
    SELECT fmt, count(*) AS cells, min(d) AS first_day, max(d) AS last_day
    FROM (
        SELECT CASE WHEN ORDER_DATE RLIKE '^[0-9]{2}[.][0-9]{2}[.][0-9]{4}$' THEN 'dd.MM.yyyy'
                    WHEN ORDER_DATE RLIKE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN 'yyyy-MM-dd'
                    WHEN ORDER_DATE RLIKE '^[0-9]{5}$' THEN 'excel serial'
                    ELSE 'other' END AS fmt,
               coalesce(try_to_date(ORDER_DATE, 'dd.MM.yyyy'),
                        try_to_date(ORDER_DATE, 'yyyy-MM-dd'),
                        date_add(DATE '1899-12-30', try_cast(ORDER_DATE AS INT))) AS d
        FROM orders
    ) GROUP BY fmt ORDER BY first_day
""").show()
```
