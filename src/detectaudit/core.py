"""detectaudit core: paired stability audit of detector / LLM judge scores.

Score file first. Input rows: text_id, judge, run, score, variant
(optional: class). No detector is called and no text is needed.

Variant semantics
-----------------
- ``base`` (aliases: original, unedited): reference scoring of the text.
- ``control`` (aliases: ctrl, resample, repeat): the *same unedited text*
  scored again. Control pairs measure pure resampling instability, the
  primary endpoint: a verdict that flips on resubmission of identical
  text cannot support a decision on a single score.
- anything else: a benign edit variant (e.g. punct, synonym). Edit pairs
  measure flip under edit; ``excess`` subtracts the control flip rate so
  an edit effect is never claimed for what is only resampling noise.

Verdict at threshold t is ``score >= t``. Scores are percent (0-100)
unless ``score_scale="unit"`` (0-1, rescaled to percent).
"""
from __future__ import annotations

import csv
import json
import math
import re
import statistics
import warnings
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from numbers import Real
from typing import Iterable, Mapping, Sequence

BASE_ALIASES = {"base", "original", "unedited"}
CONTROL_ALIASES = {"control", "ctrl", "resample", "repeat"}
REQUIRED = ("text_id", "judge", "run", "score", "variant")
DISTANCE_BINS = ((0.0, 5.0, "0-5"), (5.0, 10.0, "5-10"),
                 (10.0, 20.0, "10-20"), (20.0, math.inf, "20+"))

_DECIMAL_RE = re.compile(r"[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)"
                         r"(?:[eE][+-]?[0-9]+)?")


def _parse_number(value) -> float:
    """Strict ASCII decimal number, identical grammar to the R package.

    Python float() alone would accept 1_0, non-ASCII digits, inf, and
    nan; R as.numeric() alone would accept 0x10 and 5e. Both languages
    therefore accept only an optional sign, ASCII digits with an
    optional fractional part, and an optional exponent, or a real
    (non-bool) numeric value passed programmatically.
    """
    if isinstance(value, bool):
        raise ValueError("boolean is not a number here")
    if isinstance(value, Real):
        return float(value)
    if isinstance(value, str) and _DECIMAL_RE.fullmatch(value.strip()):
        return float(value.strip())
    raise ValueError(f"{value!r} is not a decimal number")


_ASCII_LOWER = str.maketrans(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")


def _ascii_lower(text: str) -> str:
    """Lowercase ASCII letters only, identically in Python and R.

    Unicode lowercasing is locale and language dependent (for example
    dotted capital I), so non-ASCII letters keep their case in both
    packages and variant/class labels still match exactly.
    """
    return text.translate(_ASCII_LOWER)


def _kind(variant: str) -> str:
    """Classify a variant label as base, control, or edit."""
    v = _ascii_lower(variant.strip())
    if v in BASE_ALIASES:
        return "base"
    if v in CONTROL_ALIASES:
        return "control"
    return "edit"


def _edit_distance(a: str, b: str) -> int:
    """Levenshtein distance, for near-miss variant typo warnings."""
    prev = list(range(len(b) + 1))
    for i, ca in enumerate(a, 1):
        cur = [i]
        for j, cb in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[-1] + 1, prev[j - 1] + (ca != cb)))
        prev = cur
    return prev[-1]


def _natural_key(text: str) -> tuple:
    """Natural sort key: digit runs compare numerically (run 2 before 10).

    Ties (e.g. run "01" vs "1") break on the original string, code point
    order, so ordering stays deterministic and locale independent.
    """
    parts = []
    # ASCII digits only, as in R: Unicode digit characters (superscript
    # two, Arabic-Indic digits) are ordinary text chunks, never numbers.
    for chunk in re.split(r"([0-9]+)", text):
        if chunk and chunk[0] in "0123456789":
            parts.append((0, int(chunk), ""))
        elif chunk:
            parts.append((1, 0, chunk))
    return (tuple(parts), text)


