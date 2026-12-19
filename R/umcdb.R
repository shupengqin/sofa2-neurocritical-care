# =====================================================================
# AmsterdamUMCdb（荷兰，单中心学术医院 ICU，2003–2016）：第三个外部验证队列
#   主要结局：28 天死亡（AmsterdamUMCdb 没有出院时间，无法计算院内死亡）
#   为与 MIMIC-IV 比较，MIMIC-IV 也同时报告 28 天死亡的结果（death_28d）
#   现有函数以 hospital_expire_flag 为结局列：本脚本中 UMCdb 的 hospital_expire_flag = death_28d（别名，仅在内存中）
# 输出：output/umcdb/*.csv, output/umcdb/summary.txt
# 运行：& "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\umcdb.R
# =====================================================================
suppressPackageStartupMessages({ library(dplyr); library(ggplot2); library(patchwork) })
set.seed(20261218)
B_BOOT <- 1000

get_script_dir <- function() {
  a <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(a)) dirname(normalizePath(sub("^--file=", "", a[1]))) else getwd()
}
setwd(normalizePath(file.path(get_script_dir(), "..")))
source(file.path("R", "functions.R"))
out <- "output/umcdb"; dir.create(out, recursive = TRUE, showWarnings = FALSE)
log_file <- file.path(out, "summary.txt"); cat("", file = log_file)
say <- function(...) { t <- paste0(...); cat(t, "\n"); cat(t, "\n", file = log_file, append = TRUE) }
show <- function(x) say(paste(capture.output(print(x, row.names = FALSE)), collapse = "\n"))
wr <- function(x, f) write.csv(x, file.path(out, f), row.names = FALSE)

lgl <- function(x) x %in% c("t", "true", "TRUE", TRUE)
prep <- function(d) {
  for (v in c("in_primary", "is_stepdown", "hosp_infusion", "presed_unavailable", "sedated_d1", "intubated_gcs_d1", "uo_reliable",
              "miss_bilirubin", "miss_platelets", "miss_creatinine", "in_sens_sdh")) if (v %in% names(d)) d[[v]] <- lgl(d[[v]])
  for (v in c("s1_resp", "s1_cv", "s1_liver", "s1_renal", "s1_coag", "cns_sofa1")) d[[v]] <- ifelse(is.na(d[[v]]), 0, d[[v]])
  d$U <- as.integer(!is.na(d$motor_pts_unknown))
  for (v in c("rass_min_d1", "ramsay_max_d1")) if (!v %in% names(d)) d[[v]] <- NA_real_
  d$adm_source <- factor(d$adm_source, levels = c("ED", "Other hospital", "Other"))
  d$sed_hours_cat <- cut(d$sed_hours_d1, c(-Inf, 0, 6, 12, Inf), labels = c("0", "0-6", "6-12", ">12"))
  # 第 1 天无任何 GCS 记录但在持续镇静中（AmsterdamUMCdb 中常见：深镇静时不记录 GCS）
  d$sed_nogcs <- d$n_gcs == 0 & d$sed_hours_d1 > 0
  # 广义“GCS 信息未知”：镇静前 GCS 未知，或镇静中第 1 天完全没有 GCS
  d$unknown_broad <- d$presed_unavailable | d$sed_nogcs
  d$U_broad <- as.integer(d$U == 1 | d$sed_nogcs)
  d$zero_group <- ifelse(d$presed_unavailable, "Pre-sedation GCS unknown",
                         ifelse(d$sed_nogcs, "Sedated, no GCS recorded on day 1",
                                ifelse(d$n_gcs == 0, "Not sedated, no GCS recorded", "GCS-based score of 0")))
  d
}
U_all <- prep(read.csv("data/umcdb_analysis.csv", stringsAsFactors = FALSE))
U_all$hospital_expire_flag <- U_all$death_28d          # 别名：现有函数使用该列名
umc <- filter(U_all, in_primary)
M_all <- prep(read.csv("data/mimic_analysis.csv", stringsAsFactors = FALSE))
mimic <- filter(M_all, in_primary)
mimic28 <- mimic; mimic28$hospital_expire_flag <- mimic28$death_28d   # MIMIC-IV，28 天死亡
say("AmsterdamUMCdb primary cohort: n = ", nrow(umc), ", 28-day deaths = ", sum(umc$death_28d),
    ", ICU deaths = ", sum(umc$icu_expire_flag), ", 90-day deaths = ", sum(umc$death_90d))
