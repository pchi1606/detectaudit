"""CLI: detectaudit scores.csv --out audit-out [--thresholds 20,50]"""
from __future__ import annotations

import argparse
import csv
import sys

from .core import _parse_number, audit_scores, load_scores, report, write_tidy


def main(argv=None) -> int:
    """Run the detectaudit command line; return 0, or 2 on input error."""
    ap = argparse.ArgumentParser(
        prog="detectaudit",
        description="Audit stability of detector/LLM judge scores from a score file "
                    "(CSV/JSONL: text_id,judge,run,score,variant[,class]).")
    ap.add_argument("scores", help="score file (.csv or .jsonl)")
    ap.add_argument("--out", help="directory for tidy CSVs + report.md")
    ap.add_argument("--thresholds", default="20,50",
                    help="comma separated verdict thresholds (default 20,50)")
    ap.add_argument("--score-scale", choices=("percent", "unit"), default="percent",
                    help="percent = 0-100 scores (default); unit = 0-1 scores")
    args = ap.parse_args(argv)
    try:
        thresholds = tuple(_parse_number(t) for t in args.thresholds.split(",") if t.strip())
        rows = load_scores(args.scores, score_scale=args.score_scale)
        result = audit_scores(rows, thresholds=thresholds)
        print(report(result), end="")
        if args.out:
            for path in write_tidy(result, args.out):
                print(f"wrote {path}")
    except (ValueError, OSError, csv.Error, OverflowError,
            RecursionError) as exc:
        # Input and output errors alike: clean message, exit 2, no traceback.
        print(f"detectaudit: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
