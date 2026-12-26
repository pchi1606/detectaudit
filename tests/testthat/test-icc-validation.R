test_that("ICC(A,1) perfect agreement and known value", {
  expect_equal(icc_a1(c(10, 50, 90), c(10, 50, 90)), 1)
  expect_equal(icc_a1(c(10, 20, 30, 40), c(12, 18, 33, 37)), 0.9788,
               tolerance = 1e-3)
})

test_that("ICC(A,1) degenerate inputs are NA, not errors", {
  expect_true(is.na(icc_a1(5, 5)))
  expect_true(is.na(icc_a1(c(5, 5), c(5, 5))))
  expect_true(is.na(icc_a1(c(10, NA, 90), c(10, 50, 90))))
  expect_true(is.na(icc_a1(numeric(), numeric())))
})

test_that("ICC(A,1) rejects mismatched lengths instead of recycling", {
  expect_error(icc_a1(c(10, 50), c(10, 50, 90)), "same length")
  expect_error(icc_a1(c("a", "b"), c(1, 2)), "numeric")
})

test_that("within-class ICC rows flag range restriction", {
  df <- data.frame(
    text_id = c("a", "a", "b", "b"), judge = "j",
    run = c("1", "2", "1", "2"), score = c(1, 2, 2, 1),
    variant = c("base", "control", "base", "control"),
    class = "human", stringsAsFactors = FALSE)
  icc <- audit_scores(df)$icc
  human <- icc[icc$class == "human", ]
  expect_equal(human$range_restricted, 1L)
  expect_equal(human$mean_abs_drift, 1)
})

test_that("score validation rejects bad input", {
  base <- data.frame(text_id = "a", judge = "j", run = "1", score = 10,
                     variant = "base", stringsAsFactors = FALSE)
  expect_error(audit_scores(base[, names(base) != "score"]),
               "missing column")
  bad_score <- base
  bad_score$score <- 101
  expect_error(audit_scores(bad_score), "0-100")
  bad_score$score <- NA_real_
  expect_error(audit_scores(bad_score), "0-100")
  expect_error(audit_scores(base[0, ]), "no score rows")
  expect_error(audit_scores(base, thresholds = c(20, 20)), "duplicates")
  expect_error(audit_scores(base, thresholds = 101), "0-100")
})

test_that("duplicate rows are an error, variant case-insensitively", {
  df <- data.frame(text_id = c("a", "a"), judge = "j", run = c("1", "1"),
                   score = c(10, 12), variant = c("base", "Base"),
                   stringsAsFactors = FALSE)
  expect_error(audit_scores(df), "duplicate")
})

test_that("unit score scale is rescaled to percent", {
  df <- data.frame(text_id = c("a", "a"), judge = "j", run = c("1", "2"),
                   score = c(0.19, 0.20), variant = c("base", "control"),
                   stringsAsFactors = FALSE)
  result <- audit_scores(df, score_scale = "unit")
  expect_equal(result$pairs$flip_t20, 1L)
  expect_equal(result$pairs$ref_score, 19)
})

test_that("read_scores validates files and preserves identifier text", {
  path <- tempfile(fileext = ".csv")
  on.exit(unlink(path), add = TRUE)
  writeLines(c("text_id,judge,run,score,variant,class",
               "001,j,01,10,base,human",
               "001,j,02,25,control,human"), path)
  scores <- read_scores(path)
  expect_equal(scores$text_id, c("001", "001"))
  expect_equal(scores$run, c("01", "02"))
  expect_equal(scores$kind, c("base", "control"))

  writeLines(c("text_id,judge,run,variant", "a,j,1,base"), path)
  expect_error(read_scores(path), "missing column")

  writeLines(c("text_id,judge,run,score,variant",
               "a,j,1,not-a-score,base"), path)
  expect_error(read_scores(path), "0-100")
})

