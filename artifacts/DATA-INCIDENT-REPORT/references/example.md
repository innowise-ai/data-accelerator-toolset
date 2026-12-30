# Worked example: a payment feed changed its unit

An invented incident, written up in full. The pipeline succeeded, so the outputs
are wrong rather than stale, which is the harder case to communicate. The
comments in italics say why a part is there; they do not belong in a real report.

The setting: a payment provider delivers one settlements file per day. Staging
divides `amount` by 100, because the provider sends cents. From the file of
10 March 2026 on, `amount` arrives in euros. Nothing fails. Each run replaces one
settlement date in every table. The diagnosis is done and its report is linked; it
found no personal data exposed.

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

- All three outputs for dates up to 9 March: each run replaces only its own
  settlement date, and the two bad runs wrote 10 and 11 March.
- Settlement counts for all dates: they do not use `amount`.
- `mart_orders` and the dashboard "Orders": they read the shop database, not this
  feed.

**Not checked yet:** the weekly export to the finance team's shared folder.

**Next step:** the on-call engineer deploys the local fix and re-runs the two
dates. Time of the fix: not known yet. Next update: 12 March, 14:00 UTC (proposed,
to be confirmed).

*The table names what people open first and the internal tables after it. Each
line under "not affected" has its reason, and the export is listed openly as
unchecked instead of being left out. "Up to 9 March" holds because of how the
tables are written; with a full rebuild on each run, every date would be wrong. No
time for the fix is given, because the engineer has not agreed to one.*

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
once the table is corrected, a sheet with that formula is wrong in the other
direction.

### Fixes

| | 1. Handle the new unit | 2. Check every file's total before loading |
|---|---|---|
| What changes | Staging divides by 100 only for files before 10 March; 10 and 11 March are re-run | After converting to euros, the load compares the file's total and median amount with those of the last 28 days, also in euros, and stops when either is more than 10 times off or changes sign |
| What consumers notice | Correct figures for both dates | A late dashboard instead of a wrong one |
| What it does not solve | The next change of unit or format | Changes too small to cross the threshold |
| Effort (estimate) | Half a day | Two days for the four exposed feeds |

**Recommendation:** fix 1 today, fix 2 in the current sprint with a named owner.
This is the second silent change of amounts from this provider in about four
months, and fix 2 would have stopped both.

Fix 2 goes in after the re-run, because it compares with the corrected amounts in
`fct_settlements` and not with the raw files. The raw files of the last 28 days
would mix cents and euros until April, and their average would stop correct files.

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
| `stg_bank_statements` | exposed | Same division. The load compares the file's control total, but that total would change unit together with the rows and still match |
| `stg_card_fees` | safe | Same division, but the load already compares each file's total in euros with the last 28 days and stops at a tenfold difference |
| `stg_orders` | safe | Reads the shop database, where the amount is a decimal in euros and is not converted |

*The control total looks like protection and is not, for this weakness. Refunds and
payouts were checked for "already hit" in the data, not only in the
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
Not checked yet: the weekly export to the finance shared folder. Please do not use
its revenue for these two days until we confirm it.
Until it is fixed: take the totals for these two days from the provider's
settlement report. Please do not multiply our figures by 100.
Fix expected: not known yet.
Next update: <proposed: today, 12 March, 14:00 UTC>, whether or not it is fixed by
then.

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
   because the correction on our side depends on it.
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
    2026-03-10 and 2026-03-11; then compare each file's total, converted to
    euros, with the last 28 days before loading.
  class_check: >-
    Exposed: stg_refunds, stg_payouts (same provider, same division),
    stg_bank_statements (its control total would change unit with the rows).
    Safe: stg_card_fees (total compared with the last 28 days at load),
    stg_orders (no conversion). Not checked: weekly finance export.
  status: open
  resolved:
```

### To decide

- Severity high: yes or no.
- A time for the fix, if you can give one. Until then the message says "not known
  yet".
- The next update at 14:00 UTC: confirm it or change it. The consumer draft keeps
  its placeholder until you do.
- The times asked of the provider in the second draft.
- Send the drafts: provider first, then consumers.
- Write the log entry as shown: yes or no.
- Owner and date for fix 2.

Still open: the finance export, and whether the provider announced the change to
someone on our side.

---

## After the fix

Once the engineer reports that the re-run is done, compare revenue for the two
dates with the provider's settlement report. Then check what was still on the "not
checked yet" list. Here the finance export of 11 March turned out to hold the wrong
figure for 10 March, so it was written again before the incident was closed. Had
nobody been able to check it, the entry would stay `open` with the export and its
owner named.

Then propose the update of the entry. Only these fields change:

```yaml
  tables: [fct_settlements, mart_daily_revenue, weekly finance export]
  fix: >-
    Divided by 100 only for files before 2026-03-10 and re-ran 2026-03-10 and
    2026-03-11 on 2026-03-12. Rewrote the finance export of 2026-03-11. The
    check of file totals is not done yet; it is tracked as a ticket in the
    current sprint.
  class_check: >-
    Exposed: stg_refunds, stg_payouts (same provider, same division),
    stg_bank_statements (its control total would change unit with the rows).
    Safe: stg_card_fees (total compared with the last 28 days at load),
    stg_orders (no conversion).
  status: resolved
  resolved: 2026-03-12
```

The closing message is short: the figures for 10 and 11 March are correct since
15:20 UTC, revenue for each day is now about 100 times what the dashboard showed
before, the finance export of 11 March was replaced, and anyone who copied the old
figures should replace them.
