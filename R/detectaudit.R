# detectaudit: paired stability audit of detector / LLM judge scores.
# Base R only. Same definitions as the Python package in this repository:
# verdict = score >= threshold; control pairs = identical text rescored
# (resampling instability, primary); edit pairs = benign edit variant vs
# base; excess = edit flip rate minus control flip rate. Audit only: no
# detection, no evasion/humanising feature.

# Lowercase ASCII letters only, identically in R and Python: Unicode
# lowercasing is locale dependent in R and differs from Python (for
# example dotted capital I), so non-ASCII letters keep their case.
.ascii_lower <- function(x) {
  chartr("ABCDEFGHIJKLMNOPQRSTUVWXYZ",
         "abcdefghijklmnopqrstuvwxyz", x)
}

# Composite key with a character-length prefix per field, so field
# values containing the separator (or any other character) can never
# collide across different field boundaries.
.composite_key <- function(...) {
  fields <- list(...)
  encoded <- lapply(fields, function(x)
    paste0(nchar(x, type = "chars"), ":", x))
  do.call(paste, c(encoded, list(sep = "\r")))
}

.kind <- function(variant) {
  v <- .ascii_lower(.trim_ws(variant))
  ifelse(v %in% c("base", "original", "unedited"), "base",
         ifelse(v %in% c("control", "ctrl", "resample", "repeat"),
                "control", "edit"))
}


# Trim the same whitespace Python str.strip() trims (Unicode space
# separators, NBSP, NEL, and the C0 separators), not only ASCII space/tab,
# so padded identifiers normalise identically in both languages.
.trim_ws <- function(x) {
  ws <- paste0("[\t\n\v\f\r \u001c-\u001f\u0085\u00a0\u1680",
               "\u2000-\u200a\u2028\u2029\u202f\u205f\u3000]")
  gsub(paste0("^", ws, "+|", ws, "+$"), "", x, perl = TRUE)
}

.edit_distance <- function(a, b) {
  a <- strsplit(a, "", fixed = TRUE)[[1]]
  b <- strsplit(b, "", fixed = TRUE)[[1]]
  prev <- seq(0, length(b))
  for (i in seq_along(a)) {
    cur <- i
    for (j in seq_along(b)) {
      cur <- c(cur, min(prev[j + 1] + 1, cur[j] + 1,
                        prev[j] + (a[i] != b[j])))
    }
    prev <- cur
  }
  prev[length(prev)]
}

# Natural sort key for run labels: digit runs compare numerically
# (run 2 before run 10), other chunks in code point order, original
# string as tie break. Encoded as one string for order(method="radix").
.natural_key <- function(x) {
  vapply(x, function(one) {
    chunks <- regmatches(one, gregexpr("[0-9]+|[^0-9]+", one))[[1]]
    encoded <- vapply(chunks, function(chunk) {
      if (grepl("^[0-9]+$", chunk)) {
        digits <- sub("^0+", "", chunk)
        if (!nzchar(digits)) digits <- "0"
        sprintf("0%04d%s\u0002", nchar(digits), digits)
      } else {
        paste0("1", chunk, "\u0002")
      }
    }, character(1))
    paste0(paste(encoded, collapse = ""), "\u0001", one)
  }, character(1), USE.NAMES = FALSE)
}

.thr_label <- function(t) {
  paste0("t", trimws(formatC(t, format = "g", digits = 10,
                               decimal.mark = ".")))
}

.validate_thresholds <- function(thresholds) {
  if (!is.numeric(thresholds) || !length(thresholds) ||
      any(!is.finite(thresholds)) || any(thresholds < 0 | thresholds > 100))
    stop("thresholds must be numeric values in 0-100")
  if (anyDuplicated(thresholds)) stop("thresholds must not contain duplicates")
  if (anyDuplicated(vapply(thresholds, .thr_label, character(1))))
    stop("thresholds are too close to label distinctly")
  as.numeric(thresholds)
}

