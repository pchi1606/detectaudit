"""unittest suite (also runs under pytest). Run: PYTHONPATH=src python3 -m unittest discover -s tests"""
import csv
import json
import math
import sys
import tempfile
import unittest
import warnings
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from detectaudit import (audit_scores, icc_a1, load_scores, make_pairs,
                         report, write_tidy)  # noqa: E402
from detectaudit.cli import main  # noqa: E402

EXAMPLE = Path(__file__).resolve().parents[1] / "examples" / "pilot2_scores.csv"


def rows(*specs):
    return [{"text_id": t, "judge": "j", "run": r, "score": s, "variant": v, "class": c}
            for t, r, s, v, c in specs]


class TestPairsAndFlips(unittest.TestCase):
    def setUp(self):
        self.result = audit_scores(rows(
            ("a", 1, 10, "base", "human"), ("a", 2, 25, "control", "human"),
            ("a", 1, 60, "punct", "human"),
            ("b", 1, 90, "base", "ai"), ("b", 2, 85, "control", "ai"),
            ("b", 1, 40, "punct", "ai")))

    def test_control_flip_is_resampling(self):
        s = [x for x in self.result.summary if x["kind"] == "control"
             and x["class"] == "all" and x["threshold"] == 20][0]
        self.assertEqual((s["n_flips"], s["n_pairs"]), (1, 2))
        self.assertAlmostEqual(s["mean_abs_drift"], 10.0)

    def test_edit_flip_and_excess(self):
        e = [x for x in self.result.excess if x["class"] == "all" and x["variant"] == "punct" and x["threshold"] == 50][0]
        self.assertAlmostEqual(e["edit_flip_rate"], 1.0)
        self.assertAlmostEqual(e["control_flip_rate"], 0.0)
        self.assertAlmostEqual(e["excess_flip_rate"], 1.0)

    def test_threshold_boundary_is_flagged(self):
        r = audit_scores(rows(("a", 1, 19, "base", ""), ("a", 2, 20, "control", "")))
        self.assertEqual(r.pairs[0]["flip_t20"], 1)
        self.assertEqual(r.pairs[0]["dist_t20"], 1.0)

    def test_distance_bins(self):
        d = {(x["kind"], x["distance_bin"]): x for x in self.result.distance
             if x["threshold"] == 20}
        self.assertEqual(d[("control", "10-20")]["flip_rate"], 1.0)   # ref 10, dist 10
        self.assertEqual(d[("control", "20+")]["flip_rate"], 0.0)     # ref 90

    def test_multiple_unedited_runs_all_pairs(self):
        r = audit_scores(rows(("a", 1, 10, "base", ""), ("a", 2, 30, "control", ""),
                              ("a", 3, 15, "control", "")))
        self.assertEqual(len(r.pairs), 3)  # 3 choose 2

    def test_unpaired_edit_counted_not_paired(self):
        r = audit_scores(rows(("a", 1, 10, "punct", ""), ("b", 1, 10, "base", ""),
                              ("b", 2, 12, "control", "")))
        self.assertEqual(r.n_unpaired_edit_rows, 1)
        self.assertEqual(len(r.pairs), 1)


class TestIcc(unittest.TestCase):
    def test_perfect_agreement(self):
        self.assertAlmostEqual(icc_a1([(10, 10), (50, 50), (90, 90)]), 1.0)

    def test_known_value(self):
        # Hand-checked Shrout-Fleiss ICC(2,1) for these pairs.
        self.assertAlmostEqual(icc_a1([(10, 12), (20, 18), (30, 33), (40, 37)]),
                               0.9788, places=3)

    def test_degenerate_is_nan(self):
        self.assertTrue(math.isnan(icc_a1([(5, 5)])))
        self.assertTrue(math.isnan(icc_a1([(5, 5), (5, 5)])))

    def test_within_class_rows_and_range_flag(self):
        r = audit_scores(rows(("a", 1, 1, "base", "human"), ("a", 2, 2, "control", "human"),
                              ("b", 1, 2, "base", "human"), ("b", 2, 1, "control", "human")))
        human = [x for x in r.icc if x["class"] == "human"][0]
        self.assertEqual(human["range_restricted"], 1)
        self.assertAlmostEqual(human["agreement_t20"], 1.0)


