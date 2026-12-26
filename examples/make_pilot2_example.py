"""Regenerate pilot2_scores.csv from the original pilot 2 records.

Pilot 2 (2026-12-21): 60 texts (30 human public-domain + 30 AI template),
base + unedited control repeat + 4 benign edits, percent-AI prompt,
batched 5/call. Judges: Gemini gemini-3.1-flash-lite, Groq openai/gpt-oss-20b.

The shipped pilot2_scores.csv is a frozen fixture (scores only, no text
bodies). The original pilot 2 records (items.json and the per-judge
scores files) are not shipped with this package, so this script cannot
regenerate the fixture from the shipped files alone. Point it at a
directory holding those records with --pilot2-dir or the
DETECTAUDIT_PILOT2_DIR environment variable. Without them it exits
with a message and writes nothing. It refuses to write to the shipped fixture
path itself (the pilot2_scores.csv beside this script, or the
inst/examples copy) even when records are supplied: pass --out
with a different path to regenerate elsewhere. Earlier wording
claimed it never overwrites the fixture; that was broader than
the guard then in place and is corrected here.
"""
import argparse
import csv
import json
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
JUDGES = {"gemini": "gemini-3.1-flash-lite", "groq": "openai/gpt-oss-20b"}
VARIANT = {"ctrl": "control"}
REQUIRED = ("items.json",) + tuple(f"scores-{key}.json" for key in JUDGES)


def build_rows(pilot2):
    """Build fixture rows from a pilot 2 records directory."""
    items = json.loads((pilot2 / "items.json").read_text(encoding="utf-8"))
    rows = []
    for key, judge in JUDGES.items():
        scores = json.loads(
            (pilot2 / f"scores-{key}.json").read_text(encoding="utf-8"))
        for idx, item in enumerate(items):
            # run 2 marks the control repeat, the second scoring of the
            # unedited text; base and edit rows are run 1.
            rows.append({"text_id": f"t{item['text']:03d}", "judge": judge,
                         "run": 2 if item["kind"] == "ctrl" else 1,
                         "score": scores[str(idx)],
                         "variant": VARIANT.get(item["kind"], item["kind"]),
                         "class": item["origin"]})
    rows.sort(key=lambda r: (r["judge"], r["text_id"], r["variant"]))
    return rows


def main(argv=None):
    """Regenerate the fixture, or explain why it cannot be regenerated."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--pilot2-dir",
        default=os.environ.get("DETECTAUDIT_PILOT2_DIR"),
        help="directory holding the original pilot 2 records "
             "(items.json, scores-gemini.json, scores-groq.json); "
             "those records are not shipped with this package")
    parser.add_argument("--out", default=None,
                        help="output CSV path (required; must differ "
                             "from the shipped fixture paths, which "
                             "are refused)")
    args = parser.parse_args(argv)
    if not args.pilot2_dir:
        print("make_pilot2_example: no pilot 2 records directory given. "
              "The shipped pilot2_scores.csv is a frozen fixture and the "
              "original pilot 2 records are not shipped with this "
              "package, so it cannot be regenerated from the shipped "
              "files alone. Pass --pilot2-dir DIR (or set "
              "DETECTAUDIT_PILOT2_DIR) pointing at those records, "
              "and pass --out PATH with a path other than the "
              "shipped fixture. Nothing was written.",
              file=sys.stderr)
        return 2
    pilot2 = Path(args.pilot2_dir)
    missing = [name for name in REQUIRED if not (pilot2 / name).is_file()]
    if missing:
        print(f"make_pilot2_example: {pilot2} is missing required "
              f"pilot 2 record file(s): {', '.join(missing)}. "
              "Nothing was written.", file=sys.stderr)
        return 2
    if not args.out:
        print("make_pilot2_example: --out PATH is required; the "
              "shipped fixture beside this script is never "
              "overwritten. Nothing was written.",
              file=sys.stderr)
        return 2
    out_path = Path(args.out).resolve()
    fixture_paths = {(HERE / "pilot2_scores.csv").resolve(),
                     (HERE.parent / "inst" / "examples" / "pilot2_scores.csv").resolve()}
    if out_path in fixture_paths:
        print("make_pilot2_example: refusing to overwrite the shipped "
              f"frozen fixture at {out_path}; pass --out with a "
              "different path. Nothing was written.", file=sys.stderr)
        return 2
    rows = build_rows(pilot2)
    if not rows:
        print("make_pilot2_example: pilot 2 records produced no rows. "
              "Nothing was written.", file=sys.stderr)
        return 2
    with Path(args.out).open("w", newline="", encoding="utf-8") as fh:
        writer = csv.DictWriter(fh, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    print(f"wrote {len(rows)} rows to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