say("Diagnosis source: ", paste(names(table(umc$dx_source)), table(umc$dx_source), collapse = "; "))

# ---------------------------------------------------------------------
# U1 基线（UMCdb 年龄只有分组）
# ---------------------------------------------------------------------
t1 <- table_one(umc, "AmsterdamUMCdb")
t1$variable[t1$variable == "In-hospital mortality, n (%)"] <- "28-day mortality, n (%)"
t1 <- t1[t1$variable != "Age, years, median (IQR)" & !grepl("^APACHE", t1$variable), ]   # APACHE IV 评分仅 27 例有记录
ag <- table(factor(umc$agegroup, levels = c("18-39", "40-49", "50-59", "60-69", "70-79", "80+")))
t1 <- bind_rows(t1[1, ], data.frame(cohort = "AmsterdamUMCdb", variable = paste0("Age group ", names(ag), " years, n (%)"),
                                    value = sprintf("%d (%.1f%%)", as.integer(ag), 100 * as.numeric(ag) / nrow(umc))), t1[-1, ])
extra <- data.frame(cohort = "AmsterdamUMCdb",
  variable = c("ICU mortality, n (%)", "Invasive ventilation on day 1, n (%)", "Medium-care (step-down) admission, n (%)",
               "Admission 2003-2009, n (%)", "Diagnosis from APACHE IV, n (%)",
               "No GCS recorded on day 1, n (%)", "Sedated with no GCS recorded on day 1, n (%)"),
  value = c(fmt_n(umc$icu_expire_flag == 1), fmt_n(umc$vent_d1 == 1), fmt_n(umc$is_stepdown),
            fmt_n(umc$admissionyeargroup == "2003-2009"), fmt_n(umc$dx_source != "local"),
            fmt_n(umc$n_gcs == 0), fmt_n(umc$sed_nogcs)))
t1 <- bind_rows(t1, extra)
wr(t1, "u1_baseline.csv")

# ---------------------------------------------------------------------
# U2 各脑部算法下分值的死亡率
# ---------------------------------------------------------------------
mb <- mortality_by_brain(umc, "AmsterdamUMCdb")
wr(mb, "u2_mortality_by_brain.csv")
say("\n== U2. 28-day mortality by day-1 brain score, rules A-E =="); show(transform(mb, mort = round(mort, 3), lo = round(lo, 3), hi = round(hi, 3)))

# ---------------------------------------------------------------------
# U3 核心结果：官方规则脑部 0 分组的构成与死亡率
# ---------------------------------------------------------------------
z0 <- umc[umc$brain_sofa2_a == 0, ]
lev0 <- c("GCS-based score of 0", "Pre-sedation GCS unknown", "Sedated, no GCS recorded on day 1", "Not sedated, no GCS recorded")
grp_tab <- function(z, cohort) bind_rows(lapply(lev0, function(g) {
  yy <- z$hospital_expire_flag[z$zero_group == g]; if (!length(yy)) return(NULL); ci <- wilson_ci(sum(yy), length(yy))
  data.frame(cohort = cohort, group = g, n = length(yy), deaths = sum(yy), mort = mean(yy), lo = ci[["lo"]], hi = ci[["hi"]],
             rass_median = median(z$rass_min_d1[z$zero_group == g], na.rm = TRUE),
             ramsay_median = median(z$ramsay_max_d1[z$zero_group == g], na.rm = TRUE),
             vent = mean(z$vent_d1[z$zero_group == g]))
}))
g0 <- bind_rows(grp_tab(z0, "AmsterdamUMCdb (28-day)"),
                grp_tab(mimic28[mimic28$brain_sofa2_a == 0, ], "MIMIC-IV (28-day)"))