# Validate and normalise a score data frame to the canonical schema:
# text_id, judge, run, score (percent), variant, class, kind.
# A `kind` column, if present, is validated against `variant`; it never
# marks the frame as already normalised. `score_scale` always describes
# the scores as passed, so raw 0-1 rows carrying a kind column rescale
# under score_scale = "unit" instead of silently reading as percent.
.normalise_df <- function(df, score_scale = c("percent", "unit"),
                          warn = TRUE) {
  score_scale <- match.arg(score_scale)
  if (!is.data.frame(df)) stop("scores must be a data frame")
  need <- c("text_id", "judge", "run", "score", "variant")
  missing <- setdiff(need, names(df))
  if (length(missing))
    stop("missing column(s): ", paste(missing, collapse = ", "))
  if (!nrow(df)) stop("no score rows")

  as_chr <- function(x) {
    # Mark UTF-8 explicitly: radix ordering rejects unmarked non-ASCII
    # strings, and identifiers must order by code point in any locale.
    # Numeric identifiers print in full, never 1e+05.
    x <- if (is.numeric(x)) {
      ifelse(is.na(x), NA_character_,
             ifelse(x == floor(x),
                    formatC(x, format = "f", digits = 0,
                            decimal.mark = "."),
                    vapply(x, function(v) {
                      # Shortest form that round trips to the
                      # same double, so distinct numeric
                      # identifiers never merge at 15 digits.
                      for (d in 15:17) {
                        s <- trimws(formatC(v, format = "g",
                                            digits = d,
                                            decimal.mark = "."))
                        if (isTRUE(as.numeric(s) == v)) return(s)
                      }
                      trimws(formatC(v, format = "g", digits = 17,
                                     decimal.mark = "."))
                    }, character(1))))
    } else {
      as.character(x)
    }
    x <- enc2utf8(x)
    x[is.na(x)] <- ""
    x
  }
  cls <- if ("class" %in% names(df)) as_chr(df$class) else rep("", nrow(df))
  for (alt in c("origin", "label")) {
    if (alt %in% names(df)) {
      alt_values <- as_chr(df[[alt]])
      fill <- !nzchar(.trim_ws(cls)) & nzchar(.trim_ws(alt_values))
      cls[fill] <- alt_values[fill]
    }
  }
  score <- df$score
  if (anyNA(score) || any(!nzchar(.trim_ws(as.character(score)))))
    stop("missing score values; scores must be numeric in 0-100")
  if (!is.numeric(score)) {
    # Strict ASCII decimal only, exactly as Python: as.numeric alone
    # would accept hex (0x10), trailing e (5e), Inf, and NaN, while
    # Python float alone would accept 1_0 and non-ASCII digits.
    score_chr <- .trim_ws(as.character(score))
    decimal <- "^[+-]?([0-9]+(\\.[0-9]*)?|\\.[0-9]+)([eE][+-]?[0-9]+)?$"
    score <- ifelse(grepl(decimal, score_chr),
                    suppressWarnings(as.numeric(score_chr)), NA_real_)
  }
  # Round after scaling, as in Python: 0.29 * 100 is
  # 28.999999999999996 in binary floating point and would
  # read as below a threshold of 29.
  if (score_scale == "unit") score <- round(score * 100, 10)
  out <- data.frame(text_id = .trim_ws(as_chr(df$text_id)),
                    judge = .trim_ws(as_chr(df$judge)),
                    run = .trim_ws(as_chr(df$run)), score = as.numeric(score),
                    variant = .ascii_lower(.trim_ws(as_chr(df$variant))),
                    class = .ascii_lower(.trim_ws(cls)),
                    stringsAsFactors = FALSE)
  for (col in c("text_id", "judge", "run", "variant")) {
    if (any(!nzchar(out[[col]])))
      stop("column '", col, "' has missing or empty values")
  }
  if (any(!is.finite(out$score)) || any(out$score < 0 | out$score > 100))
    stop("scores must be numeric in 0-100 (use score_scale = 'unit' for 0-1)")
  if (any(out$variant == "all_edits"))
    stop("variant 'all_edits' is reserved for the pooled edit row")
  if (any(out$class == "all"))
    stop("class 'all' is reserved for the pooled class row")
  dup_key <- .composite_key(out$judge, out$text_id, out$run, out$variant)
  if (anyDuplicated(dup_key))
    stop("duplicate judge/text_id/run/variant row")
  controls <- out[.kind(out$variant) == "control", ]
  if (nrow(controls) &&
      anyDuplicated(.composite_key(controls$judge, controls$text_id,
                                   controls$run)))
    stop("multiple control rows for one judge/text_id/run: ",
         "aliases would duplicate control pairs")
  bases <- out[.kind(out$variant) == "base", ]
  if (nrow(bases) &&
      anyDuplicated(.composite_key(bases$judge, bases$text_id, bases$run)))
    stop("multiple base rows for one judge/text_id/run: ",
         "the edit reference would be ambiguous")
  labelled <- out[nzchar(out$class), ]
  if (nrow(labelled)) {
    per_text <- tapply(labelled$class, labelled$text_id,
                       function(x) length(unique(x)))
    if (any(per_text > 1))
      stop("text_id has inconsistent class values: ",
           paste(names(per_text)[per_text > 1], collapse = ", "))
  }
  if (nrow(labelled)) {
    known <- tapply(labelled$class, labelled$text_id,
                    function(x) x[1])
    blank <- !nzchar(out$class) & out$text_id %in% names(known)
    out$class[blank] <- known[out$text_id[blank]]
  }
  out$kind <- .kind(out$variant)
  if ("kind" %in% names(df)) {
    given <- .ascii_lower(.trim_ws(as_chr(df$kind)))
    if (any(given != out$kind))
      stop("kind column disagrees with variant; drop it or fix it")
  }
  if (warn && score_scale == "percent" && all(out$score <= 1))
    warning("all scores are <= 1 but score_scale='percent' reads them ",
            "as 0-1 percent; pass score_scale='unit' if these are ",
            "0-1 scores", call. = FALSE)
  aliases <- c("base", "control", "ctrl", "original", "repeat",
               "resample", "unedited")
  for (variant in if (warn) sort(unique(out$variant[out$kind == "edit"]),
                                 method = "radix") else character()) {
    near <- aliases[vapply(aliases, function(a)
      .edit_distance(variant, a) <= 2, logical(1))]
    if (length(near))
      warning("variant '", variant, "' is read as a benign edit variant ",
              "but is close to reserved label(s) ",
              paste(near, collapse = ", "), "; check for a typo",
              call. = FALSE)
  }
  out
}

