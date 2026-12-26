#' detectaudit: Paired Stability Audit of Detector and Judge Scores
#'
#' Paired stability audit of AI text detector and LLM judge scores from
#' a score file, with no detector called and no text needed. Control
#' pairs (identical text rescored) measure resampling verdict flips,
#' the primary endpoint; benign edit pairs are reported as excess flip
#' over the control rate. Also reports drift, Wilson intervals,
#' distance to threshold flip rates, and within class ICC(A,1). Audit
#' only: it does not detect AI text and provides no evasion or
#' humanising feature. Start with [read_scores()] and [audit_scores()].
#'
#' @keywords internal
#' @importFrom stats median setNames
#' @importFrom utils read.csv write.csv
"_PACKAGE"