wr(g0, "u3_zero_group_composition.csv")
say("\n== U3. Official brain score 0: composition and 28-day mortality =="); show(transform(g0, mort = round(mort, 3), lo = round(lo, 3), hi = round(hi, 3), vent = round(vent, 2)))

# 校正 OR：Firth 惩罚 Logistic（参照组小，普通 Logistic 不稳定）
firth <- function(form, data, maxit = 100, tol = 1e-8) {
  mf <- model.frame(form, data); X <- model.matrix(form, mf); yy <- model.response(mf)
  X <- X[, !is.na(coef(lm.fit(X, yy))), drop = FALSE]
  b <- rep(0, ncol(X))
  for (it in seq_len(maxit)) {
    p <- plogis(drop(X %*% b)); w <- p * (1 - p)
    I <- crossprod(X * sqrt(w)); Ii <- solve(I)
    h <- rowSums((X * sqrt(w)) %*% Ii * (X * sqrt(w)))
    Us <- crossprod(X, yy - p + h * (0.5 - p))
    step <- drop(Ii %*% Us); b <- b + step
    if (max(abs(step)) < tol) break
  }
  p <- plogis(drop(X %*% b)); Ii <- solve(crossprod(X * sqrt(p * (1 - p))))
  names(b) <- colnames(X); list(coef = b, se = sqrt(diag(Ii)))
}
or_row <- function(form, data, term, cohort, label, definition) {
  data <- droplevels(data)
  g <- tryCatch(glm(form, family = binomial, data = data), error = function(e) NULL)
  f <- firth(form, data)
  co <- if (!is.null(g) && term %in% rownames(summary(g)$coefficients)) summary(g)$coefficients[term, ] else rep(NA, 4)
  data.frame(cohort = cohort, definition = definition, model = label, n = nrow(data), events = sum(data$hospital_expire_flag),
             n_exposed = sum(data[[sub("TRUE$", "", term)]]),
             or = exp(co[1]), lo = exp(co[1] - 1.96 * co[2]), hi = exp(co[1] + 1.96 * co[2]), p = co[4],
             or_firth = exp(f$coef[[term]]), lo_firth = exp(f$coef[[term]] - 1.96 * f$se[[term]]),
             hi_firth = exp(f$coef[[term]] + 1.96 * f$se[[term]]))
}
core <- function(d, cohort) {
  z <- d[d$brain_sofa2_a == 0, ]
  zb <- z[z$zero_group %in% c("GCS-based score of 0", "Pre-sedation GCS unknown", "Sedated, no GCS recorded on day 1"), ]
  zn <- z[z$zero_group %in% c("GCS-based score of 0", "Pre-sedation GCS unknown"), ]
  m1 <- hospital_expire_flag ~ X + age + sofa2_nonbrain + neuro_dx
  m2 <- hospital_expire_flag ~ X + age + sofa2_nonbrain + neuro_dx + vent_d1
  mk <- function(f, v) as.formula(sub("X", v, deparse(f)))
  bind_rows(
    or_row(mk(m1, "presed_unavailable"), z, "presed_unavailableTRUE", cohort, "M1", "Harmonized (same code as MIMIC-IV/eICU-CRD): unknown vs all other score-0"),
    or_row(mk(m2, "presed_unavailable"), z, "presed_unavailableTRUE", cohort, "M2 (+ ventilation)", "Harmonized (same code as MIMIC-IV/eICU-CRD): unknown vs all other score-0"),
    or_row(mk(m1, "presed_unavailable"), zn, "presed_unavailableTRUE", cohort, "M1", "Unknown pre-sedation GCS vs GCS-based score of 0"),
    or_row(mk(m2, "presed_unavailable"), zn, "presed_unavailableTRUE", cohort, "M2 (+ ventilation)", "Unknown pre-sedation GCS vs GCS-based score of 0"),
    or_row(mk(m1, "unknown_broad"), zb, "unknown_broadTRUE", cohort, "M1", "Broad (unknown pre-sedation GCS or sedated without any GCS) vs GCS-based score of 0"),
    or_row(mk(m2, "unknown_broad"), zb, "unknown_broadTRUE", cohort, "M2 (+ ventilation)", "Broad (unknown pre-sedation GCS or sedated without any GCS) vs GCS-based score of 0"))
}
core_or <- bind_rows(core(umc, "AmsterdamUMCdb (28-day)"), core(mimic28, "MIMIC-IV (28-day)"))
wr(core_or, "u3_adjusted_or.csv")
say("\n== U3. Adjusted OR for death (official brain score 0); ordinary and Firth ==")
show(transform(core_or[, c("cohort", "definition", "model", "n", "events", "n_exposed", "or", "lo", "hi", "or_firth", "lo_firth", "hi_firth")],
               or = round(or, 2), lo = round(lo, 2), hi = round(hi, 2), or_firth = round(or_firth, 2), lo_firth = round(lo_firth, 2), hi_firth = round(hi_firth, 2)))