.prepare <- function(df, score_scale = "percent") {
  .normalise_df(df, score_scale = score_scale)
}


# Read a UTF-8 CSV marking strings as UTF-8 (encoding = "UTF-8"), never
# re-encoding to the native locale: fileEncoding would drop non-ASCII
# identifiers under a C locale. A leading BOM is stripped at the byte
# level before reading, so column names match exactly.
.read_csv_utf8 <- function(path, ...) {
  size <- file.info(path)$size
  if (!is.na(size) && size >= 3) {
    con <- file(path, "rb")
    on.exit(close(con), add = TRUE)
    bom <- readBin(con, "raw", n = 3)
    if (identical(bom, as.raw(c(0xef, 0xbb, 0xbf)))) {
      rest <- readBin(con, "raw", n = size - 3)
      tmp <- tempfile(fileext = ".csv")
      on.exit(unlink(tmp), add = TRUE)
      writeBin(rest, tmp)
      path <- tmp
    }
  }
  # row.names = NULL: without it, a file whose every row has
  # one more field than the header is silently read with the
  # first column as row names, accepting an unnamed index
  # column that Python rejects.
  read.csv(path, stringsAsFactors = FALSE, check.names = FALSE,
                  na.strings = character(), comment.char = "",
                  encoding = "UTF-8", row.names = NULL, ...)
}

#' Read a score file
#'
#' Reads a CSV score file, one row per scoring, and validates it.
#' Required columns are `text_id`, `judge`, `run`, `score`, and
#' `variant`; `class` (or `origin` / `label`) is optional and gives the
#' true class for within class results. Variant `base` (aliases
#' `original`, `unedited`) is the reference scoring, `control` (aliases
#' `ctrl`, `resample`, `repeat`) is the identical unedited text scored
#' again, and any other variant is a benign edit variant. Duplicate
#' judge/text/run/variant rows (variant compared without regard to ASCII case) are
#' an error, as are two base rows (aliases included) for one judge, text,
#' and run, two control rows (aliases included) for one judge, text, and
#' run, the reserved variant `all_edits`, and the reserved class `all`
#' (both name pooled output rows). The literal identifier `NA` is data,
#' not missing, and Unicode whitespace padding is trimmed. Two distinct
#' poolings appear in output: variant `all_edits` pools edit variants,
#' while class `"all"` pools classes.
#'
#' @param path Path to a CSV score file.
#' @param score_scale `"percent"` (default) for scores in 0-100, or
#'   `"unit"` for scores in 0-1, which are rescaled to percent.
#' @return A data frame with columns `text_id`, `judge`, `run`, `score`
#'   (percent), `variant`, `class`, and `kind` (`"base"`, `"control"`,
#'   or `"edit"`).
#' @examples
#' path <- system.file("examples", "pilot2_scores.csv",
#'                     package = "detectaudit")
#' scores <- read_scores(path)
#' head(scores)
#' @export
read_scores <- function(path, score_scale = c("percent", "unit")) {
  score_scale <- match.arg(score_scale)
  if (!grepl("\\.csv$", path, ignore.case = TRUE))
    stop("read_scores reads CSV only; use the Python package for JSONL")
  header <- .read_csv_utf8(path, nrows = 0)
  if (anyDuplicated(names(header)))
    stop("duplicate column name(s) in CSV header")
  # Ragged rows are caught by fill = FALSE below, and an
  # unnamed index column (every row one field wider than the
  # header) is rejected because .read_csv_utf8 sets
  # row.names = NULL (count.fields cannot handle quoted
  # fields containing embedded newlines).
  chr_cols <- intersect(c("text_id", "judge", "run", "score", "variant", "class",
                          "origin", "label", "kind"), names(header))
  col_classes <- setNames(rep("character", length(chr_cols)), chr_cols)
  # na.strings = character(): the literal identifier "NA" is data, not
  # missing, exactly as in Python; empty fields stay empty and are then
  # rejected or treated as missing class by .normalise_df. comment.char
  # is off so "#" in an identifier is data too.
  df <- tryCatch(.read_csv_utf8(path, colClasses = col_classes,
                                fill = FALSE),
                 error = function(e)
                   stop("CSV rows must have the same number of fields ",
                        "as the header"))
  # An unnamed index column (every row one field wider than
  # the header) is read by read.csv as a row.names column
  # even with row.names = NULL; reject it, as Python does.
  if ("row.names" %in% names(df) &&
      !"row.names" %in% names(header)) {
    stop("CSV rows must have the same number of fields ",
         "as the header")
  }
  # No warning here: audit_scores/make_pairs warn once on the same frame,
  # so the documented read-then-audit flow does not warn twice.
  .normalise_df(df, score_scale = score_scale, warn = FALSE)
}