class TestInput(unittest.TestCase):
    def test_csv_and_jsonl_and_unit_scale(self):
        data = [{"text_id": "a", "judge": "j", "run": 1, "score": 0.1, "variant": "base"},
                {"text_id": "a", "judge": "j", "run": 2, "score": 0.6, "variant": "control"}]
        with tempfile.TemporaryDirectory() as td:
            jp = Path(td) / "s.jsonl"
            jp.write_text("\n".join(json.dumps(d) for d in data))
            loaded = load_scores(jp, score_scale="unit")
            self.assertEqual([r["score"] for r in loaded], [10.0, 60.0])
            cp = Path(td) / "s.csv"
            with cp.open("w", newline="") as fh:
                w = csv.DictWriter(fh, fieldnames=list(data[0])); w.writeheader(); w.writerows(
                    [{**d, "score": d["score"] * 100} for d in data])
            self.assertEqual(len(load_scores(cp)), 2)

    def test_validation_errors(self):
        with self.assertRaises(ValueError):  # duplicate
            audit_scores(rows(("a", 1, 10, "base", ""), ("a", 1, 11, "base", "")))
        with self.assertRaises(ValueError):  # out of range
            audit_scores(rows(("a", 1, 101, "base", "")))
        with self.assertRaises(ValueError):  # missing field
            audit_scores([{"text_id": "a", "judge": "j", "run": 1, "variant": "base"}])

    def test_cli_writes_tidy(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "out"
            self.assertEqual(main([str(EXAMPLE), "--out", str(out)]), 0)
            for name in ("pairs", "summary", "excess", "distance", "icc"):
                self.assertTrue((out / f"{name}.csv").exists(), name)
            self.assertIn("control", (out / "report.md").read_text())


class TestPilot2Golden(unittest.TestCase):
    """Example data must reproduce pilot2/RESULT.md headline numbers."""

    @classmethod
    def setUpClass(cls):
        cls.result = audit_scores(load_scores(EXAMPLE))

    def _summary(self, judge, kind, threshold):
        ps = [p for p in self.result.pairs if p["judge"] == judge and p["kind"] == kind]
        lab = f"flip_t{threshold}"
        return sum(p[lab] for p in ps), len(ps)

    def test_groq_control_flip(self):
        self.assertEqual(self._summary("openai/gpt-oss-20b", "control", 20), (12, 60))
        self.assertEqual(self._summary("openai/gpt-oss-20b", "control", 50), (20, 60))

    def test_groq_edit_flip_rates_at_thresholds(self):
        self.assertEqual(self._summary("openai/gpt-oss-20b", "edit", 20), (49, 240))
        self.assertEqual(self._summary("openai/gpt-oss-20b", "edit", 50), (80, 240))

    def test_gemini_stable(self):
        self.assertEqual(self._summary("gemini-3.1-flash-lite", "control", 20), (0, 60))
        self.assertEqual(self._summary("gemini-3.1-flash-lite", "edit", 20), (1, 240))
        self.assertEqual(self._summary("gemini-3.1-flash-lite", "edit", 50), (0, 240))



class TestValidationAndPooled(unittest.TestCase):
    def rows(self, variant="Punct", cls="Human"):
        return [{"text_id": "a", "judge": "j", "run": "1", "score": 10,
                 "variant": "base", "class": cls},
                {"text_id": "a", "judge": "j", "run": "2", "score": 90,
                 "variant": "control", "class": cls},
                {"text_id": "a", "judge": "j", "run": "1", "score": 80,
                 "variant": variant, "class": cls}]

    def test_case_normalised_and_pooled_edit_row(self):
        r = audit_scores(self.rows())
        pooled = [s for s in r.summary if s["variant"] == "all_edits"
                  and s["class"] == "all" and s["threshold"] == 20]
        self.assertEqual(len(pooled), 1)
        self.assertEqual((pooled[0]["n_flips"], pooled[0]["n_pairs"]), (1, 1))
        self.assertTrue(all(s["variant"] == s["variant"].lower()
                            for s in r.summary))
        icc_pooled = [x for x in r.icc if x["variant"] == "all_edits"
                      and x["class"] == "all"]
        self.assertEqual(len(icc_pooled), 1)
        self.assertEqual(icc_pooled[0]["n_pairs"], 1)

    def test_bool_score_and_bad_thresholds_rejected(self):
        rows = self.rows(); rows[0]["score"] = True
        with self.assertRaises(ValueError):
            audit_scores(rows)
        for bad in [(), (20, 20), (-1,), (101,), (float("nan"),)]:
            with self.assertRaises(ValueError):
                audit_scores(self.rows(), thresholds=bad)

    def test_inconsistent_class_rejected(self):
        rows = self.rows(); rows[1]["class"] = "ai"
        with self.assertRaises(ValueError):
            audit_scores(rows)


class TestReservedAndAmbiguousLabels(unittest.TestCase):
    """Pooled output labels and ambiguous references must not merge silently."""

    def test_reserved_class_and_variant_rejected(self):
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", "all"),
                              ("a", 2, 90, "control", "all")))
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", ""),
                              ("a", 1, 90, "all_edits", "")))

    def test_blank_identifiers_and_string_thresholds_rejected(self):
        with self.assertRaises(ValueError):
            audit_scores(rows((" ", 1, 10, "base", "")))
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", "")), thresholds="20")

    def test_double_base_alias_same_run_rejected(self):
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", ""),
                              ("a", 1, 90, "original", ""),
                              ("a", 1, 90, "punct", "")))

    def test_report_labels_intervals_nominal_and_excess_descriptive(self):
        r = audit_scores(rows(("a", 1, 10, "base", ""),
                              ("a", 2, 90, "control", ""),
                              ("a", 1, 90, "punct", "")))
        text = report(r)
        self.assertIn("nominal pair level", text)
        self.assertIn("descriptive, no interval", text)


