# detectaudit

Paired stability audit of AI text detector / LLM judge scores. Score file
first: you bring scores you already have; detectaudit never calls a detector,
needs no text, and ships no detector of its own.

**Primary question: does the verdict survive resubmission of the identical
text?** A percent AI gate whose verdict flips when the same document is
scored again cannot support a decision on a single score, however accurate
it looks on average. Benign edit flip is reported second; the edit claim is the
*excess over the control (resampling) flip rate* (raw edit
rates are also shown), so resampling noise is never dressed
up as an edit effect.

Audit only. This is a measurement tool for schools, journals, and employers
who act on detector scores. It does not detect AI text and provides no
evasion, paraphrasing, or humanising feature.

## Input

CSV (Python and R) or JSONL (Python only; R `read_scores` is CSV only),
one row per scoring:

| column | meaning |
|---|---|
| `text_id` | document identifier |
| `judge` | detector / judge identifier (include model + version) |
| `run` | scoring occasion |
| `score` | percent AI score, 0-100 (`--score-scale unit` for 0-1) |
| `variant` | `base` = reference; `control` = identical text rescored; anything else = a benign edit variant (e.g. `punct`, `synonym`) |
| `class` | optional true class (e.g. `human`, `ai`) for within class results; `origin` or `label` is used as the class when `class` is absent or blank; a blank class is also filled from other rows of the same text |

Aliases: `original`/`unedited` for base; `ctrl`/`resample`/`repeat` for
control. Labels are exact after trimming (Unicode whitespace included)
and ASCII-lowercasing (non-ASCII letters keep their case, identically
in both languages): any other variant is read as a benign edit variant. A
variant close to a reserved label (for example `contol`) raises a typo
warning in both languages, but a distant typo still reads as an edit, so
check variant spelling before trusting an edit row. The literal
identifier `NA` is data, not missing, in both languages. If every score
is at most 1 under the default percent scale, both languages warn that
the scores may be 0-1 scores needing the unit scale. Run labels order
naturally (run 2 before run 10) when a pairing fallback needs the first
base row. Duplicate
judge/text/run/variant rows are an error, as are two base rows or two
control rows (aliases included) for one judge, text, and run, the reserved variant
`all_edits`, and the reserved class `all` (both name pooled output
rows, so user rows with those labels would merge with pooled results).

Pairing: control pairs are every unordered pair of unedited (base/control)
rows for a judge+text. Edit pairs match each edit row to the base row of the
same run, else the first base row; that fallback mixes run to run drift
into the edit pair, so give every edit row a same run base where the
design allows. Edit rows with no base are counted as unpaired
(`n_unpaired_edit_rows` in Python and in the R result object;
the R command line does not print the count). Verdict at threshold *t* is `score >= t`; default
thresholds are 20 and 50.

## Use

Python (stdlib only; declared floor Python 3.10, tested only
on Python 3.12.3, other versions untested):

```bash
pip install -e .            # local install; or PYTHONPATH=src
detectaudit examples/pilot2_scores.csv --out audit-out
python3 -m detectaudit scores.jsonl --thresholds 20,50 --score-scale unit
```

```python
from detectaudit import load_scores, audit_scores, report, write_tidy
result = audit_scores(load_scores("scores.csv"))
print(report(result))
write_tidy(result, "audit-out")
```

R (base R only, same definitions and tidy schema; declared
floor R 3.5.0, tested on R 4.3.3 and R 4.5.3, other
versions untested). The commands in this section assume the
source tree, which is both the Python package and a CRAN
style R package. The shipped archives each contain only one
edition: the Python sdist has no `DESCRIPTION` or `R/`, and
the R tarball has no `pyproject.toml` or top-level
`examples/` (its example is under `inst/examples/`), so
commands naming the other edition's files do not run from
an unpacked archive. `.Rbuildignore` keeps the Python files
out of the R tarball, so build the tarball before
installing or checking the R package:

```bash
R CMD build .
R CMD INSTALL detectaudit_0.1.0.tar.gz
Rscript R/detectaudit.R examples/pilot2_scores.csv audit-out-r
```

```r
library(detectaudit)
result <- audit_scores(read_scores("scores.csv"))
result$summary; result$excess; result$icc
# Bundled example: system.file("examples", "pilot2_scores.csv",
#                              package = "detectaudit")
```

## Output (tidy CSVs; report.md is Python only)

With `--out`, the Python command line writes the five tidy
CSVs plus `report.md` (`write_tidy` does the same); without
`--out` it prints the report only. The R command line, given
an output directory, writes only the five CSVs; it writes no
report, takes no threshold or scale option (defaults 20 and
50, percent scale), and ignores extra arguments.

- `pairs.csv`: one row per pair: drift, |drift|, flip and
  distance to threshold at each threshold.
- `summary.csv`: judge x kind x variant x class x threshold: flip rate
  with 95% Wilson interval (nominal, pair level; see guardrails),
  mean/median/max |drift|. Two distinct poolings, never to be conflated:
  variant `all_edits` pools every edit variant (one extra row per judge,
  class, and threshold), while class `all` pools every class; a row can
  carry both.
- `excess.csv`: edit flip rate minus control flip rate. Descriptive
  difference only; no interval is computed.
