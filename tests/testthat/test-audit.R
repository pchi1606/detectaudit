scores_df <- function(text_id, run, score, variant, class = "") {
  data.frame(text_id = text_id, judge = "j", run = run, score = score,
             variant = variant, class = class, stringsAsFactors = FALSE)
}

test_that("control flip is resampling instability", {
  result <- audit_scores(scores_df(
    text_id = c("a", "a", "a", "b", "b", "b"),
    run = c("1", "2", "1", "1", "2", "1"),
    score = c(10, 25, 60, 90, 85, 40),
    variant = c("base", "control", "punct", "base", "control", "punct"),
    class = c("human", "human", "human", "ai", "ai", "ai")))
  ctrl <- result$summary[result$summary$kind == "control" &
                         result$summary$class == "all" &
                         result$summary$threshold == 20, ]
  expect_equal(ctrl$n_flips, 1L)
  expect_equal(ctrl$n_pairs, 2L)
  expect_equal(ctrl$mean_abs_drift, 10)
})

test_that("edit flip and excess over control", {
  result <- audit_scores(scores_df(
    text_id = c("a", "a", "a", "b", "b", "b"),
    run = c("1", "2", "1", "1", "2", "1"),
    score = c(10, 25, 60, 90, 85, 40),
    variant = c("base", "control", "punct", "base", "control", "punct"),
    class = c("human", "human", "human", "ai", "ai", "ai")))
  excess <- result$excess[result$excess$class == "all" &
                          result$excess$variant == "punct" &
                          result$excess$threshold == 50, ]
  expect_equal(excess$edit_flip_rate, 1)
  expect_equal(excess$control_flip_rate, 0)
  expect_equal(excess$excess_flip_rate, 1)
})

test_that("threshold boundary score is flagged", {
  result <- audit_scores(scores_df(c("a", "a"), c("1", "2"), c(19, 20),
                                   c("base", "control")))
  expect_equal(result$pairs$flip_t20, 1L)
  expect_equal(result$pairs$dist_t20, 1)
})

test_that("distance bins use reference distance to threshold", {
  result <- audit_scores(scores_df(
    text_id = c("a", "a", "b", "b"), run = c("1", "2", "1", "2"),
    score = c(10, 25, 90, 85),
    variant = c("base", "control", "base", "control")))
  dist <- result$distance[result$distance$threshold == 20, ]
  expect_equal(dist$flip_rate[dist$distance_bin == "10-20"], 1)
  expect_equal(dist$flip_rate[dist$distance_bin == "20+"], 0)
})

test_that("multiple unedited runs form all unordered pairs", {
  result <- audit_scores(scores_df(
    c("a", "a", "a"), c("1", "2", "3"), c(10, 30, 15),
    c("base", "control", "control")))
  expect_equal(nrow(result$pairs), 3L)
})

test_that("unpaired edit rows are counted, not paired", {
  result <- audit_scores(scores_df(
    c("a", "b", "b"), c("1", "1", "2"), c(10, 10, 12),
    c("punct", "base", "control")))
  expect_equal(result$n_unpaired_edit_rows, 1L)
  expect_equal(nrow(result$pairs), 1L)
})

test_that("audit with no pairs returns empty typed tables", {
  result <- audit_scores(scores_df("a", "1", 10, "base"))
  expect_equal(nrow(result$pairs), 0L)
  expect_equal(nrow(result$summary), 0L)
  expect_equal(nrow(result$excess), 0L)
  expect_equal(nrow(result$distance), 0L)
  expect_equal(nrow(result$icc), 0L)
  expect_true(all(c("flip_t20", "dist_t50") %in% names(result$pairs)))
  expect_true("flip_rate" %in% names(result$summary))
  expect_true("excess_flip_rate" %in% names(result$excess))
  expect_true("agreement_t20" %in% names(result$icc))
})

test_that("excess is NA when there are no control pairs", {
  result <- audit_scores(scores_df(c("a", "a"), c("1", "1"), c(10, 60),
                                   c("base", "punct")))
  expect_true(all(is.na(result$excess$control_flip_rate)))
  expect_true(all(is.na(result$excess$excess_flip_rate)))
})