def _validate_thresholds(thresholds: Sequence[float]) -> tuple[float, ...]:
    """Return thresholds as floats, rejecting empty/duplicate/out of range."""
    if isinstance(thresholds, (str, bytes)):
        raise ValueError("thresholds must be numeric values in 0-100")
    try:
        items = tuple(thresholds)
    except TypeError:
        raise ValueError("thresholds must be numeric values in 0-100") from None
    if not items or any(isinstance(t, (bool, str, bytes)) for t in items):
        raise ValueError("thresholds must be numeric values in 0-100")
    try:
        vals = tuple(_parse_number(t) for t in items)
    except (TypeError, ValueError):
        raise ValueError("thresholds must be numeric values in 0-100") from None
    if any(not math.isfinite(t) or t < 0 or t > 100 for t in vals):
        raise ValueError("thresholds must be numeric values in 0-100")
    if len(set(vals)) != len(vals):
        raise ValueError("thresholds must not contain duplicates")
    if len({_thr_label(t) for t in vals}) != len(vals):
        raise ValueError("thresholds are too close to label distinctly")
    return vals


def _class_label(r: Mapping) -> str:
    """Class from class/origin/label; blank, None, or NaN falls through."""
    for key in ("class", "origin", "label"):
        v = r.get(key)
        if v is None or (isinstance(v, float) and math.isnan(v)):
            continue
        text = _ascii_lower(str(v).strip())
        if text:
            return text
    return ""


def normalise_rows(rows: Iterable[Mapping], score_scale: str = "percent",
                   _warn: bool = True) -> list[dict]:
    """Validate score rows and return the canonical schema.

    Variant and class are trimmed and ASCII-lowercased so case variants do not
    split groups. A text_id must carry one consistent nonempty class.
    Boolean scores are rejected (they are not percent scores). Reserved
    labels are rejected: class ``all`` is the pooled row and variant
    ``all_edits`` is the pooled edit row, so user rows with those labels
    would silently merge with or replace pooled output. Two base rows
    (aliases included) for one judge, text, and run are rejected because
    the edit reference would be ambiguous, as are two control rows
    (aliases included), which would duplicate control pairs.
    """
    if score_scale not in ("percent", "unit"):
        raise ValueError(f"score_scale must be 'percent' or 'unit', got {score_scale!r}")
    out, seen, seen_bases, seen_controls = [], set(), set(), set()
    for i, r in enumerate(rows):
        missing = [c for c in REQUIRED
                   if r.get(c) is None
                   or (isinstance(r.get(c), float)
                       and math.isnan(r.get(c)))
                   or str(r.get(c)).strip() == ""]
        if missing:
            raise ValueError(f"row {i}: missing required field(s) {missing}")
        if isinstance(r["score"], bool):
            raise ValueError(f"row {i}: score {r['score']!r} is not numeric")
        try:
            score = _parse_number(r["score"])
        except (TypeError, ValueError):
            raise ValueError(f"row {i}: score {r['score']!r} is not numeric") from None
        if score_scale == "unit":
            # Round after scaling: 0.29 * 100 is
            # 28.999999999999996 in binary floating point, which
            # would read as below a threshold of 29. Rounding
            # to 10 decimal places restores the stated decimal
            # value; a score genuinely below threshold by more
            # than 1e-10 percent still reads below.
            score = round(score * 100.0, 10)
        if not 0.0 <= score <= 100.0:
            raise ValueError(f"row {i}: score {score} outside 0-100 "
                             "(use score_scale='unit' for 0-1 scores)")
        row = {
            "text_id": str(r["text_id"]).strip(), "judge": str(r["judge"]).strip(),
            "run": str(r["run"]).strip(), "score": score,
            "variant": _ascii_lower(str(r["variant"]).strip()),
            "class": _class_label(r),
        }
        if row["variant"] == "all_edits":
            raise ValueError("variant 'all_edits' is reserved for the pooled edit row")
        if row["class"] == "all":
            raise ValueError("class 'all' is reserved for the pooled class row")
        row["kind"] = _kind(row["variant"])
        if "kind" in r and _ascii_lower(str(r["kind"]).strip()) != row["kind"]:
            raise ValueError(
                f"row {i}: kind {r['kind']!r} disagrees with variant "
                f"{row['variant']!r}; drop it or fix it")
        key = (row["judge"], row["text_id"], row["run"], row["variant"])
        if key in seen:
            raise ValueError(f"duplicate row for judge/text_id/run/variant {key}")
        seen.add(key)
        if row["kind"] == "control":
            ctrl_key = (row["judge"], row["text_id"], row["run"])
            if ctrl_key in seen_controls:
                raise ValueError(
                    f"multiple control rows for judge/text_id/run {ctrl_key}: "
                    "aliases would duplicate control pairs")
            seen_controls.add(ctrl_key)
        if row["kind"] == "base":
            base_key = (row["judge"], row["text_id"], row["run"])
            if base_key in seen_bases:
                raise ValueError(
                    f"multiple base rows for judge/text_id/run {base_key}: "
                    "the edit reference would be ambiguous")
            seen_bases.add(base_key)
        out.append(row)
    if not out:
        raise ValueError("no score rows")
    classes: dict[str, str] = {}
    for row in out:
        if row["class"]:
            prior = classes.setdefault(row["text_id"], row["class"])
            if prior != row["class"]:
                raise ValueError(
                    f"text_id {row['text_id']!r} has inconsistent class "
                    f"{prior!r} and {row['class']!r}")
    for row in out:
        if not row["class"] and row["text_id"] in classes:
            row["class"] = classes[row["text_id"]]
    if _warn and score_scale == "percent" and all(r["score"] <= 1.0 for r in out):
        warnings.warn(
            "all scores are <= 1 but score_scale='percent' reads them as "
            "0-1 percent; pass score_scale='unit' if these are 0-1 scores",
            UserWarning, stacklevel=2)
    aliases = sorted(BASE_ALIASES | CONTROL_ALIASES)
    for variant in sorted({r["variant"] for r in out if r["kind"] == "edit"}) if _warn else []:
        near = [a for a in aliases if _edit_distance(variant, a) <= 2]
        if near:
            warnings.warn(
                f"variant '{variant}' is read as a benign edit variant but "
                f"is close to reserved label(s) {', '.join(near)}; "
                "check for a typo",
                UserWarning, stacklevel=2)
    return out