.empty_pairs <- function(thresholds) {
  out <- data.frame(judge = character(), text_id = character(),
                    class = character(), kind = character(),
                    variant = character(), ref_run = character(),
                    run = character(), ref_score = numeric(),
                    score = numeric(), drift = numeric(),
                    abs_drift = numeric(), stringsAsFactors = FALSE)
  for (t in thresholds) {
    out[[paste0("flip_", .thr_label(t))]] <- integer()
    out[[paste0("dist_", .thr_label(t))]] <- numeric()
  }
  out
}

#' Build paired comparisons from scores
#'
#' Control pairs are every unordered pair of unedited (`base`/`control`)
#' rows for a judge and text; they measure pure resampling instability.
#' Edit pairs match each edit row to the base row of the same run if
#' present, else the first base row in natural run order (run 2 before
#' run 10); edit rows with no base are counted
#' as unpaired, never silently dropped. The verdict at threshold `t` is
#' `score >= t`; a pair flips when the two verdicts differ. Run labels
#' order naturally (run 2 before run 10). A variant label close to a
#' reserved base/control label warns as a likely typo, and scores all
#' at most 1 under the percent scale warn that they may be 0-1 scores.
#'
#' @param df Score data frame, from [read_scores()] or in the same schema.
#' @param thresholds Numeric verdict thresholds in 0-100.
#' @param score_scale `"percent"` (default) or `"unit"` for scores in
#'   0-1 as passed. A `kind` column never changes this; it is only
#'   validated against `variant`.
#' @return A list with `pairs`, a data frame with one row per pair
#'   (drift, absolute drift, and `flip_t*` / `dist_t*` columns per
#'   threshold), and `n_unpaired_edit_rows`.
#' @examples
#' df <- data.frame(text_id = c("a", "a", "a"), judge = "j",
#'                  run = c("1", "2", "1"), score = c(10, 25, 60),
#'                  variant = c("base", "control", "punct"),
#'                  stringsAsFactors = FALSE)
#' make_pairs(df)$pairs
#' @export
make_pairs <- function(df, thresholds = c(20, 50),
                       score_scale = c("percent", "unit")) {
  thresholds <- .validate_thresholds(thresholds)
  df <- .prepare(df, score_scale = match.arg(score_scale))
  .make_pairs_norm(df, thresholds)
}

# make_pairs on an already normalised percent frame (no revalidation,
# so warnings fire once per audit, not once per internal step).
.make_pairs_norm <- function(df, thresholds) {
  out <- list()
  unpaired <- 0L
  keys <- unique(df[c("judge", "text_id")])
  keys <- keys[order(keys$judge, keys$text_id, method = "radix"), , drop = FALSE]
  for (ki in seq_len(nrow(keys))) {
    rs <- df[df$judge == keys$judge[ki] & df$text_id == keys$text_id[ki], ]
    unedited <- rs[rs$kind %in% c("base", "control"), ]
    unedited <- unedited[order(.natural_key(unedited$run),
                               ifelse(unedited$kind == "base", 0L, 1L),
                               unedited$variant,
                               method = "radix"), ]
    bases <- unedited[unedited$kind == "base", ]
    add <- function(kind, variant, ref, cur) {
      p <- data.frame(judge = cur$judge, text_id = cur$text_id,
                      class = if (nzchar(cur$class)) cur$class else ref$class,
                      kind = kind, variant = variant, ref_run = ref$run,
                      run = cur$run, ref_score = ref$score, score = cur$score,
                      drift = cur$score - ref$score,
                      abs_drift = abs(cur$score - ref$score),
                      stringsAsFactors = FALSE)
      for (t in thresholds) {
        lab <- .thr_label(t)
        p[[paste0("flip_", lab)]] <- as.integer((ref$score >= t) !=
                                                 (cur$score >= t))
        p[[paste0("dist_", lab)]] <- round(abs(ref$score - t), 10)
      }
      out[[length(out) + 1L]] <<- p
    }
    if (nrow(unedited) >= 2) {
      for (i in seq_len(nrow(unedited) - 1)) {
        for (j in (i + 1):nrow(unedited)) {
          add("control", "control", unedited[i, ], unedited[j, ])
        }
      }
    }
    edits <- rs[rs$kind == "edit", ]
    edits <- edits[order(edits$variant, .natural_key(edits$run),
                         method = "radix"), ]
    for (i in seq_len(nrow(edits))) {
      cur <- edits[i, ]
      same_run <- bases[bases$run == cur$run, ]
      ref <- if (nrow(same_run)) same_run[1, ]
             else if (nrow(bases)) bases[1, ] else NULL
      if (is.null(ref)) unpaired <- unpaired + 1L
      else add("edit", cur$variant, ref, cur)
    }
  }
  list(pairs = if (length(out)) do.call(rbind, out)
               else .empty_pairs(thresholds),
       n_unpaired_edit_rows = unpaired)
}

