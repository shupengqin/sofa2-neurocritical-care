# =====================================================================
# 工具函数（base R 实现，无需额外安装包）
#   DeLong：Sun & Xu (2014) IEEE Signal Process Lett 快速算法
#   校准：校准截距（calibration-in-the-large，offset 模型）、校准斜率、Brier、O/E
#   NRI：连续（无分类）NRI；IDI：Pencina 2008
#   DCA：Vickers & Elkin 2006 净获益
# =====================================================================

format_p <- function(p) ifelse(is.na(p), NA, ifelse(p < 0.001, "<0.001", sprintf("%.3f", p)))

wilson_ci <- function(x, n, z = 1.96) {
  p <- x / n
  den <- 1 + z^2 / n
  ctr <- (p + z^2 / (2 * n)) / den
  half <- z * sqrt(p * (1 - p) / n + z^2 / (4 * n^2)) / den
  c(lo = ctr - half, hi = ctr + half)
}

# ---------------------------------------------------------------------
# 表 1
# ---------------------------------------------------------------------
fmt_med <- function(x) sprintf("%.0f (%.0f-%.0f)", median(x, na.rm = TRUE),
                               quantile(x, .25, na.rm = TRUE), quantile(x, .75, na.rm = TRUE))
fmt_n <- function(x) sprintf("%d (%.1f%%)", sum(x, na.rm = TRUE), 100 * mean(x, na.rm = TRUE))

table_one_rows <- function(d) {
  rows <- list(
    "N"                                   = as.character(nrow(d)),
    "Age, years, median (IQR)"            = fmt_med(d$age),
    "Male sex, n (%)"                     = fmt_n(d$gender %in% c("M", "Male")),
    "Diagnosis: AIS, n (%)"               = fmt_n(d$neuro_dx == "AIS"),
    "Diagnosis: ICH, n (%)"               = fmt_n(d$neuro_dx == "ICH"),
    "Diagnosis: SAH, n (%)"               = fmt_n(d$neuro_dx == "SAH"),
    "Diagnosis: TBI, n (%)"               = fmt_n(d$neuro_dx == "TBI"),
    "Continuous sedation on day 1, n (%)" = fmt_n(d$sedated_d1),
    "Pre-sedation GCS unavailable, n (%)" = fmt_n(d$presed_unavailable),
    "Verbal GCS not assessable (intubated), n (%)" = fmt_n(d$intubated_gcs_d1),
    "Drug treatment for delirium, n (%)"  = fmt_n(d$delirium_drug_d1 == 1),
    "SOFA-2 total (official), median (IQR)" = fmt_med(d$sofa2_total_a),
    "SOFA-2 brain (official), median (IQR)" = fmt_med(d$brain_sofa2_a),
    "SOFA-2 respiratory, median (IQR)"    = fmt_med(d$resp_sofa2),
    "SOFA-2 cardiovascular, median (IQR)" = fmt_med(d$cv_sofa2),
    "SOFA-2 liver, median (IQR)"          = fmt_med(d$liver_sofa2),
    "SOFA-2 kidney, median (IQR)"         = fmt_med(d$kidney_sofa2),
    "SOFA-2 hemostasis, median (IQR)"     = fmt_med(d$hemostasis_sofa2),
    "ICU length of stay, days, median (IQR)" = sprintf("%.1f (%.1f-%.1f)", median(d$los_icu, na.rm = TRUE),
                                                       quantile(d$los_icu, .25, na.rm = TRUE), quantile(d$los_icu, .75, na.rm = TRUE)),
    "In-hospital mortality, n (%)"        = fmt_n(d$hospital_expire_flag == 1)
  )
  if (!all(is.na(d$death_90d))) rows[["90-day mortality, n (%)"]] <- fmt_n(d$death_90d == 1)
  if (!all(is.na(d$sofa1_total))) rows[["SOFA-1 total, median (IQR)"]] <- fmt_med(d$sofa1_total)
  if (!all(is.na(d$apachescore))) rows[["APACHE IV score, median (IQR)"]] <- fmt_med(d$apachescore)
  rows
}

table_one <- function(d, cohort) {
  r <- table_one_rows(d)
  data.frame(cohort = cohort, variable = names(r), value = unlist(r), row.names = NULL)
}

table_one_by_outcome <- function(d, cohort) {
  s <- table_one_rows(d[d$hospital_expire_flag == 0, ])
  n <- table_one_rows(d[d$hospital_expire_flag == 1, ])
  v <- intersect(names(s), names(n))
  data.frame(cohort = cohort, variable = v, survivors = unlist(s[v]), non_survivors = unlist(n[v]), row.names = NULL)
}

