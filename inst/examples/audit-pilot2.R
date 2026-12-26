# Example: audit the bundled pilot 2 score file (720 rows, scores only,
# no text). 60 texts, base + unedited control repeat + 4 benign edits,
# two judges. See the package README for pilot limits: this motivates
# the audit; it does not estimate any deployed detector's flip rate.
library(detectaudit)

path <- system.file("examples", "pilot2_scores.csv", package = "detectaudit")
result <- audit_scores(read_scores(path))

# Control (resampling) flip first, then excess edit flip over control.
print(result$summary[result$summary$class == "all", ], row.names = FALSE)
print(result$excess[result$excess$class == "all", ], row.names = FALSE)
print(result$icc, row.names = FALSE)