.wilson <- function(k, n, z = 1.959964) {
  if (n == 0) return(c(NA_real_, NA_real_))
  phat <- k / n
  den <- 1 + z^2 / n
  centre <- (phat + z^2 / (2 * n)) / den
  half <- z * sqrt(phat * (1 - phat) / n + z^2 / (4 * n^2)) / den
  c(max(0, centre - half), min(1, centre + half))
}

.group_rows <- function(df, cols) {
  keys <- unique(df[cols])
  keys[do.call(order, c(unname(as.list(keys)), list(method = "radix"))),
       , drop = FALSE]
}

.subset_key <- function(df, key_row, cols) {
  keep <- rep(TRUE, nrow(df))
  for (col in cols) keep <- keep & df[[col]] == key_row[[col]]
  df[keep, ]
}

.classes <- function(pairs) {
  c("all", sort(setdiff(unique(pairs$class), ""), method = "radix"))
}

.check_pair_columns <- function(pairs, thresholds) {
  if (!nrow(pairs)) return(invisible(NULL))
  need <- as.vector(outer(c("flip_", "dist_"),
                          vapply(thresholds, .thr_label, character(1)),
                          paste0))
  missing <- setdiff(need, names(pairs))
  if (length(missing))
    stop("pairs were not built with these thresholds; missing column(s): ",
         paste(missing, collapse = ", "))
  invisible(NULL)
}

#' Flip rate summary of paired comparisons
#'
#' One row per judge, kind, variant, class, and threshold. Two distinct
#' poolings, never to be conflated: variant `all_edits` pools every edit
#' variant (one extra row per judge, class, and threshold), while class
#' `"all"` pools every class; a row can carry both. Other class rows are
#' within class. Flip rates carry 95%
#' Wilson score intervals, nominal and pair level: pairs that share a text
#' or a reference row are not independent, so with more than one pair per
#' text the interval understates uncertainty. Read `n_texts` beside
#' `n_pairs`; no cluster adjustment is made. Report the control
#' (resampling) flip rate first: it is the primary endpoint.
#'
#' @param pairs Pairs data frame from [make_pairs()].
#' @param thresholds Numeric verdict thresholds in 0-100; must match the
#'   thresholds used to build `pairs`.
#' @return A data frame with `n_pairs`, `n_texts`, `n_flips`,
#'   `flip_rate`, `flip_ci_lo`, `flip_ci_hi`, and drift summaries.
#'   Zero rows, with the same columns, when `pairs` is empty.
#' @examples
#' df <- data.frame(text_id = c("a", "a", "b", "b"), judge = "j",
#'                  run = c("1", "2", "1", "2"), score = c(10, 25, 90, 85),
#'                  variant = c("base", "control", "base", "control"),
#'                  stringsAsFactors = FALSE)
#' flip_summary(make_pairs(df)$pairs)
#' @export
flip_summary <- function(pairs, thresholds = c(20, 50)) {
  thresholds <- .validate_thresholds(thresholds)
  .check_pair_columns(pairs, thresholds)
  empty <- data.frame(judge = character(), kind = character(),
                      variant = character(), class = character(),
                      threshold = numeric(), n_pairs = integer(),
                      n_texts = integer(), n_flips = integer(),
                      flip_rate = numeric(), flip_ci_lo = numeric(),
                      flip_ci_hi = numeric(), mean_drift = numeric(),
                      mean_abs_drift = numeric(),
                      median_abs_drift = numeric(), max_abs_drift = numeric(),
                      stringsAsFactors = FALSE)
  if (!nrow(pairs)) return(empty)
  rows <- list()
  for (cls in .classes(pairs)) {
    sub <- if (cls == "all") pairs else pairs[pairs$class == cls, ]
    edits <- sub[sub$kind == "edit", ]
    if (nrow(edits)) {
      edits$variant <- "all_edits"
      sub <- rbind(sub, edits)
    }
    keys <- .group_rows(sub, c("judge", "kind", "variant"))
    for (ki in seq_len(nrow(keys))) {
      ps <- .subset_key(sub, keys[ki, ], c("judge", "kind", "variant"))
      for (t in thresholds) {
        flips <- sum(ps[[paste0("flip_", .thr_label(t))]])
        ci <- .wilson(flips, nrow(ps))
        rows[[length(rows) + 1L]] <- data.frame(
          judge = ps$judge[1], kind = ps$kind[1], variant = ps$variant[1],
          class = cls, threshold = t, n_pairs = nrow(ps),
          n_texts = length(unique(ps$text_id)), n_flips = flips,
          flip_rate = flips / nrow(ps), flip_ci_lo = ci[1],
          flip_ci_hi = ci[2], mean_drift = mean(ps$drift),
          mean_abs_drift = mean(ps$abs_drift),
          median_abs_drift = median(ps$abs_drift),
          max_abs_drift = max(ps$abs_drift), stringsAsFactors = FALSE)
      }
    }
  }
  do.call(rbind, rows)
}