class TestMajor3Fixes(unittest.TestCase):
    def test_duplicate_control_alias_same_run_rejected(self):
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", ""), ("a", 2, 90, "control", ""),
                              ("a", 2, 90, "ctrl", "")))

    def test_bool_threshold_generator_and_label_collision_rejected(self):
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", "")), thresholds=(t for t in [True, 50]))
        with self.assertRaises(ValueError):
            audit_scores(rows(("a", 1, 10, "base", "")), thresholds=(20, 20.0000000001))

    def test_threshold_labels_canonical(self):
        r = audit_scores(rows(("a", 1, 10, "base", ""), ("a", 2, 90, "control", "")),
                         thresholds=(99.999999, 0.000001))
        self.assertIn("flip_t99.999999", r.pairs[0])
        self.assertIn("flip_t1e-06", r.pairs[0])

    def test_class_fallback_whitespace_and_nan(self):
        from detectaudit.core import normalise_rows
        r = normalise_rows([{"text_id": "a", "judge": "j", "run": 1, "score": 10,
                             "variant": "base", "class": " ", "origin": "Human"}])
        self.assertEqual(r[0]["class"], "human")
        r = normalise_rows([{"text_id": "a", "judge": "j", "run": 1, "score": 10,
                             "variant": "base", "class": float("nan"), "label": "AI"}])
        self.assertEqual(r[0]["class"], "ai")

    def test_icc_non_numeric_and_summary_threshold_mismatch(self):
        with self.assertRaises(ValueError):
            icc_a1([("a", "b"), ("c", "d")])
        from detectaudit import flip_summary, make_pairs
        from detectaudit.core import normalise_rows
        pairs, _ = make_pairs(normalise_rows(
            rows(("a", 1, 10, "base", ""), ("a", 2, 90, "control", ""))))
        with self.assertRaises(ValueError):
            flip_summary(pairs, thresholds=(30,))

    def test_csv_duplicate_header_and_ragged_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "s.csv"
            p.write_text("text_id,judge,run,score,variant,score\na,j,1,10,base,10\n")
            with self.assertRaises(ValueError):
                load_scores(p)
            p.write_text("text_id,judge,run,score,variant\na,j,1,10\n")
            with self.assertRaises(ValueError):
                load_scores(p)


class TestKindScaling(unittest.TestCase):
    def rows(self, kind=True):
        base = [{"text_id": "a", "judge": "j", "run": "1", "score": 0.10,
                 "variant": "base"},
                {"text_id": "a", "judge": "j", "run": "2", "score": 0.90,
                 "variant": "control"}]
        if kind:
            base[0]["kind"] = "base"; base[1]["kind"] = "control"
        return base

    def test_kind_rows_rescale_under_unit(self):
        r = audit_scores(self.rows(), score_scale="unit")
        self.assertEqual(sorted(p["ref_score"] for p in r.pairs), [10.0])
        self.assertEqual(sorted(p["score"] for p in r.pairs), [90.0])

    def test_kind_mismatch_rejected(self):
        rows = self.rows(); rows[0]["kind"] = "edit"
        with self.assertRaises(ValueError):
            audit_scores(rows, score_scale="unit")