def load_scores(path: str | Path, score_scale: str = "percent") -> list[dict]:
    """Load a .csv or .jsonl score file."""
    p = Path(path)
    if p.suffix.lower() == ".jsonl":
        rows = []
        for n, line in enumerate(p.read_bytes().decode("utf-8-sig").split("\n"), 1):
            if not line.strip():
                continue
            try:
                obj = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"line {n}: invalid JSON ({exc.msg})") from None
            if not isinstance(obj, Mapping):
                raise ValueError(f"line {n}: expected a JSON object")
            rows.append(obj)
    elif p.suffix.lower() == ".csv":
        with p.open(encoding="utf-8-sig", newline="") as fh:
            reader = csv.DictReader(fh)
            if reader.fieldnames is not None and len(set(reader.fieldnames)) != len(reader.fieldnames):
                raise ValueError("duplicate column name(s) in CSV header")
            try:
                rows = list(reader)
            except csv.Error as exc:
                raise ValueError(f"invalid CSV ({exc})") from None
            if any(None in r or any(v is None for v in r.values()) for r in rows):
                raise ValueError("CSV rows must have the same number of fields as the header")
    else:
        raise ValueError(f"unsupported score file {p.name!r}: use .csv or .jsonl")
    # No warning here: audit_scores/make_pairs warn once on the same rows,
    # so the documented load-then-audit flow does not warn twice.
    return normalise_rows(rows, score_scale=score_scale, _warn=False)


def _thr_label(t: float) -> str:
    """Column label for a threshold, e.g. t20 or t12.5."""
    return f"t{float(t):.10g}"


def make_pairs(rows, thresholds: Sequence[float] = (20, 50),
               score_scale: str = "percent") -> tuple[list[dict], int]:
    """Paired comparisons. Returns (pairs, n_unpaired_edit_rows).

    Rows are validated and normalised first, exactly as in audit_scores:
    ``score_scale`` describes the scores as passed (``"unit"`` rescales
    0-1 scores, kind key or not), so raw rows and load_scores rows are
    both accepted. Control pairs: every unordered pair of unedited
    (base/control) rows for a judge+text. Edit pairs: each edit row
    against the base row of the same run if present, else the first base
    row in natural run order (run 2 before run 10).
    """
    thresholds = _validate_thresholds(thresholds)
    rows = normalise_rows(list(rows), score_scale)
    return _make_pairs_norm(rows, thresholds)