test_that("pilot 2 golden numbers match the Python package", {
  path <- system.file("examples", "pilot2_scores.csv",
                      package = "detectaudit")
  expect_true(nzchar(path) && file.exists(path))
  result <- audit_scores(read_scores(path))
  ctrl <- result$summary[result$summary$judge == "openai/gpt-oss-20b" &
                         result$summary$kind == "control" &
                         result$summary$class == "all", ]
  expect_equal(ctrl$n_flips[ctrl$threshold == 20], 12L)
  expect_equal(ctrl$n_flips[ctrl$threshold == 50], 20L)
  expect_equal(ctrl$n_pairs[ctrl$threshold == 20], 60L)
  edit <- result$pairs[result$pairs$judge == "openai/gpt-oss-20b" &
                       result$pairs$kind == "edit", ]
  expect_equal(nrow(edit), 240L)
  expect_equal(sum(edit$flip_t20), 49L)
  expect_equal(sum(edit$flip_t50), 80L)
  gemini <- result$summary[result$summary$judge == "gemini-3.1-flash-lite" &
                           result$summary$kind == "control" &
                           result$summary$class == "all", ]
  expect_equal(gemini$n_flips, c(0L, 0L))
})

test_that("case is normalised, pooled all_edits row exists, class checked", {
  result <- audit_scores(scores_df(
    text_id = c("a", "a", "a"), run = c("1", "2", "1"),
    score = c(10, 90, 80), variant = c("base", "control", "Punct"),
    class = c("Human", "Human", "Human")))
  pooled <- result$summary[result$summary$variant == "all_edits" &
                           result$summary$class == "all" &
                           result$summary$threshold == 20, ]
  expect_equal(nrow(pooled), 1L)
  expect_equal(pooled$n_flips, 1L)
  expect_true(all(result$summary$variant == tolower(result$summary$variant)))
  icc_pooled <- result$icc[result$icc$variant == "all_edits" &
                           result$icc$class == "all", ]
  expect_equal(nrow(icc_pooled), 1L)
  expect_equal(icc_pooled$n_pairs, 1L)
  bad <- scores_df(c("a", "a"), c("1", "2"), c(10, 90),
                   c("base", "control"), class = c("human", "ai"))
  expect_error(audit_scores(bad), "inconsistent class")
  expect_error(read_scores("scores.jsonl"), "CSV only")
})

test_that("natural run order, typo and unit-scale warnings", {
  df <- scores_df(c("a", "a", "a"), c("10", "2", "3"), c(90, 10, 50),
                  c("base", "base", "punct"))
  result <- audit_scores(df)
  edit <- result$pairs[result$pairs$kind == "edit", ]
  expect_equal(edit$ref_run, "2")
  ctrl <- result$pairs[result$pairs$kind == "control", ]
  expect_equal(c(ctrl$ref_run, ctrl$run), c("2", "10"))

  unit <- scores_df(c("a", "a"), c("1", "2"), c(0.1, 0.9),
                    c("base", "control"))
  expect_warning(audit_scores(unit), "score_scale")
  expect_no_warning(audit_scores(unit, score_scale = "unit"))
  expect_no_warning(make_pairs(unit, score_scale = "unit"))

  typo <- scores_df(c("a", "a"), c("1", "1"), c(10, 90),
                    c("base", "contol"))
  expect_warning(audit_scores(typo), "check for a typo")
})

test_that("NA identifier and Unicode whitespace match Python", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  nbsp <- "\u00a0"; em <- "\u2003"
  writeLines(c("text_id,judge,run,score,variant,class",
               paste0(nbsp, "NA", nbsp, ",NA,NA,", em, "10", em, ",",
                      nbsp, "Base", nbsp, ",NA"),
               "NA,NA,2,90,control,NA"), path, useBytes = TRUE)
  scores <- read_scores(path)
  expect_equal(scores$text_id[1], "NA")
  expect_equal(scores$judge[1], "NA")
  expect_equal(scores$run[1], "NA")
  expect_equal(scores$variant[1], "base")
  expect_equal(scores$class[1], "na")
  expect_equal(scores$score[1], 10)
})

test_that("make_pairs score_scale unit and kind match Python", {
  raw <- data.frame(text_id = "a", judge = "j", run = c("1", "2"),
                    score = c(0.10, 0.90),
                    variant = c("base", "control"),
                    kind = c("base", "control"),
                    stringsAsFactors = FALSE)
  mp <- make_pairs(raw, score_scale = "unit")
  expect_equal(mp$n_unpaired_edit_rows, 0L)
  expect_equal(c(mp$pairs$ref_score, mp$pairs$score), c(10, 90))
  expect_error(make_pairs(raw, score_scale = "bogus"))
  raw$kind <- c("edit", "control")
  expect_error(make_pairs(raw, score_scale = "unit"), "kind")
})