class TestPerplexityE4Fixes(unittest.TestCase):
    def test_make_pairs_score_scale_unit_and_kind(self):
        raw = [{"text_id": "a", "judge": "j", "run": "1", "score": 0.10,
                "variant": "base", "kind": "base"},
               {"text_id": "a", "judge": "j", "run": "2", "score": 0.90,
                "variant": "control", "kind": "control"}]
        pairs, unpaired = make_pairs(raw, score_scale="unit")
        self.assertEqual(unpaired, 0)
        self.assertEqual((pairs[0]["ref_score"], pairs[0]["score"]), (10.0, 90.0))
        with self.assertRaises(ValueError):
            make_pairs(raw, score_scale="bogus")

    def test_natural_run_order(self):
        r = audit_scores(rows(("a", "10", 90, "base", ""), ("a", "2", 10, "base", ""),
                              ("a", "3", 50, "punct", "")))
        # Edit fallback reference is run 2 (natural), not run 10 (lexical).
        edit = [p for p in r.pairs if p["kind"] == "edit"][0]
        self.assertEqual(edit["ref_run"], "2")
        ctrl = [p for p in r.pairs if p["kind"] == "control"][0]
        self.assertEqual((ctrl["ref_run"], ctrl["run"]), ("2", "10"))

    def test_warn_all_scores_at_most_one_percent(self):
        with self.assertWarnsRegex(UserWarning, "score_scale='unit'"):
            audit_scores(rows(("a", 1, 0.1, "base", ""), ("a", 2, 0.9, "control", "")))
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            audit_scores(rows(("a", 1, 0.1, "base", ""), ("a", 2, 0.9, "control", "")),
                         score_scale="unit")
            audit_scores(rows(("a", 1, 10, "base", ""), ("a", 2, 90, "control", "")))

    def test_variant_typo_warning(self):
        with self.assertWarnsRegex(UserWarning, "contol.*control|check for a typo"):
            audit_scores(rows(("a", 1, 10, "base", ""), ("a", 1, 90, "contol", "")))
        with warnings.catch_warnings():
            warnings.simplefilter("error")
            audit_scores(rows(("a", 1, 10, "base", ""), ("a", 1, 90, "punct", "")))

    def test_na_identifier_and_unicode_whitespace(self):
        nbsp, em = "\u00a0", "\u2003"
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "s.csv"
            p.write_text("text_id,judge,run,score,variant,class\n"
                         f"{nbsp}NA{nbsp},NA,NA,{em}10{em},{nbsp}Base{nbsp},NA\n"
                         "NA,NA,2,90,control,NA\n", encoding="utf-8")
            loaded = load_scores(p)
        self.assertEqual(loaded[0]["text_id"], "NA")
        self.assertEqual(loaded[0]["judge"], "NA")
        self.assertEqual(loaded[0]["run"], "NA")
        self.assertEqual(loaded[0]["variant"], "base")
        self.assertEqual(loaded[0]["class"], "na")
        self.assertEqual(loaded[0]["score"], 10.0)

    def test_cli_output_oserror_exit_2(self):
        with tempfile.TemporaryDirectory() as td:
            blocker = Path(td) / "file"
            blocker.write_text("x")
            self.assertEqual(main([str(EXAMPLE), "--out", str(blocker / "out")]), 2)
            self.assertEqual(main([str(Path(td) / "missing.csv")]), 2)

    def test_exotic_numeric_forms_match_r_grammar(self):
        # Plain ASCII decimal only, same grammar as R: float() alone
        # would accept 1_0 and non-ASCII digits, R alone 0x10 and 5e.
        def rows(score):
            return [{"text_id": "a", "judge": "j", "run": 1,
                     "score": score, "variant": "base"},
                    {"text_id": "a", "judge": "j", "run": 2,
                     "score": 90, "variant": "control"}]
        for good, value in [("1e2", 100.0), ("+5", 5.0), (".5", 0.5),
                            ("5.", 5.0), ("00.50", 0.5), (" 12.5 ", 12.5)]:
            self.assertEqual(audit_scores(rows(good)).pairs[0]["ref_score"],
                             value, good)
        for bad in ["1_0", "0x10", "5e", "Inf", "-Inf", "NaN", "infinity",
                    "1,000", "5%", "\uFF15\uFF10", "\u0665\u0660", ".", "+"]:
            with self.assertRaises(ValueError, msg=bad):
                audit_scores(rows(bad))
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "s.csv"
            p.write_text("text_id,judge,run,score,variant\n"
                         "a,j,1,0x10,base\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                load_scores(p)
        # CLI thresholds use the same strict grammar.
        self.assertEqual(main([str(EXAMPLE), "--thresholds", "1_0"]), 2)
        self.assertEqual(main([str(EXAMPLE), "--thresholds", "inf"]), 2)


    def test_natural_key_unicode_digits_are_text(self):
        # Superscript two crashed int(); Arabic-Indic digits ordered
        # numerically in Python but as text in R. ASCII digits only now.
        for run in ("\u00b2", "\u0662", "\u0661\u0660"):
            r = audit_scores(rows(("a", run, 90, "base", ""),
                                  ("a", "2", 10, "base", ""),
                                  ("a", "3", 50, "punct", "")))
            edit = [x for x in r.pairs if x["kind"] == "edit"][0]
            self.assertEqual(edit["ref_run"], "2", run)

    def test_ascii_lower_only(self):
        # Non-ASCII uppercase keeps its case, as in R in every locale;
        # ASCII case still folds (BASE is the base alias).
        r = audit_scores([
            {"text_id": "a", "judge": "j", "run": 1, "score": 10,
             "variant": "BASE", "class": "\u00c4CLASS"},
            {"text_id": "a", "judge": "j", "run": 2, "score": 90,
             "variant": "Control", "class": "\u00c4class"}])
        self.assertEqual({s["class"] for s in r.summary},
                         {"all", "\u00c4class"})

    def test_cli_csv_error_exit_2_no_traceback(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "huge.csv"
            p.write_text("text_id,judge,run,score,variant\n"
                         + "a" * 200000 + ",j,1,10,base\n",
                         encoding="utf-8")
            self.assertEqual(main([str(p)]), 2)
            with self.assertRaises(ValueError):
                load_scores(p)

    def test_write_tidy_utf8(self):
        r = audit_scores(rows(("a", 1, 10, "base", ""),
                              ("a", 2, 90, "control", "")))
        r.pairs[0]["judge"] = "\u00e4-judge"
        with tempfile.TemporaryDirectory() as td:
            write_tidy(r, td)
            raw = (Path(td) / "pairs.csv").read_bytes()
            self.assertIn("\u00e4-judge".encode("utf-8"), raw)
            (Path(td) / "report.md").read_text(encoding="utf-8")





class TestUnitScaleBoundary(unittest.TestCase):
    def test_unit_scores_at_exact_thresholds(self):
        for unit, thr in ((0.29, 29), (0.57, 57), (0.58, 58)):
            r = audit_scores(rows(
                ("a", 1, unit, "base", "human"),
                ("a", 2, unit + 0.01, "control", "human")),
                thresholds=(thr,), score_scale="unit")
            s = [x for x in r.summary if x["kind"] == "control"
                 and x["class"] == "all"][0]
            self.assertEqual(s["n_flips"], 0, (unit, thr))
        # Genuinely below threshold still flips.
        r = audit_scores(rows(
            ("a", 1, 0.2899, "base", "human"),
            ("a", 2, 0.30, "control", "human")),
            thresholds=(29,), score_scale="unit")
        s = [x for x in r.summary if x["kind"] == "control"
             and x["class"] == "all"][0]
        self.assertEqual(s["n_flips"], 1)

    def test_pilot_guard_refuses_fixture_and_requires_out(self):
        import hashlib
        import subprocess
        root = Path(__file__).resolve().parents[1]
        script = root / "examples" / "make_pilot2_example.py"
        if not script.exists():
            self.skipTest("source tree example script not present")
        fixture = root / "examples" / "pilot2_scores.csv"
        before = hashlib.sha256(fixture.read_bytes()).hexdigest()
        with tempfile.TemporaryDirectory() as td:
            rec = Path(td) / "records"
            rec.mkdir()
            (rec / "items.json").write_text(json.dumps(
                [{"text": 1, "kind": "base", "origin": "human"}]))
            for key in ("gemini", "groq"):
                (rec / f"scores-{key}.json").write_text(
                    json.dumps({"0": 10}))
            base = [sys.executable, str(script),
                    "--pilot2-dir", str(rec)]
            no_out = subprocess.run(base, capture_output=True,
                                    text=True)
            self.assertEqual(no_out.returncode, 2)
            self.assertIn("--out", no_out.stderr)
            refused = subprocess.run(
                base + ["--out", str(fixture)],
                capture_output=True, text=True)
            self.assertEqual(refused.returncode, 2)
            self.assertIn("refusing to overwrite", refused.stderr)
            alt = Path(td) / "out.csv"
            ok = subprocess.run(base + ["--out", str(alt)],
                                capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            self.assertTrue(alt.exists())
        after = hashlib.sha256(fixture.read_bytes()).hexdigest()
        self.assertEqual(before, after)

    def test_run_verify_fails_on_check_error_or_warning(self):
        root = Path(__file__).resolve().parents[1]
        script = root / "scripts" / "run_verify.sh"
        if not script.exists():
            self.skipTest("evidence script not in this archive")
        text = script.read_text()
        self.assertNotIn("detectaudit_0.1.0.tar.gz' || true", text)
        self.assertIn("grep -Eq 'ERROR|WARNING'", text)
        self.assertIn("R CMD check failed", text)
        # Functional: extract the gate condition from the
        # script itself and run it in bash; it must fail on
        # WARNING and pass on NOTE only. Editing the script's
        # condition changes what runs here.
        import re, subprocess
        m = re.search(r"if \[ \\\$rc -ne 0 \].*?grep -Eq "
                      r"'ERROR\|WARNING'; then",
                      text.replace("\\\n", " "), re.S)
        self.assertIsNotNone(m, "gate condition not found in script")
        cond = (m.group(0)[len("if "):-len(" then")]
                .replace("\\$", "$").replace('\\"', '"'))
        gate = ('status="$1"; rc=0; if ' + cond +
                ' then exit 1; fi; exit 0')
        for status, want in (("Status: 1 WARNING", 1),
                             ("Status: 1 ERROR", 1),
                             ("Status: 1 NOTE", 0),
                             ("", 1)):
            got = subprocess.run(["bash", "-c", gate, "gate", status])
            self.assertEqual(got.returncode, want, status)
        self.assertIn("exit 1", text.split("R CMD check failed")[1][:80])

class TestRoundFixes(unittest.TestCase):
    def test_nan_id_rejected_and_blank_class_filled(self):
        import math
        from detectaudit.core import audit_scores, normalise_rows
        with self.assertRaises(ValueError):
            normalise_rows([{"text_id": math.nan, "judge": "j",
                             "run": "1", "score": 10,
                             "variant": "base"}])
        rows = [
            {"text_id": "a", "judge": "j", "run": "1",
             "score": 10, "variant": "base", "class": "human"},
            {"text_id": "a", "judge": "j", "run": "2",
             "score": 25, "variant": "control", "class": ""}]
        norm = normalise_rows(rows)
        self.assertEqual([r["class"] for r in norm],
                         ["human", "human"])

    def test_distance_rounding_and_jsonl_u2028(self):
        import json, tempfile
        from detectaudit.core import audit_scores, load_scores
        rows = [
            {"text_id": "a", "judge": "j", "run": "1",
             "score": 8.2, "variant": "base"},
            {"text_id": "a", "judge": "j", "run": "2",
             "score": 30, "variant": "control"}]
        r = audit_scores(rows, thresholds=[3.2])
        self.assertEqual(r.pairs[0]["dist_t3.2"], 5.0)
        with tempfile.TemporaryDirectory() as td:
            path = Path(td) / "s.jsonl"
            row = {"text_id": "a\u2028b", "judge": "j",
                   "run": "1", "score": 10, "variant": "base"}
            path.write_text(json.dumps(row, ensure_ascii=False),
                            encoding="utf-8")
            self.assertEqual(len(load_scores(path)), 1)


class TestAliasReference(unittest.TestCase):
    def test_base_alias_is_reference_not_control(self):
        from detectaudit.core import audit_scores
        def rows(label):
            return [
                {"text_id": "a", "judge": "j", "run": "1",
                 "score": 10, "variant": label},
                {"text_id": "a", "judge": "j", "run": "1",
                 "score": 62, "variant": "control"}]
        base = audit_scores(rows("base"), thresholds=[20])
        for alias in ("original", "unedited"):
            other = audit_scores(rows(alias), thresholds=[20])
            self.assertEqual(other.pairs[0]["drift"],
                             base.pairs[0]["drift"], alias)
            self.assertEqual(other.pairs[0]["ref_score"], 10)


if __name__ == "__main__":
    unittest.main()