# 镇静深度：RASS / Ramsay（AmsterdamUMCdb 特有）
sd_tab <- umc %>% mutate(group = ifelse(brain_sofa2_a == 0, zero_group, paste0("Official brain score ", ifelse(brain_sofa2_a >= 3, "3-4", "1-2")))) %>%
  group_by(group) %>%
  summarise(n = n(), rass_recorded = sum(!is.na(rass_min_d1)), rass_min_median = median(rass_min_d1, na.rm = TRUE),
            rass_le_minus4 = mean(rass_min_d1 <= -4, na.rm = TRUE), ramsay_recorded = sum(!is.na(ramsay_max_d1)),
            ramsay_max_median = median(ramsay_max_d1, na.rm = TRUE), ramsay_ge5 = mean(ramsay_max_d1 >= 5, na.rm = TRUE),
            sed_hours_median = median(sed_hours_d1), mortality_28d = mean(death_28d), .groups = "drop")
wr(sd_tab, "u3_sedation_depth.csv")
say("\n== U3. Sedation depth on day 1 (deepest RASS, highest Ramsay) =="); show(sd_tab)

# ---------------------------------------------------------------------
# U4 区分度与 DeLong
# ---------------------------------------------------------------------
sc <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa2_total_d", "sofa2_nonbrain", "sofa1_total")
lab <- c(sofa2_total_a = "SOFA-2 (official brain rule)", sofa2_total_e = "SOFA-2 (modified rule)", sofa2_total_b = "SOFA-2 (recorded GCS)",
         sofa2_total_c = "SOFA-2 (sedated/intubated = normal)", sofa2_total_d = "SOFA-2 (post-sedation GCS)",
         sofa2_nonbrain = "SOFA-2 without brain domain", sofa1_total = "SOFA-1")
auc_u <- bind_rows(auc_table(umc, sc, "AmsterdamUMCdb", "hospital_expire_flag"),
                   auc_table(umc, sc, "AmsterdamUMCdb (ICU mortality)", "icu_expire_flag"),
                   auc_table(umc, sc, "AmsterdamUMCdb (90-day mortality)", "death_90d"),
                   auc_table(mimic28, sc, "MIMIC-IV (28-day mortality)", "hospital_expire_flag"))
auc_u$score_label <- lab[auc_u$score]
wr(auc_u, "u4_auroc.csv")
say("\n== U4. AUROC (DeLong 95% CI) =="); show(auc_u[, c("cohort", "score_label", "n", "events", "auc", "lo", "hi")])
pairs <- list(c("sofa2_total_a", "sofa1_total"), c("sofa2_total_e", "sofa2_total_a"), c("sofa2_total_b", "sofa2_total_a"),
              c("sofa2_total_a", "sofa2_total_c"), c("sofa2_total_d", "sofa2_total_a"), c("sofa2_total_a", "sofa2_nonbrain"))
