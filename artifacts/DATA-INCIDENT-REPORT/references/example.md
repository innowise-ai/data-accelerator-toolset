# Worked example: a payment feed changed its unit

An invented incident, written up in full. The pipeline succeeded, so the outputs
are wrong rather than stale, which is the harder case to communicate. The
comments in italics say why a part is there; they do not belong in a real report.

The setting: a payment provider delivers one settlements file per day. Staging
divides `amount` by 100, because the provider sends cents. From the file of
10 March 2026 on, `amount` arrives in euros. Nothing fails. The diagnosis is done
and its report is linked.

---

## Daily revenue is about 100 times too low for 10 and 11 March

**Severity: high.** Wrong numbers are published.

**Affected**

| Output | State | Dates |
|---|---|---|
| Dashboard "Daily revenue" | wrong, about 100 times too low | 10 and 11 March |
| `mart_daily_revenue` | wrong | 10 and 11 March |
| `fct_settlements` | wrong, column `amount_eur` only | 10 and 11 March |

**Not affected**

- All three outputs for dates up to 9 March: loaded from files in the old unit.
- Settlement counts for all dates: they do not use `amount`.
- `mart_orders` and the dashboard "Orders": they read the shop database, not this
  feed.

**Not checked yet:** the weekly export to the finance team's shared folder.

**Next step:** the on-call engineer deploys the local fix and re-runs the two
dates, today by 16:00 UTC. Next update at 14:00 UTC.

*The table names what people open first and the internal tables after it. Each
line under "not affected" has its reason, and the export is listed openly as
unchecked instead of being left out.*

### Cause

From the settlements file of 10 March, the provider sends `amount` in euros
instead of cents: a payment of 12.50 EUR was `1250` and is now `12.50`. The
column name and position are the same. Staging still divides by 100, and the cast
to decimal accepts both forms, so no step failed. Evidence: investigation
document, checks 2 and 4.

### Seen before

One match, searched for "unit", "format", "amount" and the provider's name.

- **4 November 2025, refunds feed, same provider.** Refunds began to arrive as
  negative amounts, and nothing failed. Fixed locally by taking the absolute value.
  A comparison of each file's total with recent days was proposed then and not
  done.

### What consumers can do today

Use revenue up to 9 March. For 10 and 11 March, take the daily total from the
provider's own settlement report. Do not multiply the dashboard's figures by 100:
the table will be corrected today, and a sheet with that formula would then be
wrong in the other direction.

### Fixes

| | 1. Handle the new unit | 2. Check every file's total before loading |
|---|---|---|
| What changes | Staging divides by 100 only for files before 10 March; 10 and 11 March are re-run | The load compares the file's total and median amount with the last 28 days and stops when either is more than 10 times off or changes sign |
| What consumers notice | Correct figures for both dates | A late dashboard instead of a wrong one |
| What it does not solve | The next change of unit or format | Changes too small to cross the threshold |
| Effort (estimate) | Half a day | Two days for the three feeds |

**Recommendation:** fix 1 today, fix 2 in the current sprint with a named owner.
This is the second silent change of amounts from this provider in about four
months, and fix 2 would have stopped both.

The re-run is safe: the load replaces a settlement date as a whole.

### Class check

The weakness: *staging converts an amount using a unit or format assumed in code,
and nothing compares the result with an expected range.* Candidates come from a
search for the conversion, then each file was read:

```bash
git grep -nE '/ *100' -- '*.sql' '*.py'
```

| Table | Verdict | Why |
|---|---|---|
| `stg_refunds` | exposed | Same provider, same division. The files of 10 and 11 March are still in cents |
| `stg_payouts` | exposed | Same provider, same division. Files still in cents |
| `stg_bank_statements` | safe | The file carries a control total, and the load compares it |
| `stg_orders` | safe | Reads the shop database, where the amount is a decimal in euros and is not converted |

*Refunds and payouts were checked for "already hit" in the data, not only in the
code. If refunds had changed too, net revenue would be wrong and the status above
would need correcting.*

### Drafts

Send the message to the provider first. The one to the consumers says that the
provider has been asked.

```text
DRAFT - not sent
To: the readers of the "Daily revenue" dashboard (finance, commercial)
Subject: "Daily revenue": figures for 10 and 11 March are wrong

Hello,

The "Daily revenue" dashboard shows about one hundredth of the real revenue for
10 and 11 March. The payment provider changed the format of its amounts. We have
corrected nothing yet and have asked the provider to confirm the change.

Affected: revenue for 10 and 11 March.
Not affected: revenue up to 9 March, settlement counts, and the "Orders" dashboard.
Until it is fixed: take the totals for these two days from the provider's
settlement report. Please do not multiply our figures by 100.
Fix expected: today, 12 March, by 16:00 UTC.
Next update: today at 14:00 UTC, whether or not it is fixed by then.

If you copied revenue for these two days into a report since 11 March 05:00 UTC,
please replace it after the fix.

Data engineering
```

```text
DRAFT - not sent
To: the payment provider's integration contact
Subject: Settlements file from 10 March: "amount" now in euros instead of cents

Hello,

Since the settlements file of 10 March 2026, the column "amount" contains euros
(for example 12.50) where earlier files contained cents (1250). The column name is
unchanged. Our revenue reporting for 10 and 11 March is wrong as a result.

We need:
1. Confirmation that the change is intended and permanent, by 12 March 13:00 UTC,
   because we adapt our import today.
2. Whether the refunds and payouts files will change as well, and from which date,
   by 13 March 12:00 UTC.
3. A contact or mailing list where changes to these files are announced in advance,
   by 20 March.

Thank you,
Data engineering
```

### Proposed log entry

Not written yet. The project's log is one YAML file, and the entry follows its
fields:

```yaml
- date: 2026-03-10
  found: 2026-03-12
  title: Payment provider switched settlement amounts from cents to euros
  severity: high
  tables: [fct_settlements, mart_daily_revenue]
  symptom: Daily revenue about 100 times too low, no failed run
  cause: >-
    From the settlements file of 2026-03-10, "amount" is in euros instead of
    cents. Staging still divided by 100, and the cast accepted both forms.
  workaround: >-
    Revenue up to 2026-03-09 is correct; for the two days use the provider's
    settlement report.
  fix: >-
    proposed: divide by 100 only for files before 2026-03-10 and re-run
    2026-03-10 and 2026-03-11; then compare each file's total with the last
    28 days before loading.
  class_check: >-
    Exposed: stg_refunds, stg_payouts (same provider, same division). Safe:
    stg_bank_statements (control total compared at load), stg_orders (no
    conversion).
  status: open
  resolved:
```

### To decide

- Severity high, and the fix time of 16:00 UTC: both need your confirmation before
  the messages go out.
- Send the drafts: provider first, then consumers.
- Write the log entry as shown: yes or no.
- Owner and date for fix 2.

Still open: the finance export, and whether the provider announced the change to
someone on our side.

---

## After the fix

Once the engineer reports that the re-run is done, compare revenue for the two
dates with the provider's settlement report, then propose the update of the entry.
Only these fields change:

```yaml
  fix: >-
    Divided by 100 only for files before 2026-03-10 and re-ran 2026-03-10 and
    2026-03-11 on 2026-03-12. The check of file totals is not done yet; it is
    tracked as a ticket in the current sprint.
  status: resolved
  resolved: 2026-03-12
```

The closing message is short: the figures for 10 and 11 March are correct since
15:20 UTC, revenue for each day is now about 100 times what the dashboard showed
before, and anyone who copied the old figures should replace them.
