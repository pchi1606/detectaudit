"""detectaudit: paired stability audit of detector / LLM judge scores."""
from .core import (AuditResult, audit_scores, distance_summary, excess_flip,
                   flip_summary, icc_a1, icc_within, load_scores, make_pairs,
                   normalise_rows, report, write_tidy)

__version__ = "0.1.0"
__all__ = ["AuditResult", "audit_scores", "distance_summary", "excess_flip",
           "flip_summary", "icc_a1", "icc_within", "load_scores", "make_pairs",
           "normalise_rows", "report", "write_tidy", "__version__"]