dl_u <- bind_rows(delong_pairs(umc, pairs, "AmsterdamUMCdb"), delong_pairs(mimic28, pairs, "MIMIC-IV (28-day mortality)"))
dl_u$score1_label <- lab[dl_u$score1]; dl_u$score2_label <- lab[dl_u$score2]; dl_u$p_fmt <- format_p(dl_u$p)
wr(dl_u, "u4_delong.csv")
say("\n== U4. Paired DeLong (score1 - score2) =="); show(dl_u[, c("cohort", "score1_label", "score2_label", "n", "diff", "lo", "hi", "p_fmt")])

# 替代处理规则：广义未知时固定计 k 分 / 指示变量
add_rules <- function(d) {
  for (k in 1:4) d[[paste0("tot_fixb", k)]] <- d$sofa2_nonbrain + pmax(d$gcs_pts_known, k * d$U_broad, d$delirium_drug_d1)
  d
}
umc <- add_rules(umc); mimic28 <- add_rules(mimic28)
rules <- bind_rows(lapply(list(list(umc, "AmsterdamUMCdb"), list(mimic28, "MIMIC-IV (28-day mortality)")), function(x) {
  s <- c("sofa2_total_a", paste0("tot_fixb", 1:4), "sofa2_total_e")
  a <- auc_table(x[[1]], s, x[[2]]); dl <- delong_pairs(x[[1]], lapply(s[-1], function(v) c(v, "sofa2_total_a")), x[[2]])
  a$diff_vs_A <- c(NA, dl$diff); a$diff_lo <- c(NA, dl$lo); a$diff_hi <- c(NA, dl$hi); a$p_vs_A <- c(NA, format_p(dl$p)); a
}))
wr(rules, "u4_alternative_rules.csv")
say("\n== U4. Fixed points when GCS information is unknown (broad definition) =="); show(rules)

lrt <- function(fb, fs) pchisq(2 * (as.numeric(logLik(fb)) - as.numeric(logLik(fs))), df = length(coef(fb)) - length(coef(fs)), lower.tail = FALSE)
inc <- bind_rows(lapply(list(list(umc, "AmsterdamUMCdb"), list(mimic28, "MIMIC-IV (28-day mortality)")), function(x) {
  z <- x[[1]]
  f0 <- glm(hospital_expire_flag ~ sofa2_total_a + vent_d1, family = binomial, data = z)
  f1 <- glm(hospital_expire_flag ~ sofa2_total_a + vent_d1 + U_broad, family = binomial, data = z)
  g0 <- glm(hospital_expire_flag ~ sofa2_total_a, family = binomial, data = z)
  g1 <- glm(hospital_expire_flag ~ sofa2_total_a + U_broad, family = binomial, data = z)
  co <- function(f) { k <- summary(f)$coefficients["U_broad", ]; c(exp(k[1]), exp(k[1] - 1.96 * k[2]), exp(k[1] + 1.96 * k[2])) }
  data.frame(cohort = x[[2]], comparison = c("A + U vs A", "A + ventilation + U vs A + ventilation"),
             or_U = c(co(g1)[1], co(f1)[1]), lo = c(co(g1)[2], co(f1)[2]), hi = c(co(g1)[3], co(f1)[3]),
             lrt_p = c(lrt(g1, g0), lrt(f1, f0)))
}))
wr(inc, "u4_indicator_models.csv")
say("\n== U4. Indicator of unknown GCS information (broad), within-cohort models =="); show(inc)

# ---------------------------------------------------------------------
# U5 校准：在 MIMIC-IV（28 天死亡）拟合，外推到 AmsterdamUMCdb
# ---------------------------------------------------------------------
cal_s <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa1_total")
fits <- lapply(setNames(cal_s, cal_s), function(s) glm(reformulate(s, "hospital_expire_flag"), family = binomial, data = mimic28))
cal <- bind_rows(lapply(cal_s, function(s) calibration_stats(fits[[s]], umc, s, "AmsterdamUMCdb (external; MIMIC-IV 28-day model)")))
cal$score_label <- lab[cal$score]
wr(cal, "u5_calibration.csv")
say("\n== U5. Calibration in AmsterdamUMCdb of models fitted in MIMIC-IV (28-day mortality) =="); show(cal)