def _make_pairs_norm(rows: list[dict], thresholds) -> tuple[list[dict], int]:
    """make_pairs on already normalised percent rows (no revalidation)."""
    by_text: dict[tuple, list[dict]] = defaultdict(list)
    for r in rows:
        by_text[(r["judge"], r["text_id"])].append(r)
    pairs, unpaired = [], 0
    for (judge, text_id), rs in sorted(by_text.items()):
        unedited = sorted((r for r in rs if r["kind"] in ("base", "control")),
                          key=lambda r: (_natural_key(r["run"]),
                                 0 if r["kind"] == "base" else 1,
                                 r["variant"]))
        bases = [r for r in unedited if r["kind"] == "base"]
        combos = [(unedited[i], unedited[j])
                  for i in range(len(unedited)) for j in range(i + 1, len(unedited))]
        for ref, cur in combos:
            pairs.append(_pair(judge, text_id, "control", "control", ref, cur, thresholds))
        for cur in sorted((r for r in rs if r["kind"] == "edit"),
                          key=lambda r: (r["variant"], _natural_key(r["run"]))):
            ref = next((b for b in bases if b["run"] == cur["run"]), bases[0] if bases else None)
            if ref is None:
                unpaired += 1
                continue
            pairs.append(_pair(judge, text_id, "edit", cur["variant"], ref, cur, thresholds))
    return pairs, unpaired


def _pair(judge, text_id, kind, variant, ref, cur, thresholds) -> dict:
    """One pair row: drift, flip, and distance to threshold per threshold."""
    p = {"judge": judge, "text_id": text_id, "class": cur["class"] or ref["class"],
         "kind": kind, "variant": variant, "ref_run": ref["run"], "run": cur["run"],
         "ref_score": ref["score"], "score": cur["score"],
         "drift": cur["score"] - ref["score"],
         "abs_drift": abs(cur["score"] - ref["score"])}
    for t in thresholds:
        lab = _thr_label(t)
        p[f"flip_{lab}"] = int((ref["score"] >= t) != (cur["score"] >= t))
        p[f"dist_{lab}"] = round(abs(ref["score"] - t), 10)
    return p


def _wilson(k: int, n: int, z: float = 1.959964) -> tuple[float, float]:
    """Wilson score interval for a binomial proportion k/n."""
    if n == 0:
        return (math.nan, math.nan)
    phat, den = k / n, 1 + z * z / n
    centre = (phat + z * z / (2 * n)) / den
    half = z * math.sqrt(phat * (1 - phat) / n + z * z / (4 * n * n)) / den
    return (max(0.0, centre - half), min(1.0, centre + half))


def _groups(pairs, keys):
    """Group pair rows by the tuple of values at keys."""
    g = defaultdict(list)
    for p in pairs:
        g[tuple(p[k] for k in keys)].append(p)
    return g


def _check_pair_columns(pairs, thresholds) -> None:
    """Error clearly if pairs lack flip/dist columns for thresholds."""
    if not pairs:
        return
    need = {f"{p}_{_thr_label(t)}" for t in thresholds for p in ("flip", "dist")}
    missing = sorted(need - set(pairs[0]))
    if missing:
        raise ValueError(
            f"pairs were not built with these thresholds; missing column(s) {missing}")


def flip_summary(pairs, thresholds=(20, 50)) -> list[dict]:
    """One row per judge x kind x variant x class x threshold.

    Two distinct poolings, never to be conflated: variant ``all_edits``
    pools every edit variant (one extra row per judge, class, and
    threshold), while class ``all`` pools every class; a row can carry
    both. Other class rows are within class.

    The Wilson interval is nominal and pair level: pairs that share a text
    or a reference row are not independent, so with more than one pair per
    text the interval understates uncertainty. Read ``n_texts`` beside
    ``n_pairs``; no cluster adjustment is made.
    """
    thresholds = _validate_thresholds(thresholds)
    _check_pair_columns(pairs, thresholds)
    out = []
    classes = ["all"] + sorted({p["class"] for p in pairs if p["class"]})
    for cls in classes:
        sub = pairs if cls == "all" else [p for p in pairs if p["class"] == cls]
        grouped = dict(_groups(sub, ("judge", "kind", "variant")))
        for judge in sorted({p["judge"] for p in sub if p["kind"] == "edit"}):
            grouped[(judge, "edit", "all_edits")] = [
                p for p in sub if p["judge"] == judge and p["kind"] == "edit"]
        for (judge, kind, variant), ps in sorted(grouped.items()):
            for t in thresholds:
                lab = _thr_label(t)
                flips = sum(p[f"flip_{lab}"] for p in ps)
                lo, hi = _wilson(flips, len(ps))
                out.append({
                    "judge": judge, "kind": kind, "variant": variant, "class": cls,
                    "threshold": t, "n_pairs": len(ps),
                    "n_texts": len({p["text_id"] for p in ps}),
                    "n_flips": flips, "flip_rate": flips / len(ps),
                    "flip_ci_lo": lo, "flip_ci_hi": hi,
                    "mean_drift": statistics.fmean(p["drift"] for p in ps),
                    "mean_abs_drift": statistics.fmean(p["abs_drift"] for p in ps),
                    "median_abs_drift": statistics.median(p["abs_drift"] for p in ps),
                    "max_abs_drift": max(p["abs_drift"] for p in ps)})
    return out