#' Excess edit flip over control flip
#'
#' Edit flip rate minus the control (resampling) flip rate for the same
#' judge, class, and threshold, so an edit effect is never claimed for
#' what is only resampling noise. Descriptive difference only: no interval
#' is computed, and the edit and control pairs share texts and reference
#' rows, so a small excess is not by itself evidence of an edit effect.
#' The control and excess rates are `NA` when there are no control pairs.
#'
#' @param summary Flip summary from [flip_summary()].
#' @return A data frame with one row per edit variant, class, and
#'   threshold. Zero rows, with the same columns, when there are no
#'   edit rows.
#' @examples
#' df <- data.frame(text_id = c("a", "a", "a"), judge = "j",
#'                  run = c("1", "2", "1"), score = c(10, 12, 60),
#'                  variant = c("base", "control", "punct"),
#'                  stringsAsFactors = FALSE)
#' excess_flip(flip_summary(make_pairs(df)$pairs))
#' @export
excess_flip <- function(summary) {
  empty <- data.frame(judge = character(), variant = character(),
                      class = character(), threshold = numeric(),
                      edit_flip_rate = numeric(),
                      control_flip_rate = numeric(),
                      excess_flip_rate = numeric(),
                      stringsAsFactors = FALSE)
  if (!nrow(summary)) return(empty)
  ctrl <- summary[summary$kind == "control", ]
  edit <- summary[summary$kind == "edit", ]
  if (!nrow(edit)) return(empty)
  ctrl_key <- .composite_key(ctrl$judge, ctrl$class, ctrl$threshold)
  edit_key <- .composite_key(edit$judge, edit$class, edit$threshold)
  control_rate <- ctrl$flip_rate[match(edit_key, ctrl_key)]
  data.frame(judge = edit$judge, variant = edit$variant,
             class = edit$class, threshold = edit$threshold,
             edit_flip_rate = edit$flip_rate,
             control_flip_rate = control_rate,
             excess_flip_rate = edit$flip_rate - control_rate,
             stringsAsFactors = FALSE)
}

#' Flip rate by distance to threshold
#'
#' Flip rate by reference score distance to the threshold, in bins
#' `[0, 5)`, `[5, 10)`, `[10, 20)`, and `>= 20` points. Flips far from
#' the threshold are the decision relevant ones; flips only within a
#' few points are expected for any noisy score.
#'
#' @param pairs Pairs data frame from [make_pairs()].
#' @param thresholds Numeric verdict thresholds in 0-100; must match the
#'   thresholds used to build `pairs`.
#' @return A data frame with one row per judge, kind, threshold, and
#'   nonempty distance bin. Zero rows, with the same columns, when
#'   `pairs` is empty.
#' @examples
#' df <- data.frame(text_id = c("a", "a", "b", "b"), judge = "j",
#'                  run = c("1", "2", "1", "2"), score = c(10, 25, 90, 85),
#'                  variant = c("base", "control", "base", "control"),
#'                  stringsAsFactors = FALSE)
#' distance_summary(make_pairs(df)$pairs)
#' @export
distance_summary <- function(pairs, thresholds = c(20, 50)) {
  thresholds <- .validate_thresholds(thresholds)
  .check_pair_columns(pairs, thresholds)
  empty <- data.frame(judge = character(), kind = character(),
                      threshold = numeric(), distance_bin = character(),
                      n_pairs = integer(), n_flips = integer(),
                      flip_rate = numeric(), stringsAsFactors = FALSE)
  if (!nrow(pairs)) return(empty)
  bin_lo <- c(0, 5, 10, 20)
  bin_hi <- c(5, 10, 20, Inf)
  bin_label <- c("0-5", "5-10", "10-20", "20+")
  rows <- list()
  keys <- .group_rows(pairs, c("judge", "kind"))
  for (ki in seq_len(nrow(keys))) {
    ps <- .subset_key(pairs, keys[ki, ], c("judge", "kind"))
    for (t in thresholds) {
      lab <- .thr_label(t)
      for (b in seq_along(bin_label)) {
        sub <- ps[ps[[paste0("dist_", lab)]] >= bin_lo[b] &
                  ps[[paste0("dist_", lab)]] < bin_hi[b], ]
        if (nrow(sub)) {
          flips <- sum(sub[[paste0("flip_", lab)]])
          rows[[length(rows) + 1L]] <- data.frame(
            judge = ps$judge[1], kind = ps$kind[1], threshold = t,
            distance_bin = bin_label[b], n_pairs = nrow(sub),
            n_flips = flips, flip_rate = flips / nrow(sub),
            stringsAsFactors = FALSE)
        }
      }
    }
  }
  if (length(rows)) do.call(rbind, rows) else empty
}