- `distance.csv`: flip rate by reference score distance to threshold
  (bins [0,5), [5,10), [10,20), 20+ points). Flips far from the threshold
  are the decision relevant ones; flips only within a few points are
  expected for any noisy score.
- `icc.csv`: ICC(A,1) (two way random, absolute agreement, single
  measure) and verdict agreement per judge x variant, within class and
  pooled. Variant `all_edits` pools edit variants; class `all` pools
  classes; the two poolings are distinct and a row can carry both.
  **Headline the within class rows**: class `all` ICC is inflated by
  between class separation. Rows flagged `range_restricted` (reference population SD
  < 5 points, e.g. floor or ceiling scores) can show near zero or negative
  ICC despite tiny drift; read drift there, not ICC. Rows where a text
  contributes more than one pair (pooled `all_edits`, or several unedited
  repeats) repeat that text, so their ICC is a descriptive pair level
  value, not an independent subject ICC; headline one pair per text rows.

## Example: pilot 2 (2026-12-21)

`examples/pilot2_scores.csv` (720 rows, scores only, no text; provenance
in `examples/PROVENANCE.md` in the source tree, shipped in the R package
as `inst/examples/PROVENANCE.md` beside `inst/examples/pilot2_scores.csv`)
is a real
pilot: 60 texts (30 human public domain, 30 AI template), base + unedited
control repeat + 4 benign edits (punct, synonym, split, contraction),
percent AI prompt, batched 5 texts per call. The `run` column is 1 for
base and edit rows and 2 for the control repeat, the second scoring of
the unedited text. The shipped CSV is a frozen
fixture. `examples/make_pilot2_example.py` in the source tree can
regenerate it only from the original pilot 2 records, which are not
shipped with this package; run without those records it exits with a
message and writes nothing. It is a provenance record of how the
fixture was built, not a step a package user needs or can run from
the shipped files alone.

| judge | control flip @20 | control flip @50 | edit flip @20 | edit flip @50 |
|---|---|---|---|---|
| gemini-3.1-flash-lite | 0/60 | 0/60 | 1/240 | 0/240 |
| openai/gpt-oss-20b | 12/60 (20%) | 20/60 (33%) | 49/240 (20%) | 80/240 (33%) |

For the second judge the edit flip rate is close to the
unedited control flip rate: at threshold 20, 49/240
(20.4 percent) against 12/60 (20.0 percent), excess about
0.4 percentage points; at threshold 50, 80/240
(33.3 percent) against 20/60 (33.3 percent), excess 0.
Excess flip is descriptive and has no interval, so this
does not rule out a small edit effect; it shows the
observed instability is mostly judge resampling, with no
clear edit effect on top at this sample size (a text level
bootstrap of the pooled excess is wide, about plus or minus
11 points at threshold 50, and single edit variants can
differ, for example synonym edits). That distinction is the point of
the control arm. Limits of this
pilot: batched judging, template AI texts, two judges only, human texts far
from threshold for the first judge; edit pairs compare within
run 1 while control pairs compare run 1 with run 2, so the
excess mixes any run to run drift into the comparison. It motivates the audit; it does not
estimate any deployed detector's flip rate.

## What the shipped example does and does not show

The pilot 2 example above is a worked example with known answers, not
evidence about any deployed detector. It uses template AI texts, two
judges, and batched judging, so its flip rates describe that pilot
only. Run detectaudit on scores from your own corpus and judge version
before drawing conclusions about a detector you rely on; date every
audit, because detector and judge versions drift.

## Interpretation guardrails

- Report control flip first; an edit claim needs excess over control.
- Pairs are not independent observations: pairs share texts and reference
  rows, and control pairs use every unordered pair of repeats. The Wilson
  intervals are nominal pair level intervals with no cluster adjustment,
  so they understate uncertainty when a text contributes more than one
  pair. Read `n_texts` beside `n_pairs`, and treat excess flip, which has
  no interval, as descriptive: a small excess alone is not evidence of an
  edit effect.
- A flip rate needs its denominator, threshold, judge version, and corpus.
  Detector/judge versions drift; date every audit.
- Stability is not validity: a stable score can still be wrong, and this
  package says nothing about accuracy or bias. Pair it with calibration
  and subgroup error analysis before acting on scores.
- Scope: detectaudit is the paired resubmission/benign edit verdict
  stability receipt on your own corpus and score file. It is not an
  accuracy, calibration, or adversarial robustness benchmark.

## Tests

From the source tree (see the archive note above):

```bash
PYTHONPATH=src python3 -m unittest discover -s tests   # incl. pilot 2 golden numbers
R CMD build . && R CMD check --as-cran detectaudit_0.1.0.tar.gz   # testthat suite in tests/testthat/
```

Python and R use the same definitions and tidy schema, and their
outputs match at 6 decimal places on the shipped example. Row ordering
is code point order in both languages, independent of locale; use a
UTF-8 locale in R so non-ASCII identifiers are written unescaped. A
`kind` column or key never marks scores as already percent:
`score_scale` always describes the scores as passed, and a kind that
disagrees with `variant` is an error. Scores must be plain decimal
numbers (for example `12.5` or `1e2`); forms such as `0x10`, `1_0`,
`Inf`, and `NaN` are rejected in both languages.