def excess_flip(summary: list[dict]) -> list[dict]:
    """Edit flip rate minus control flip rate, per judge/variant/class/threshold.

    Descriptive difference only: no interval is computed, and the edit and
    control pairs share texts and reference rows, so a small excess is not
    by itself evidence of an edit effect.
    """
    ctrl = {(s["judge"], s["class"], s["threshold"]): s["flip_rate"]
            for s in summary if s["kind"] == "control"}
    return [{"judge": s["judge"], "variant": s["variant"], "class": s["class"],
             "threshold": s["threshold"], "edit_flip_rate": s["flip_rate"],
             "control_flip_rate": ctrl.get((s["judge"], s["class"], s["threshold"]), math.nan),
             "excess_flip_rate": s["flip_rate"] - ctrl.get(
                 (s["judge"], s["class"], s["threshold"]), math.nan)}
            for s in summary if s["kind"] == "edit"]


def distance_summary(pairs, thresholds=(20, 50)) -> list[dict]:
    """Flip rate by reference score distance to threshold (bins [lo,hi))."""
    thresholds = _validate_thresholds(thresholds)
    _check_pair_columns(pairs, thresholds)
    out = []
    for (judge, kind), ps in sorted(_groups(pairs, ("judge", "kind")).items()):
        for t in thresholds:
            lab = _thr_label(t)
            for lo, hi, name in DISTANCE_BINS:
                sub = [p for p in ps if lo <= p[f"dist_{lab}"] < hi]
                if sub:
                    flips = sum(p[f"flip_{lab}"] for p in sub)
                    out.append({"judge": judge, "kind": kind, "threshold": t,
                                "distance_bin": name, "n_pairs": len(sub),
                                "n_flips": flips, "flip_rate": flips / len(sub)})
    return out


def icc_a1(paired: Sequence[tuple[float, float]]) -> float:
    """ICC(A,1): two way random effects, absolute agreement, single measure.

    Shrout-Fleiss ICC(2,1) on an n x 2 matrix (reference, repeat/variant).
    Returns nan for n<2 or zero total variance. Near zero/negative values
    under floor or ceiling range restriction are not instability evidence;
    read with mean_abs_drift and the reference score spread.
    """
    paired = list(paired)
    for pair in paired:
        if len(pair) != 2:
            raise ValueError("paired must contain (reference, repeat) pairs")
        if any(isinstance(v, bool) or not isinstance(v, Real)
               for v in pair):
            raise ValueError("paired scores must be numeric")
    if any(not math.isfinite(v) for pair in paired for v in pair):
        return math.nan
    n, k = len(paired), 2
    if n < 2:
        return math.nan
    vals = [v for pair in paired for v in pair]
    grand = statistics.fmean(vals)
    row_means = [statistics.fmean(p) for p in paired]
    col_means = [statistics.fmean(p[j] for p in paired) for j in range(k)]
    ssr = k * sum((m - grand) ** 2 for m in row_means)
    ssc = n * sum((m - grand) ** 2 for m in col_means)
    sse = sum((paired[i][j] - row_means[i] - col_means[j] + grand) ** 2
              for i in range(n) for j in range(k))
    if ssr + ssc + sse <= 1e-12:
        return math.nan
    msr, msc, mse = ssr / (n - 1), ssc / (k - 1), sse / ((n - 1) * (k - 1))
    den = msr + (k - 1) * mse + k * (msc - mse) / n
    return (msr - mse) / den if den != 0 else math.nan