#' ICC(A,1) absolute agreement reliability of paired scores
#'
#' Two way random effects, absolute agreement, single measure
#' (Shrout-Fleiss ICC(2,1)) on paired reference and repeat/variant
#' scores. Returns `NA` for fewer than two pairs, any nonfinite score,
#' or zero total variance. Near zero or negative values under
#' floor or ceiling range restriction are not instability evidence; read
#' with mean absolute drift and the reference score spread.
#'
#' @param ref Reference scores.
#' @param cur Repeat or variant scores, the same length as `ref`.
#' @return A single numeric ICC value, or `NA`.
#' @references Shrout, P. E. and Fleiss, J. L. (1979). Intraclass
#'   correlations: uses in assessing rater reliability. *Psychological
#'   Bulletin*, 86(2), 420-428. \doi{10.1037/0033-2909.86.2.420}
#' @examples
#' icc_a1(c(10, 50, 90), c(10, 50, 90))
#' icc_a1(c(10, 20, 30, 40), c(12, 18, 33, 37))
#' @export
icc_a1 <- function(ref, cur) {
  if (!is.numeric(ref) || !is.numeric(cur))
    stop("ref and cur must be numeric")
  if (length(ref) != length(cur))
    stop("ref and cur must have the same length")
  n <- length(ref)
  k <- 2
  if (n < 2 || any(!is.finite(ref)) || any(!is.finite(cur)))
    return(NA_real_)
  m <- cbind(ref, cur)
  grand <- mean(m)
  row_means <- rowMeans(m)
  col_means <- colMeans(m)
  ssr <- k * sum((row_means - grand)^2)
  ssc <- n * sum((col_means - grand)^2)
  sse <- sum((m - row_means - rep(col_means, each = n) + grand)^2)
  if (ssr + ssc + sse <= 1e-12) return(NA_real_)
  msr <- ssr / (n - 1)
  msc <- ssc / (k - 1)
  mse <- sse / ((n - 1) * (k - 1))
  den <- msr + (k - 1) * mse + k * (msc - mse) / n
  if (den == 0) NA_real_ else (msr - mse) / den
}

#' Within class ICC(A,1) and verdict agreement
#'
#' ICC(A,1) (see [icc_a1()]) and verdict agreement per judge, kind, and
#' variant, within class and pooled. Two distinct poolings: variant
#' `all_edits` pools every edit variant, while class `"all"` pools every
#' class; a row can carry both. Class `"all"` rows are inflated by
#' between class separation when classes
#' sit at opposite ends of the scale; headline the within class rows.
#' Rows where a text contributes more than one pair (pooled `all_edits`,
#' or several unedited repeats) repeat that text, so their ICC is a
#' descriptive pair level value, not an independent subject ICC; headline
#' one pair per text rows.
#' Rows flagged `range_restricted` (reference population SD under 5 points,
#' for example floor or ceiling scores) can show near zero or negative ICC
#' despite tiny drift; read drift there, not ICC.
#'
#' @param pairs Pairs data frame from [make_pairs()].
#' @param thresholds Numeric verdict thresholds in 0-100; must match the
#'   thresholds used to build `pairs`.
#' @return A data frame with `icc_a1`, `mean_abs_drift`, `ref_score_sd`,
#'   `range_restricted`, and one `agreement_t*` column per threshold.
#'   Zero rows, with the same columns, when `pairs` is empty.
#' @examples
#' df <- data.frame(text_id = c("a", "a", "b", "b"), judge = "j",
#'                  run = c("1", "2", "1", "2"), score = c(10, 12, 90, 88),
#'                  variant = c("base", "control", "base", "control"),
#'                  class = c("human", "human", "ai", "ai"),
#'                  stringsAsFactors = FALSE)
#' icc_within(make_pairs(df)$pairs)
#' @export
icc_within <- function(pairs, thresholds = c(20, 50)) {
  thresholds <- .validate_thresholds(thresholds)
  .check_pair_columns(pairs, thresholds)
  empty <- data.frame(judge = character(), kind = character(),
                      variant = character(), class = character(),
                      n_pairs = integer(), icc_a1 = numeric(),
                      mean_abs_drift = numeric(), ref_score_sd = numeric(),
                      range_restricted = integer(),
                      stringsAsFactors = FALSE)
  for (t in thresholds)
    empty[[paste0("agreement_", .thr_label(t))]] <- numeric()
  if (!nrow(pairs)) return(empty)
  rows <- list()
  for (cls in .classes(pairs)) {
    sub <- if (cls == "all") pairs else pairs[pairs$class == cls, ]
    edits <- sub[sub$kind == "edit", ]
    if (nrow(edits)) {
      edits$variant <- "all_edits"
      sub <- rbind(sub, edits)
    }
    keys <- .group_rows(sub, c("judge", "kind", "variant"))
    for (ki in seq_len(nrow(keys))) {
      ps <- .subset_key(sub, keys[ki, ], c("judge", "kind", "variant"))
      ref_sd <- if (nrow(ps) > 1)
        sqrt(mean((ps$ref_score - mean(ps$ref_score))^2)) else 0
      row <- data.frame(judge = ps$judge[1], kind = ps$kind[1],
                        variant = ps$variant[1], class = cls,
                        n_pairs = nrow(ps),
                        icc_a1 = icc_a1(ps$ref_score, ps$score),
                        mean_abs_drift = mean(ps$abs_drift),
                        ref_score_sd = ref_sd,
                        range_restricted = as.integer(ref_sd < 5),
                        stringsAsFactors = FALSE)
      for (t in thresholds) {
        row[[paste0("agreement_", .thr_label(t))]] <-
          1 - mean(ps[[paste0("flip_", .thr_label(t))]])
      }
      rows[[length(rows) + 1L]] <- row
    }
  }
  do.call(rbind, rows)
}