# ---------------------------------------------------------------------
# 各分值死亡率与错误分级
# ---------------------------------------------------------------------
mortality_by_brain <- function(d, cohort) {
  algos <- c(brain_sofa2_a = "A: official (pre-sedation GCS; unknown = 0)",
             brain_sofa2_b = "B: recorded GCS",
             brain_sofa2_c = "C: sedated/intubated = normal",
             brain_sofa2_d = "D: post-sedation GCS if pre-sedation unknown",
             brain_sofa2_e = "E: modified (motor score if pre-sedation unknown)")
  do.call(rbind, lapply(names(algos), function(a) {
    do.call(rbind, lapply(sort(unique(d[[a]])), function(s) {
      y <- d$hospital_expire_flag[d[[a]] == s]
      ci <- wilson_ci(sum(y), length(y))
      data.frame(cohort = cohort, algorithm = algos[[a]], score = s, n = length(y),
                 deaths = sum(y), mort = mean(y), lo = ci[["lo"]], hi = ci[["hi"]])
    }))
  }))
}

misclass_table <- function(d, cohort) {
  z <- d[d$brain_sofa2_a == 0, ]
  do.call(rbind, lapply(c(FALSE, TRUE), function(g) {
    y <- z$hospital_expire_flag[z$presed_unavailable == g]
    ci <- wilson_ci(sum(y), length(y))
    data.frame(cohort = cohort,
               group = ifelse(g, "Sedated, pre-sedation GCS unknown (scored 0 by rule)", "GCS-based score 0"),
               n = length(y), deaths = sum(y), mortality = round(mean(y), 3),
               lo = round(ci[["lo"]], 3), hi = round(ci[["hi"]], 3))
  }))
}

misclass_adjusted <- function(d, cohort) {
  z <- d[d$brain_sofa2_a == 0, ]
  f <- glm(hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx,
           family = binomial, data = z)
  co <- summary(f)$coefficients["presed_unavailableTRUE", ]
  data.frame(cohort = cohort, n = nrow(z), deaths = sum(z$hospital_expire_flag),
             adjusted_for = "age, SOFA-2 non-brain score, diagnosis",
             or = round(exp(co[1]), 2), lo = round(exp(co[1] - 1.96 * co[2]), 2),
             hi = round(exp(co[1] + 1.96 * co[2]), 2), p = format_p(co[4]))
}

# ---------------------------------------------------------------------
# DeLong
# ---------------------------------------------------------------------
delong_core <- function(y, S) {
  # y: 0/1；S: 评分矩阵（列 = 评分）。返回 auc 向量与协方差矩阵
  S <- as.matrix(S)
  pos <- y == 1; m <- sum(pos); n <- sum(!pos)
  k <- ncol(S)
  V10 <- matrix(NA, m, k); V01 <- matrix(NA, n, k); auc <- numeric(k)
  for (j in seq_len(k)) {
    x <- S[pos, j]; z <- S[!pos, j]
    tz <- rank(c(x, z)); tx <- rank(x); ty <- rank(z)
    auc[j] <- (sum(tz[1:m]) - m * (m + 1) / 2) / (m * n)
    V10[, j] <- (tz[1:m] - tx) / n
    V01[, j] <- 1 - (tz[(m + 1):(m + n)] - ty) / m
  }
  S10 <- if (m > 1) cov(V10) else matrix(0, k, k)
  S01 <- if (n > 1) cov(V01) else matrix(0, k, k)
  list(auc = auc, cov = S10 / m + S01 / n)
}

auc_table <- function(d, scores, cohort, y = "hospital_expire_flag") {
  do.call(rbind, lapply(scores, function(s) {
    ok <- !is.na(d[[s]]) & !is.na(d[[y]])
    if (sum(ok) < 20 || length(unique(d[[y]][ok])) < 2) return(NULL)
    r <- delong_core(d[[y]][ok], d[[s]][ok])
    se <- sqrt(r$cov[1, 1])
    data.frame(cohort = cohort, outcome = y, score = s, n = sum(ok), events = sum(d[[y]][ok]),
               auc = round(r$auc, 3), lo = round(r$auc - 1.96 * se, 3), hi = round(r$auc + 1.96 * se, 3))
  }))
}

delong_pairs <- function(d, pairs, cohort, y = "hospital_expire_flag") {
  do.call(rbind, lapply(pairs, function(p) {
    ok <- !is.na(d[[p[1]]]) & !is.na(d[[p[2]]]) & !is.na(d[[y]])
    r <- delong_core(d[[y]][ok], cbind(d[[p[1]]][ok], d[[p[2]]][ok]))
    diff <- r$auc[1] - r$auc[2]
    se <- sqrt(r$cov[1, 1] + r$cov[2, 2] - 2 * r$cov[1, 2])
    z <- diff / se
    data.frame(cohort = cohort, score1 = p[1], score2 = p[2], n = sum(ok),
               auc1 = round(r$auc[1], 3), auc2 = round(r$auc[2], 3),
               diff = round(diff, 3), lo = round(diff - 1.96 * se, 3), hi = round(diff + 1.96 * se, 3),
               p = 2 * pnorm(-abs(z)))
  }))
}