def icc_within(pairs, thresholds=(20, 50)) -> list[dict]:
    """ICC(A,1) + agreement per judge x variant, within class and pooled.

    Two distinct poolings: variant ``all_edits`` pools every edit
    variant, while class ``all`` pools every class; a row can carry both.

    Class ``all`` rows are inflated by between class
    separation when classes sit at opposite ends of the scale; headline
    the within class rows. Rows where a text contributes more than one
    pair (pooled ``all_edits``, or several unedited repeats) repeat that
    text, so their ICC is a descriptive pair level value, not an
    independent subject ICC; headline one pair per text rows.
    """
    thresholds = _validate_thresholds(thresholds)
    _check_pair_columns(pairs, thresholds)
    out = []
    classes = ["all"] + sorted({p["class"] for p in pairs if p["class"]})
    for cls in classes:
        sub = pairs if cls == "all" else [p for p in pairs if p["class"] == cls]
        grouped = dict(_groups(sub, ("judge", "kind", "variant")))
        for judge in sorted({p["judge"] for p in sub if p["kind"] == "edit"}):
            grouped[(judge, "edit", "all_edits")] = [
                p for p in sub if p["judge"] == judge and p["kind"] == "edit"]
        for (judge, kind, variant), ps in sorted(grouped.items()):
            ref = [p["ref_score"] for p in ps]
            ref_sd = statistics.pstdev(ref) if len(ref) > 1 else 0.0
            row = {"judge": judge, "kind": kind, "variant": variant, "class": cls,
                   "n_pairs": len(ps), "icc_a1": icc_a1([(p["ref_score"], p["score"]) for p in ps]),
                   "mean_abs_drift": statistics.fmean(p["abs_drift"] for p in ps),
                   "ref_score_sd": ref_sd,
                   "range_restricted": int(ref_sd < 5.0)}
            for t in thresholds:
                lab = _thr_label(t)
                row[f"agreement_{lab}"] = 1 - statistics.fmean(p[f"flip_{lab}"] for p in ps)
            out.append(row)
    return out


@dataclass
class AuditResult:
    """Tidy audit tables plus row/pair counts and thresholds used."""
    pairs: list[dict]
    summary: list[dict]
    excess: list[dict]
    distance: list[dict]
    icc: list[dict]
    thresholds: tuple = (20, 50)
    n_rows: int = 0
    n_unpaired_edit_rows: int = 0
    meta: dict = field(default_factory=dict)


def audit_scores(rows, thresholds: Sequence[float] = (20, 50),
                 score_scale: str = "percent") -> AuditResult:
    """Audit score rows (mappings, or already normalised rows from load_scores).

    Rows are revalidated. ``score_scale`` always describes the scores as
    passed: a ``kind`` key never marks rows as already normalised, so raw
    0-1 rows carrying kind rescale under ``score_scale="unit"`` instead of
    silently reading as percent. Rows from load_scores are already
    percent, so leave the default for them. A kind that disagrees with
    variant is an error.
    """
    thresholds = _validate_thresholds(thresholds)
    norm = normalise_rows(list(rows), score_scale)
    pairs, unpaired = _make_pairs_norm(norm, thresholds)
    summary = flip_summary(pairs, thresholds)
    return AuditResult(pairs=pairs, summary=summary, excess=excess_flip(summary),
                       distance=distance_summary(pairs, thresholds),
                       icc=icc_within(pairs, thresholds), thresholds=tuple(thresholds),
                       n_rows=len(norm), n_unpaired_edit_rows=unpaired)


def _fmt(x, nd=3):
    """Format a number for the report; NA for missing or nan."""
    return "NA" if x is None or (isinstance(x, float) and math.isnan(x)) else f"{x:.{nd}f}"