#' Audit detector or judge scores for verdict stability
#'
#' Runs the full paired stability audit: pairs, flip summary, excess
#' edit flip over control, distance to threshold summary, and
#' within class ICC(A,1). The control (identical text rescored) flip
#' rate is the primary endpoint; an edit claim needs excess over
#' control. Stability is not validity: a stable score can still be
#' wrong, and this audit says nothing about accuracy or bias.
#'
#' @param df Score data frame, from [read_scores()] or in the same
#'   schema (see [read_scores()] for the schema and variant meanings).
#' @param thresholds Numeric verdict thresholds in 0-100.
#' @param score_scale `"percent"` (default) or `"unit"` for scores in
#'   0-1 as passed. It always describes `df` as passed: a `kind` column
#'   does not mark scores as already percent, and frames returned by
#'   [read_scores()] are already percent, so leave the default for them.
#' @return A list with data frames `pairs`, `summary`, `excess`,
#'   `distance`, and `icc`, plus `n_unpaired_edit_rows`. Tables have
#'   zero rows, with their usual columns, when there are no pairs.
#' @examples
#' path <- system.file("examples", "pilot2_scores.csv",
#'                     package = "detectaudit")
#' result <- audit_scores(read_scores(path))
#' result$summary[result$summary$class == "all", ]
#' result$excess[result$excess$class == "all", ]
#' @export
audit_scores <- function(df, thresholds = c(20, 50),
                         score_scale = c("percent", "unit")) {
  score_scale <- match.arg(score_scale)
  thresholds <- .validate_thresholds(thresholds)
  df <- .prepare(df, score_scale = score_scale)
  mp <- .make_pairs_norm(df, thresholds)
  summary <- flip_summary(mp$pairs, thresholds)
  list(pairs = mp$pairs, summary = summary, excess = excess_flip(summary),
       distance = distance_summary(mp$pairs, thresholds),
       icc = icc_within(mp$pairs, thresholds),
       n_unpaired_edit_rows = mp$n_unpaired_edit_rows)
}

# Command line use when this file is run directly, for example
# Rscript R/detectaudit.R scores.csv [outdir]
# The global environment guard keeps this inert when the package is
# loaded or the file is source()d.
if (identical(environment(), globalenv()) && sys.nframe() == 0L) {
  args <- commandArgs(trailingOnly = TRUE)
  if (!length(args)) stop("usage: Rscript R/detectaudit.R scores.csv [outdir]")
  result <- audit_scores(read_scores(args[1]))
  print(result$summary[result$summary$class == "all", ], row.names = FALSE)
  if (length(args) >= 2) {
    dir.create(args[2], showWarnings = FALSE, recursive = TRUE)
    for (nm in c("pairs", "summary", "excess", "distance", "icc")) {
      write.csv(result[[nm]], file.path(args[2], paste0(nm, ".csv")),
                       row.names = FALSE, fileEncoding = "UTF-8")
    }
    cat("wrote tidy CSVs to", args[2], "\n")
  }
}
