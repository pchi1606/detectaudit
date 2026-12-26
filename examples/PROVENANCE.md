# Example data provenance

`pilot2_scores.csv` (720 rows, scores only, no text) records two judges
scoring 60 texts: 30 human texts from public domain sources and 30 AI
texts generated from templates. Each text has a base score, an unedited
control repeat, and four benign edit variants (punct, synonym, split,
contraction), judged in batches of five on 2026-12-21. The `run`
column is 1 for base and edit rows and 2 for the control repeat, the
second scoring of the unedited text. No personal data
are included. The file is a construction and golden test fixture for
this package; it is not a held out benchmark and does not estimate any
deployed detector flip rate. The shipped CSV is frozen. Regeneration script
`examples/make_pilot2_example.py` in the source tree needs the
original pilot 2 records, which are not shipped; without them it
exits with a message and writes nothing.