# ---------------------------------------------------------------------
# U6 敏感性分析
# ---------------------------------------------------------------------
sens <- list(
  "Primary (28-day mortality)" = list(d = umc, y = "hospital_expire_flag"),
  "ICU mortality" = list(d = umc, y = "icu_expire_flag"),
  "90-day mortality" = list(d = umc, y = "death_90d"),
  "Excluding medium-care admissions" = list(d = filter(umc, !is_stepdown), y = "hospital_expire_flag"),
  "Diagnosis from APACHE IV only" = list(d = filter(umc, dx_source != "local"), y = "hospital_expire_flag"),
  "Admissions 2010-2016" = list(d = filter(umc, admissionyeargroup == "2010-2016"), y = "hospital_expire_flag"),
  "Including subdural hematoma" = list(d = U_all, y = "hospital_expire_flag"),
  "Complete labs (Cr, platelets, bilirubin)" = list(d = filter(umc, !miss_creatinine, !miss_platelets, !miss_bilirubin), y = "hospital_expire_flag"))
sens_tab <- bind_rows(lapply(names(sens), function(nm) {
  s <- sens[[nm]]; a <- auc_table(s$d, c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa1_total"), nm, s$y)
  dl <- delong_pairs(s$d, list(c("sofa2_total_a", "sofa1_total"), c("sofa2_total_b", "sofa2_total_a"), c("sofa2_total_e", "sofa2_total_a")), nm, s$y)
  a$a_minus_sofa1 <- sprintf("%.3f (%.3f to %.3f)", dl$diff[1], dl$lo[1], dl$hi[1])
  a$b_minus_a <- sprintf("%.3f (%.3f to %.3f), p=%s", dl$diff[2], dl$lo[2], dl$hi[2], format_p(dl$p[2]))
  a$e_minus_a <- sprintf("%.3f (%.3f to %.3f), p=%s", dl$diff[3], dl$lo[3], dl$hi[3], format_p(dl$p[3]))
  a
}))
sens_tab$score_label <- lab[sens_tab$score]
wr(sens_tab, "u6_sensitivity.csv")
say("\n== U6. Sensitivity analyses (AUROC) =="); show(sens_tab[, c("cohort", "score_label", "n", "events", "auc", "lo", "hi")])
show(unique(sens_tab[, c("cohort", "a_minus_sofa1", "b_minus_a", "e_minus_a")]))

# 洗脱期
w <- read.csv("data/umcdb_washout.csv"); w$presed_unavailable <- lgl(w$presed_unavailable)
wash <- bind_rows(lapply(c(0, 60, 120), function(wm) {
  ww <- w[w$wmin == wm, c("stay_id", "gcs_pts_known", "presed_unavailable")]; names(ww)[-1] <- paste0(names(ww)[-1], "_w")
  z <- left_join(umc, ww, by = "stay_id"); z$gcs_pts_known_w[is.na(z$gcs_pts_known_w)] <- 0
  z$presed_unavailable_w <- z$presed_unavailable_w %in% TRUE
  z$brain_a_w <- pmax(z$gcs_pts_known_w, z$delirium_drug_d1); z0 <- z[z$brain_a_w == 0, ]
  data.frame(washout_min = wm, n_zero = nrow(z0), n_unknown = sum(z0$presed_unavailable_w),
             mort_unknown = mean(z0$hospital_expire_flag[z0$presed_unavailable_w]),
             mort_gcs_based = mean(z0$hospital_expire_flag[!z0$presed_unavailable_w & z0$n_gcs > 0]),
             n_gcs_based = sum(!z0$presed_unavailable_w & z0$n_gcs > 0))
}))
wr(wash, "u6_washout.csv")
say("\n== U6. Sedation wash-out =="); show(wash)
say("\nDone. Output: ", out)