roc_points <- function(d, scores, cohort, y = "hospital_expire_flag") {
  do.call(rbind, lapply(scores, function(s) {
    ok <- !is.na(d[[s]]); yy <- d[[y]][ok]; x <- d[[s]][ok]
    th <- sort(unique(x), decreasing = TRUE)
    tpr <- sapply(th, function(t) mean(x[yy == 1] >= t))
    fpr <- sapply(th, function(t) mean(x[yy == 0] >= t))
    data.frame(cohort = cohort, score = s, fpr = c(0, fpr, 1), tpr = c(0, tpr, 1))
  }))
}

# ---------------------------------------------------------------------
# 校准
# ---------------------------------------------------------------------
calibration_stats <- function(fit, d, score, cohort, y = "hospital_expire_flag") {
  d <- d[!is.na(d[[score]]), ]
  lp <- predict(fit, newdata = d, type = "link")
  p <- plogis(lp); yy <- d[[y]]
  ci <- glm(yy ~ offset(lp), family = binomial)
  cs <- glm(yy ~ lp, family = binomial)
  ici <- coef(summary(ci)); ics <- coef(summary(cs))
  data.frame(cohort = cohort, score = score, n = nrow(d),
             cal_intercept = sprintf("%.3f (%.3f to %.3f)", ici[1, 1], ici[1, 1] - 1.96 * ici[1, 2], ici[1, 1] + 1.96 * ici[1, 2]),
             cal_slope     = sprintf("%.3f (%.3f to %.3f)", ics[2, 1], ics[2, 1] - 1.96 * ics[2, 2], ics[2, 1] + 1.96 * ics[2, 2]),
             brier = round(mean((p - yy)^2), 4),
             o_e   = round(sum(yy) / sum(p), 3))
}

calibration_points <- function(fit, d, score, cohort, y = "hospital_expire_flag") {
  d <- d[!is.na(d[[score]]), ]
  d$pred <- predict(fit, newdata = d, type = "response")
  # 评分为整数：按分值分组，样本过少（< 30）的高分值合并
  s <- d[[score]]
  cuts <- sort(unique(s)); grp <- s
  tab <- table(s); big <- as.numeric(names(tab)[cumsum(rev(tab)) >= 30])
  top <- if (length(big)) max(as.numeric(names(tab))[rev(cumsum(rev(tab))) >= 30]) else max(s)
  grp[s > top] <- top
  do.call(rbind, lapply(sort(unique(grp)), function(g) {
    i <- grp == g; yy <- d[[y]][i]; ci <- wilson_ci(sum(yy), length(yy))
    data.frame(cohort = cohort, score = score, group = g, n = sum(i),
               pred = mean(d$pred[i]), obs = mean(yy), lo = ci[["lo"]], hi = ci[["hi"]])
  }))
}

# ---------------------------------------------------------------------
# NRI / IDI
# ---------------------------------------------------------------------
nri_idi_stat <- function(p_new, p_old, y) {
  up <- p_new > p_old; dn <- p_new < p_old
  ev <- y == 1; ne <- y == 0
  nri_e <- mean(up[ev]) - mean(dn[ev])
  nri_n <- mean(dn[ne]) - mean(up[ne])
  idi <- (mean(p_new[ev]) - mean(p_old[ev])) - (mean(p_new[ne]) - mean(p_old[ne]))
  c(nri = nri_e + nri_n, nri_events = nri_e, nri_nonevents = nri_n, idi = idi)
}

nri_idi_boot <- function(fit_new, fit_old, d, label, cohort, B = 1000, y = "hospital_expire_flag") {
  v_new <- all.vars(formula(fit_new))[2]; v_old <- all.vars(formula(fit_old))[2]
  d <- d[!is.na(d[[v_new]]) & !is.na(d[[v_old]]), ]
  p_new <- predict(fit_new, newdata = d, type = "response")
  p_old <- predict(fit_old, newdata = d, type = "response")
  yy <- d[[y]]
  est <- nri_idi_stat(p_new, p_old, yy)
  bt <- boot::boot(data.frame(p_new, p_old, yy), function(x, i) nri_idi_stat(x$p_new[i], x$p_old[i], x$yy[i]), R = B)
  ci <- t(sapply(seq_along(est), function(j) quantile(bt$t[, j], c(.025, .975), na.rm = TRUE)))
  f <- function(j) sprintf("%.3f (%.3f to %.3f)", est[j], ci[j, 1], ci[j, 2])
  data.frame(cohort = cohort, comparison = label, n = nrow(d),
             nri = f(1), nri_events = f(2), nri_nonevents = f(3), idi = f(4))
}