test_that("reserved labels and ambiguous double base rows are errors", {
  df <- data.frame(text_id = c("a", "a"), judge = "j", run = c("1", "2"),
                   score = c(10, 90), variant = c("base", "control"),
                   class = "all", stringsAsFactors = FALSE)
  expect_error(audit_scores(df), "reserved")
  df$class <- ""
  df$variant <- c("base", "all_edits")
  expect_error(audit_scores(df), "reserved")
  df <- data.frame(text_id = "a", judge = "j", run = "1",
                   score = c(10, 90, 90),
                   variant = c("base", "original", "punct"),
                   stringsAsFactors = FALSE)
  expect_error(audit_scores(df), "multiple base rows")
  df <- data.frame(text_id = " ", judge = "j", run = "1", score = 10,
                   variant = "base", stringsAsFactors = FALSE)
  expect_error(audit_scores(df), "missing or empty")
})

test_that("duplicate control aliases same run are rejected", {
  df <- data.frame(text_id = "a", judge = "j", run = c("1", "2", "2"),
                   score = c(10, 90, 90),
                   variant = c("base", "control", "ctrl"),
                   stringsAsFactors = FALSE)
  expect_error(audit_scores(df), "multiple control rows")
})

test_that("threshold labels are canonical and collisions rejected", {
  df <- data.frame(text_id = c("a", "a"), judge = "j", run = c("1", "2"),
                   score = c(10, 90), variant = c("base", "control"),
                   stringsAsFactors = FALSE)
  pairs <- make_pairs(df, thresholds = c(99.999999, 0.000001))$pairs
  expect_true("flip_t99.999999" %in% names(pairs))
  expect_true("flip_t1e-06" %in% names(pairs))
  expect_error(make_pairs(df, thresholds = c(20, 20.0000000001)),
               "too close to label")
  expect_error(flip_summary(pairs, thresholds = 30),
               "not built with these thresholds")
})

test_that("csv duplicate header and ragged rows are rejected", {
  p <- tempfile(fileext = ".csv")
  writeLines(c("text_id,judge,run,score,variant,score",
               "a,j,1,10,base,10"), p)
  expect_error(read_scores(p), "duplicate column")
  writeLines(c("text_id,judge,run,score,variant", "a,j,1,10"), p)
  expect_error(read_scores(p), "same number of fields")
})

test_that("whitespace class falls back to origin", {
  df <- data.frame(text_id = "a", judge = "j", run = "1", score = 10,
                   variant = "base", class = " ", origin = "Human",
                   stringsAsFactors = FALSE)
  expect_equal(audit_scores(df)$pairs$class, character(0))
  df2 <- rbind(df, transform(df, run = "2", variant = "control", score = 90))
  expect_equal(audit_scores(df2)$pairs$class, "human")
})

test_that("kind column does not block unit rescaling and must match variant", {
  df <- data.frame(text_id = c("a", "a"), judge = "j", run = c("1", "2"),
                   score = c(0.10, 0.90), variant = c("base", "control"),
                   kind = c("base", "control"), stringsAsFactors = FALSE)
  result <- audit_scores(df, score_scale = "unit")
  expect_equal(result$pairs$ref_score, 10)
  expect_equal(result$pairs$score, 90)
  df$kind <- c("edit", "control")
  expect_error(audit_scores(df, score_scale = "unit"), "kind")
})

test_that("exotic numeric forms match the Python grammar", {
  mk <- function(score) data.frame(
    text_id = c("a", "a"), judge = "j", run = c("1", "2"),
    score = c(score, "90"), variant = c("base", "control"),
    stringsAsFactors = FALSE)
  for (good in c("1e2", "+5", ".5", "5.", "00.50", " 12.5 "))
    expect_true(nrow(audit_scores(mk(good))$pairs) == 1, info = good)
  for (bad in c("1_0", "0x10", "5e", "Inf", "-Inf", "NaN", "infinity",
                "1,000", "5%", "\uFF15\uFF10", ".", "+"))
    expect_error(audit_scores(mk(bad)), "numeric", info = bad)
  p <- tempfile(fileext = ".csv")
  writeLines(c("text_id,judge,run,score,variant", "a,j,1,0x10,base"), p)
  expect_error(read_scores(p), "numeric")
  writeLines(c("text_id,judge,run,score,variant", "a,j,1,5e,base"), p)
  expect_error(read_scores(p), "numeric")
})