test_that("Unicode digit runs are text, ASCII lower only, separator keys", {
  for (run in c("²", "٢", "١٠")) {
    df <- scores_df(c("a", "a", "a"), c(run, "2", "3"), c(90, 10, 50),
                    c("base", "base", "punct"))
    edit <- audit_scores(df)$pairs
    expect_equal(edit$ref_run[edit$kind == "edit"], "2")
  }
  df <- scores_df(c("a", "a"), c("1", "2"), c(10, 90),
                  c("BASE", "Control"), class = c("ÄCLASS", "Äclass"))
  expect_setequal(unique(audit_scores(df)$summary$class),
                  c("all", "Äclass"))
  # Identifiers containing the old "\r" separator must not collide:
  # judge "a\rb"/text "c" and judge "a"/text "b\rc" are distinct rows.
  df <- data.frame(text_id = c("c", "b\rc"), judge = c("a\rb", "a"),
                   run = "1", score = c(10, 90), variant = "base",
                   stringsAsFactors = FALSE)
  expect_no_error(audit_scores(df))
})

test_that("unit scores at exact thresholds do not flip", {
  for (case in list(c(0.29, 29), c(0.57, 57), c(0.58, 58))) {
    df <- data.frame(
      text_id = c("a", "a"), judge = "j", run = c("1", "2"),
      score = c(case[1], case[1] + 0.01),
      variant = c("base", "control"), class = "human",
      stringsAsFactors = FALSE)
    r <- audit_scores(df, thresholds = case[2],
                      score_scale = "unit")
    s <- r$summary[r$summary$kind == "control" &
                     r$summary$class == "all", ]
    expect_equal(s$n_flips, 0L)
  }
  df <- data.frame(
    text_id = c("a", "a"), judge = "j", run = c("1", "2"),
    score = c(0.2899, 0.30), variant = c("base", "control"),
    class = "human", stringsAsFactors = FALSE)
  r <- audit_scores(df, thresholds = 29, score_scale = "unit")
  s <- r$summary[r$summary$kind == "control" &
                   r$summary$class == "all", ]
  expect_equal(s$n_flips, 1L)
})

test_that("unnamed index column in CSV is rejected", {
  path <- tempfile(fileext = ".csv")
  writeLines(c("text_id,judge,run,score,variant",
               "1,a,j,1,10,base",
               "2,a,j,2,25,control"), path)
  expect_error(read_scores(path),
               "same number of fields as the header")
})

test_that("OutDec comma does not change threshold labels", {
  old <- options(OutDec = ",")
  on.exit(options(old), add = TRUE)
  df <- data.frame(
    text_id = c("a", "a"), judge = "j", run = c("1", "2"),
    score = c(10, 25), variant = c("base", "control"),
    stringsAsFactors = FALSE)
  r <- audit_scores(df, thresholds = 0.5)
  expect_true("flip_t0.5" %in% names(r$pairs))
  expect_false("flip_t0,5" %in% names(r$pairs))
})

test_that("numeric identifiers keep fractional and large values", {
  df <- data.frame(
    text_id = c(100000, 100000), judge = c(3.5, 3.5),
    run = c(1, 2), score = c(10, 25),
    variant = c("base", "control"), stringsAsFactors = FALSE)
  r <- audit_scores(df, thresholds = 20)
  expect_identical(r$pairs$text_id[1], "100000")
  expect_identical(r$pairs$judge[1], "3.5")
  df2 <- data.frame(
    text_id = c(1.2, 1.4), judge = "j", run = c(1, 1),
    score = c(10, 25), variant = c("base", "control"),
    stringsAsFactors = FALSE)
  r2 <- audit_scores(df2, thresholds = 20)
  expect_equal(nrow(r2$pairs), 0L)
})

test_that("large numeric identifiers stay distinct and full", {
  df <- data.frame(
    text_id = c(1234567890123451, 1234567890123451),
    judge = "j", run = c(1, 2), score = c(10, 25),
    variant = c("base", "control"), stringsAsFactors = FALSE)
  r <- audit_scores(df, thresholds = 20)
  expect_identical(r$pairs$text_id[1], "1234567890123451")
})

test_that("base alias is the reference, not the control row", {
  mk <- function(label) data.frame(
    text_id = c("a", "a"), judge = "j", run = c("1", "1"),
    score = c(10, 62), variant = c(label, "control"),
    stringsAsFactors = FALSE)
  for (alias in c("original", "unedited")) {
    r <- audit_scores(mk(alias), thresholds = 20)
    expect_equal(r$pairs$ref_score[1], 10)
    expect_equal(r$pairs$drift[1], 52)
  }
})

test_that("non integer numeric identifiers stay distinct", {
  df <- data.frame(
    text_id = c(1734567890.123451, 1734567890.123452,
                1734567890.123451, 1734567890.123452),
    judge = "j", run = c(1, 1, 2, 2), score = c(10, 10, 25, 25),
    variant = c("base", "base", "control", "control"),
    stringsAsFactors = FALSE)
  r <- audit_scores(df, thresholds = 20)
  expect_equal(length(unique(r$pairs$text_id)), 2)
})