# ---------------------------------------------------------------------
# DCA
# ---------------------------------------------------------------------
dca_curve <- function(d, fits, cohort, y = "hospital_expire_flag", th = seq(0.01, 0.60, by = 0.01)) {
  vars <- unique(unlist(lapply(fits, function(f) all.vars(formula(f))[2])))
  ok <- stats::complete.cases(d[, vars, drop = FALSE]); d <- d[ok, ]
  yy <- d[[y]]; n <- length(yy); prev <- mean(yy)
  nb <- function(p, t) sum(p >= t & yy == 1) / n - sum(p >= t & yy == 0) / n * t / (1 - t)
  out <- lapply(names(fits), function(m) {
    p <- predict(fits[[m]], newdata = d, type = "response")
    data.frame(cohort = cohort, model = m, threshold = th, net_benefit = sapply(th, function(t) nb(p, t)))
  })
  out[[length(out) + 1]] <- data.frame(cohort = cohort, model = "Treat all", threshold = th,
                                       net_benefit = prev - (1 - prev) * th / (1 - th))
  out[[length(out) + 1]] <- data.frame(cohort = cohort, model = "Treat none", threshold = th, net_benefit = 0)
  do.call(rbind, out)
}

# ---------------------------------------------------------------------
# 亚组
# ---------------------------------------------------------------------
subgroup_auc <- function(d, cohort, new = "sofa2_total_b", ref = "sofa2_total_a",
                         comparison = "Recorded GCS minus official rule", y = "hospital_expire_flag") {
  groups <- list(
    "All patients"              = rep(TRUE, nrow(d)),
    "AIS"                       = d$neuro_dx == "AIS",
    "ICH"                       = d$neuro_dx == "ICH",
    "SAH"                       = d$neuro_dx == "SAH",
    "TBI"                       = d$neuro_dx == "TBI",
    "Age < 65"                  = d$age < 65,
    "Age >= 65"                 = d$age >= 65,
    "Sedated on day 1"          = d$sedated_d1,
    "Not sedated on day 1"      = !d$sedated_d1,
    "Intubated (verbal n/a)"    = d$intubated_gcs_d1,
    "Not intubated"             = !d$intubated_gcs_d1
  )
  do.call(rbind, lapply(names(groups), function(g) {
    z <- d[groups[[g]] %in% TRUE, ]
    if (nrow(z) < 50 || sum(z[[y]]) < 10) return(NULL)
    r <- delong_pairs(z, list(c(new, ref)), cohort, y)
    a <- auc_table(z, c(ref, new), cohort, y)
    data.frame(cohort = cohort, comparison = comparison, subgroup = g, n = nrow(z), events = sum(z[[y]]),
               auc_reference = sprintf("%.3f (%.3f-%.3f)", a$auc[1], a$lo[1], a$hi[1]),
               auc_new = sprintf("%.3f (%.3f-%.3f)", a$auc[2], a$lo[2], a$hi[2]),
               diff = r$diff, lo = r$lo, hi = r$hi, p = format_p(r$p))
  }))
}

forest_plot <- function(tab) {
  tab$subgroup <- factor(tab$subgroup, levels = rev(unique(tab$subgroup)))
  ggplot(tab, aes(diff, subgroup)) +
    geom_vline(xintercept = 0, linetype = 2, colour = "grey50") +
    geom_errorbar(aes(xmin = lo, xmax = hi), width = 0.25, orientation = "y") +
    geom_point(aes(size = n), shape = 15) +
    facet_grid(comparison ~ factor(cohort, levels = c("MIMIC-IV", "eICU-CRD"))) +
    labs(x = "AUROC difference versus the official SOFA-2 brain rule (95% CI)",
         y = NULL, size = "n") +
    theme_bw(base_size = 11) + theme(legend.position = "bottom")
}

# ---------------------------------------------------------------------
# 图片输出：PNG（300 dpi，预览）+ PDF（矢量）+ TIFF（600 dpi，LZW 压缩，投稿用）
# ---------------------------------------------------------------------
save_fig <- function(p, name, width, height, dir = "output/figures") {
  dir.create(dir, recursive = TRUE, showWarnings = FALSE)
  base <- file.path(dir, name)
  ggplot2::ggsave(paste0(base, ".png"), p, width = width, height = height, dpi = 300)
  ggplot2::ggsave(paste0(base, ".pdf"), p, width = width, height = height)
  ggplot2::ggsave(paste0(base, ".tif"), p, width = width, height = height, dpi = 600,
                  device = "tiff", compression = "lzw")
  invisible(base)
}
