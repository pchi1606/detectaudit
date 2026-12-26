# detectaudit 0.1.0

* Distance to threshold rounds to 10 decimal places in
  both languages; blank class fills from the text's known
  class; NaN identifiers are rejected in Python; JSONL
  splits on newline only; CSVs write NA for missing values
  in both languages; numeric R identifiers print in full.

* Threshold labels pin the decimal mark, so a session with
  `options(OutDec = ",")` still labels threshold 0.5 as
  `t0.5`, matching Python, not `t0,5`. Regression tested.

* Unit scale scores are rounded to 10 decimal places after
  rescaling to percent in both languages, so 0.29 reads as
  exactly 29 at a threshold of 29 instead of
  28.999999999999996 from binary floating point. The R CSV
  reader now rejects an unnamed index column (every row one
  field wider than the header), matching Python.
  `NeedsCompilation: no` is declared. The pilot example
  script requires `--out` and its help and messages say so;
  the fixture guard now has automated tests. The README
  states which commands assume the source tree rather than
  a single edition archive, that `report.md` is Python
  only, and softens the pilot conclusion to match the
  descriptive excess flip guardrail.

* Initial release. Paired stability audit of detector and LLM judge
  scores: control (identical text rescored) flip as the primary
  endpoint, benign edit flip, excess flip over control, drift,
  distance to threshold flip rates, and within class ICC(A,1), with
  nominal pair level Wilson intervals. Python and base R packages
  with the same definitions and tidy schema; outputs match at
  6 decimal places on the shipped example, in code point order
  independent of locale.
* Validation is strict and identical in both languages: plain ASCII
  decimal score text, reserved pooled labels, duplicate and
  ambiguous base/control rows, inconsistent class, and a `kind`
  column that disagrees with `variant` are errors; `score_scale`
  always describes the scores as passed. Variant and class labels
  are trimmed (Unicode whitespace) and ASCII-lowercased; the literal
  identifier `NA` is data. Run labels order naturally on ASCII
  digit runs. Near-miss variant labels and all-scores-at-most-1
  under the percent scale warn in both languages. The Python CLI
  returns exit code 2, with no traceback, for input and output
  errors, and tidy outputs are written as UTF-8.