def report(result: AuditResult) -> str:
    """Plain text report; control flip first, within class ICC before pooled."""
    lines = ["# detectaudit report", "",
             f"Score rows: {result.n_rows}; pairs: {len(result.pairs)}; "
             f"unpaired edit rows (no base): {result.n_unpaired_edit_rows}.",
             "Verdict = score >= threshold. Control = identical text rescored "
             "(resampling instability, primary). Excess = edit flip minus control flip "
             "(descriptive, no interval). Wilson intervals are nominal pair level: "
             "pairs sharing a text are not independent, so they understate "
             "uncertainty when a text contributes more than one pair. "
             "Flip lines below pool all classes; within class rows "
             "are in summary.csv.", ""]
    for s in result.summary:
        if s["class"] != "all":
            continue
        lines.append(f"- {s['judge']} | {s['kind']}/{s['variant']} | thr {s['threshold']:.10g}: "
                     f"flip {s['n_flips']}/{s['n_pairs']} = {_fmt(s['flip_rate'])} "
                     f"(95% Wilson {_fmt(s['flip_ci_lo'])}-{_fmt(s['flip_ci_hi'])}), "
                     f"mean |drift| {_fmt(s['mean_abs_drift'], 1)}, max {_fmt(s['max_abs_drift'], 1)}")
    lines += ["", "## Excess edit flip over control (all classes)"]
    for e in result.excess:
        if e["class"] == "all":
            lines.append(f"- {e['judge']} | {e['variant']} | thr {e['threshold']:.10g}: "
                         f"excess {_fmt(e['excess_flip_rate'])} "
                         f"(edit {_fmt(e['edit_flip_rate'])}, control {_fmt(e['control_flip_rate'])})")
    lines += ["", "## ICC(A,1) by class (within class rows first; pooled 'all' rows last, inflated by class separation)"]
    for r in sorted(result.icc, key=lambda r: (r["class"] == "all", r["judge"],
                                               r["kind"], r["variant"], r["class"])):
        note = " [range restricted: read drift, not ICC]" if r["range_restricted"] else ""
        lines.append(f"- {r['judge']} | {r['kind']}/{r['variant']} | class {r['class']}: "
                     f"ICC {_fmt(r['icc_a1'])}, n={r['n_pairs']}, "
                     f"mean |drift| {_fmt(r['mean_abs_drift'], 1)}{note}")
    lines += ["", "Audit only: this measures verdict stability. It does not "
              "detect AI text and provides no evasion/humanising feature."]
    return "\n".join(lines) + "\n"


_EMPTY_FIELDS = {
    "pairs": lambda th: ["judge", "text_id", "class", "kind", "variant",
                         "ref_run", "run", "ref_score", "score", "drift",
                         "abs_drift"] + [f"{p}_{_thr_label(t)}" for t in th
                                         for p in ("flip", "dist")],
    "summary": lambda th: ["judge", "kind", "variant", "class", "threshold",
                           "n_pairs", "n_texts", "n_flips", "flip_rate",
                           "flip_ci_lo", "flip_ci_hi", "mean_drift",
                           "mean_abs_drift", "median_abs_drift", "max_abs_drift"],
    "excess": lambda th: ["judge", "variant", "class", "threshold",
                          "edit_flip_rate", "control_flip_rate",
                          "excess_flip_rate"],
    "distance": lambda th: ["judge", "kind", "threshold", "distance_bin",
                            "n_pairs", "n_flips", "flip_rate"],
    "icc": lambda th: ["judge", "kind", "variant", "class", "n_pairs",
                       "icc_a1", "mean_abs_drift", "ref_score_sd",
                       "range_restricted"] + [f"agreement_{_thr_label(t)}"
                                              for t in th],
}


def write_tidy(result: AuditResult, outdir: str | Path) -> list[Path]:
    """Write the five tidy CSVs plus report.md; empty tables keep headers."""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    written = []
    for name, table in (("pairs", result.pairs), ("summary", result.summary),
                        ("excess", result.excess), ("distance", result.distance),
                        ("icc", result.icc)):
        path = out / f"{name}.csv"
        fields = list(table[0]) if table else _EMPTY_FIELDS[name](result.thresholds)
        with path.open("w", newline="", encoding="utf-8") as fh:
            w = csv.DictWriter(fh, fieldnames=fields)
            if fields:
                w.writeheader()
                w.writerows(
                    {k: ("NA" if isinstance(v, float)
                         and math.isnan(v) else v)
                     for k, v in row.items()} for row in table)
        written.append(path)
    (out / "report.md").write_text(report(result), encoding="utf-8")
    written.append(out / "report.md")
    return written
