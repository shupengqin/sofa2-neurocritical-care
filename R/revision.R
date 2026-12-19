# =====================================================================
# 审稿修订分析（R/revision.R）
#   R1 纯 ICU 队列（剔除 MIMIC-IV 降级病房）重做核心结果（表 2）
#   R2 核心结果的逐层校正（通气、镇静特征、外科/来源、合并症）与分层（仅通气 / 仅镇静）
#   R3 对照模型：官方 SOFA-2 + “镇静前 GCS 未知”指示变量；“未知时固定计 k 分”规则
#   R4 eICU 医院聚类：随机截距 Logistic（glmmPQL）+ 以医院为单位的聚类 bootstrap
#   R5 镇静洗脱期敏感性分析（0 / 60 / 120 分钟）
#   R6 完全按官方定义（单次 MAP、所有患者用尿量）计算的总分
#   R7 SOFA-1 → SOFA-2 逐器官替换，分解 AUROC 提升来源
#   核心结果图：output/figures/fig2_core_finding.{png,pdf,tif}
# 只依赖 base R + 推荐包（MASS、nlme）+ ggplot2/dplyr/patchwork
# 运行：& "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\revision.R
# =====================================================================
suppressPackageStartupMessages({ library(dplyr); library(ggplot2); library(patchwork); library(MASS) })
select <- dplyr::select
set.seed(20261212)
B_BOOT <- 1000

get_script_dir <- function() {
  a <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(a)) dirname(normalizePath(sub("^--file=", "", a[1]))) else getwd()
}
setwd(normalizePath(file.path(get_script_dir(), "..")))
source(file.path("R", "functions.R"))
out <- "output/revision"; dir.create(out, recursive = TRUE, showWarnings = FALSE)
log_file <- file.path(out, "summary.txt"); cat("", file = log_file)
say <- function(...) { t <- paste0(...); cat(t, "\n"); cat(t, "\n", file = log_file, append = TRUE) }
show <- function(x) say(paste(capture.output(print(x, row.names = FALSE)), collapse = "\n"))
y <- "hospital_expire_flag"

# ---------------------------------------------------------------------
# 数据
# ---------------------------------------------------------------------
lgl <- function(x) x %in% c("t", "true", "TRUE", TRUE)
prep <- function(f, fw) {
  d <- read.csv(f, stringsAsFactors = FALSE)
  for (v in c("in_primary", "is_stepdown", "hosp_infusion", "presed_unavailable", "sedated_d1", "intubated_gcs_d1", "uo_reliable",
              "miss_bilirubin", "miss_platelets", "miss_creatinine")) if (v %in% names(d)) d[[v]] <- lgl(d[[v]])
  for (v in c("s1_resp", "s1_cv", "s1_liver", "s1_renal", "s1_coag", "cns_sofa1")) d[[v]] <- ifelse(is.na(d[[v]]), 0, d[[v]])
  d$U <- as.integer(!is.na(d$motor_pts_unknown))            # 第 1 天存在“镇静中且镇静前 GCS 未知”的评估
  d$motor_u <- ifelse(is.na(d$motor_pts_unknown), 0, d$motor_pts_unknown)
  d$adm_source <- factor(d$adm_source, levels = c("ED", "Other hospital", "Other"))
  d$sed_hours_cat <- cut(d$sed_hours_d1, c(-Inf, 0, 6, 12, Inf), labels = c("0", "0-6", "6-12", ">12"))
  w <- read.csv(fw); w$presed_unavailable <- lgl(w$presed_unavailable)
  list(d = d, w = w)
}
M <- prep("data/mimic_analysis.csv", "data/mimic_washout.csv")
E <- prep("data/eicu_analysis.csv",  "data/eicu_washout.csv")
mimic    <- filter(M$d, in_primary)
mimic_icu <- filter(mimic, !is_stepdown)
eicu     <- filter(E$d, in_primary, hosp_infusion)
say("MIMIC-IV n = ", nrow(mimic), " (ICU only, excluding step-down units: ", nrow(mimic_icu), "); eICU-CRD n = ", nrow(eicu))

# ---------------------------------------------------------------------
# R1 + R2 核心结果：官方规则 0 分组内，“镇静前 GCS 未知”与死亡
# ---------------------------------------------------------------------
fmt_or <- function(f, term = "presed_unavailableTRUE") {
  co <- summary(f)$coefficients[term, ]
  c(or = exp(co[1]), lo = exp(co[1] - 1.96 * co[2]), hi = exp(co[1] + 1.96 * co[2]), p = co[4])
}
core_models <- function(d, cohort, has_charlson) {
  z <- d[d$brain_sofa2_a == 0, ]
  f <- list(
    "M1: age, non-brain SOFA-2, diagnosis" = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx,
    "M2: M1 + invasive ventilation" = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1,
    "M3: M2 + sedation hours, NMB, sedative type" = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1 +
      sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1,
    "M4: M3 + surgical admission, admission source" = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1 +
      sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1 + surgical + adm_source)
  if (has_charlson) f[["M5: M4 + Charlson index"]] <- update(f[[4]], . ~ . + charlson)
  bind_rows(lapply(names(f), function(nm) {
    m <- glm(f[[nm]], family = binomial, data = z)
    o <- fmt_or(m)
    data.frame(cohort = cohort, model = nm, n = nrow(z), events = sum(z[[y]]),
               or = o[["or.Estimate"]], lo = o[["lo.Estimate"]], hi = o[["hi.Estimate"]], p = o[["p.Pr(>|z|)"]])
  }))
}
strata_or <- function(d, cohort) {
  z <- d[d$brain_sofa2_a == 0, ]
  st <- list("Invasively ventilated on day 1" = z$vent_d1 == 1, "Sedated on day 1" = z$sedated_d1)
  bind_rows(lapply(names(st), function(nm) {
    s <- z[st[[nm]], ]
    if (sum(s$presed_unavailable) < 10 || sum(!s$presed_unavailable) < 10) return(NULL)
    mu <- mean(s[[y]][s$presed_unavailable]); mk <- mean(s[[y]][!s$presed_unavailable])
    # 任一组死亡数 < 5 时存在（准）完全分离，OR 不可估计，只报告死亡率
    if (min(sum(s[[y]][s$presed_unavailable]), sum(s[[y]][!s$presed_unavailable])) < 5) {
      o <- c("or.Estimate" = NA, "lo.Estimate" = NA, "hi.Estimate" = NA, "p.Pr(>|z|)" = NA)
    } else {
      m <- glm(hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx, family = binomial, data = s)
      o <- fmt_or(m)
    }
    data.frame(cohort = cohort, model = paste0("Restricted: ", nm), n = nrow(s), events = sum(s[[y]]),
               or = o[["or.Estimate"]], lo = o[["lo.Estimate"]], hi = o[["hi.Estimate"]], p = o[["p.Pr(>|z|)"]],
               mort_unknown = mu, mort_known = mk, n_unknown = sum(s$presed_unavailable))
  }))
}
core_or <- bind_rows(
  core_models(mimic, "MIMIC-IV", TRUE), strata_or(mimic, "MIMIC-IV"),
  core_models(mimic_icu, "MIMIC-IV ICU only", TRUE), strata_or(mimic_icu, "MIMIC-IV ICU only"),
  core_models(eicu, "eICU-CRD", FALSE), strata_or(eicu, "eICU-CRD"))

# eICU：医院随机截距（M1 与 M4）
glmm_or <- function(form, z) {
  z$hosp <- factor(z$hospitalid)
  z <- droplevels(z)
  # 去掉在该子集内无变异或与其他协变量完全共线的变量（否则 glmmPQL 奇异）
  X <- model.matrix(form, z)
  keep <- colnames(X)[!is.na(coef(lm.fit(X, z[[y]])))]
  drop_terms <- setdiff(attr(terms(form), "term.labels"),
                        attr(terms(form), "term.labels")[sapply(attr(terms(form), "term.labels"), function(t)
                          any(startsWith(keep, t)))])
  if (length(drop_terms)) form <- update(form, as.formula(paste(". ~ . -", paste(drop_terms, collapse = " - "))))
  m <- glmmPQL(form, random = ~ 1 | hosp, family = binomial, data = z, verbose = FALSE)
  tt <- summary(m)$tTable["presed_unavailableTRUE", ]
  c(or = exp(tt[["Value"]]), lo = exp(tt[["Value"]] - 1.96 * tt[["Std.Error"]]), hi = exp(tt[["Value"]] + 1.96 * tt[["Std.Error"]]), p = tt[["p-value"]])
}
ze <- eicu[eicu$brain_sofa2_a == 0, ]
g1 <- glmm_or(hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx, ze)
g4 <- glmm_or(hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1 + sed_hours_cat + nmb_d1 +
                propofol_d1 + benzo_d1 + dex_d1 + surgical + adm_source, ze)
core_or <- bind_rows(core_or,
  data.frame(cohort = "eICU-CRD", model = "M1 with hospital random intercept", n = nrow(ze), events = sum(ze[[y]]),
             or = g1[["or"]], lo = g1[["lo"]], hi = g1[["hi"]], p = g1[["p"]]),
  data.frame(cohort = "eICU-CRD", model = "M4 with hospital random intercept", n = nrow(ze), events = sum(ze[[y]]),
             or = g4[["or"]], lo = g4[["lo"]], hi = g4[["hi"]], p = g4[["p"]]))

# 0 分组死亡率（全部 / 纯 ICU）
mort0 <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(mimic_icu, "MIMIC-IV ICU only"), list(eicu, "eICU-CRD")), function(x) {
  z <- x[[1]][x[[1]]$brain_sofa2_a == 0, ]
  bind_rows(lapply(c(FALSE, TRUE), function(g) {
    yy <- z[[y]][z$presed_unavailable == g]; ci <- wilson_ci(sum(yy), length(yy))
    data.frame(cohort = x[[2]], group = ifelse(g, "Pre-sedation GCS unknown (scored 0 by rule)", "GCS-based score of 0"),
               n = length(yy), deaths = sum(yy), mort = mean(yy), lo = ci[["lo"]], hi = ci[["hi"]])
  }))
}))

# ---------------------------------------------------------------------
# R5 洗脱期敏感性分析
# ---------------------------------------------------------------------
washout <- function(d, w, cohort) {
  bind_rows(lapply(c(0, 60, 120), function(wm) {
    ww <- w[w$wmin == wm, c("stay_id", "gcs_pts_known", "motor_pts_unknown", "presed_unavailable")]
    names(ww)[-1] <- paste0(names(ww)[-1], "_w")
    z <- left_join(d, ww, by = "stay_id")
    z$gcs_pts_known_w[is.na(z$gcs_pts_known_w)] <- 0
    z$presed_unavailable_w <- z$presed_unavailable_w %in% TRUE
    z$brain_a_w <- pmax(z$gcs_pts_known_w, z$delirium_drug_d1)
    z$brain_e_w <- pmax(z$gcs_pts_known_w, ifelse(is.na(z$motor_pts_unknown_w), 0, z$motor_pts_unknown_w), z$delirium_drug_d1)
    z$tot_a_w <- z$sofa2_nonbrain + z$brain_a_w; z$tot_e_w <- z$sofa2_nonbrain + z$brain_e_w
    z0 <- z[z$brain_a_w == 0, ]
    m <- glm(hospital_expire_flag ~ presed_unavailable_w + age + sofa2_nonbrain + neuro_dx, family = binomial, data = z0)
    o <- fmt_or(m, "presed_unavailable_wTRUE")
    a <- auc_table(z, c("tot_a_w", "tot_e_w"), cohort, y)
    dl <- delong_pairs(z, list(c("tot_e_w", "tot_a_w")), cohort, y)
    data.frame(cohort = cohort, washout_min = wm, n_unknown_in_zero = sum(z0$presed_unavailable_w),
               mort_unknown = mean(z0[[y]][z0$presed_unavailable_w]), mort_known = mean(z0[[y]][!z0$presed_unavailable_w]),
               or = o[["or.Estimate"]], lo = o[["lo.Estimate"]], hi = o[["hi.Estimate"]],
               auc_A = a$auc[1], auc_E = a$auc[2], e_minus_a = dl$diff, e_minus_a_lo = dl$lo, e_minus_a_hi = dl$hi, p = format_p(dl$p))
  }))
}
wash <- bind_rows(washout(mimic, M$w, "MIMIC-IV"), washout(eicu, E$w, "eICU-CRD"))

# ---------------------------------------------------------------------
# R3 指示变量模型与固定赋分规则；R6 完全官方定义；R7 器官分解
# ---------------------------------------------------------------------
add_rules <- function(d) {
  for (k in 1:4) d[[paste0("tot_fix", k)]] <- d$sofa2_nonbrain + pmax(d$gcs_pts_known, k * d$U, d$delirium_drug_d1)
  d$tot_official_defs <- d$brain_sofa2_a + d$resp_sofa2 + d$cv_sofa2_singlemin + d$liver_sofa2 + d$kidney_sofa2_alluo + d$hemostasis_sofa2
  # SOFA-1 逐器官替换为 SOFA-2（脑部用官方规则 A）
  s1 <- c(brain = "cns_sofa1", resp = "s1_resp", cv = "s1_cv", liver = "s1_liver", kidney = "s1_renal", hemostasis = "s1_coag")
  s2 <- c(brain = "brain_sofa2_a", resp = "resp_sofa2", cv = "cv_sofa2", liver = "liver_sofa2", kidney = "kidney_sofa2", hemostasis = "hemostasis_sofa2")
  d$sofa1_sum <- rowSums(d[, s1])
  for (k in names(s1)) d[[paste0("swap_", k)]] <- d$sofa1_sum - d[[s1[[k]]]] + d[[s2[[k]]]]
  d
}
mimic <- add_rules(mimic); mimic_icu <- add_rules(mimic_icu); eicu <- add_rules(eicu)
fit_ind <- glm(hospital_expire_flag ~ sofa2_total_a + U, family = binomial, data = mimic)
fit_A   <- glm(hospital_expire_flag ~ sofa2_total_a, family = binomial, data = mimic)
fit_E   <- glm(hospital_expire_flag ~ sofa2_total_e, family = binomial, data = mimic)
for (nm in c("mimic", "mimic_icu", "eicu")) {
  z <- get(nm); z$p_ind <- predict(fit_ind, newdata = z, type = "response"); assign(nm, z)
}
ind_coef <- summary(fit_ind)$coefficients
say("\n== R3. Indicator model fitted in MIMIC-IV: logit(p) = a + b1*SOFA-2(official) + b2*U ==")
say(sprintf("b1 = %.3f per point; b2 (pre-sedation GCS unknown) = %.3f, OR %.2f (%.2f-%.2f); b2/b1 = %.2f SOFA-2 points",
            ind_coef[2, 1], ind_coef[3, 1], exp(ind_coef[3, 1]), exp(ind_coef[3, 1] - 1.96 * ind_coef[3, 2]),
            exp(ind_coef[3, 1] + 1.96 * ind_coef[3, 2]), ind_coef[3, 1] / ind_coef[2, 1]))

rule_scores <- c("sofa2_total_a", "p_ind", "tot_fix1", "tot_fix2", "tot_fix3", "tot_fix4", "sofa2_total_e", "sofa2_total_b", "tot_official_defs")
rule_lab <- c(sofa2_total_a = "Official rule A", p_ind = "A + indicator of unknown pre-sedation GCS (model)",
              tot_fix1 = "Unknown pre-sedation GCS = 1 point", tot_fix2 = "Unknown pre-sedation GCS = 2 points",
              tot_fix3 = "Unknown pre-sedation GCS = 3 points", tot_fix4 = "Unknown pre-sedation GCS = 4 points",
              sofa2_total_e = "Modified rule E (concurrent motor score)", sofa2_total_b = "Recorded GCS (B)",
              tot_official_defs = "Official rule A, official MAP and urine-output definitions")
rules <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(mimic_icu, "MIMIC-IV ICU only"), list(eicu, "eICU-CRD")), function(x) {
  a <- auc_table(x[[1]], rule_scores, x[[2]], y)
  dl <- delong_pairs(x[[1]], lapply(rule_scores[-1], function(s) c(s, "sofa2_total_a")), x[[2]], y)
  a$diff_vs_A <- c(NA, dl$diff); a$diff_lo <- c(NA, dl$lo); a$diff_hi <- c(NA, dl$hi); a$p_vs_A <- c(NA, format_p(dl$p))
  a$rule <- rule_lab[a$score]; a
}))
# IDI vs A（模型在 MIMIC 拟合）
idi_tab <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(eicu, "eICU-CRD")), function(x) {
  z <- x[[1]]; pA <- predict(fit_A, newdata = z, type = "response")
  one <- function(pn, lab) {
    est <- nri_idi_stat(pn, pA, z[[y]])[["idi"]]
    bt <- replicate(B_BOOT, { i <- sample.int(nrow(z), replace = TRUE); nri_idi_stat(pn[i], pA[i], z[[y]][i])[["idi"]] })
    data.frame(cohort = x[[2]], comparison = lab, idi = est, lo = quantile(bt, .025), hi = quantile(bt, .975))
  }
  bind_rows(one(z$p_ind, "Indicator model vs official A"),
            one(predict(fit_E, newdata = z, type = "response"), "Modified rule E vs official A"))
}))

decomp <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(eicu, "eICU-CRD")), function(x) {
  sc <- c("sofa1_sum", paste0("swap_", c("brain", "resp", "cv", "liver", "kidney", "hemostasis")), "sofa2_total_a")
  a <- auc_table(x[[1]], sc, x[[2]], y)
  dl <- delong_pairs(x[[1]], lapply(sc[-1], function(s) c(s, "sofa1_sum")), x[[2]], y)
  a$gain_vs_sofa1 <- c(NA, dl$diff); a$lo_gain <- c(NA, dl$lo); a$hi_gain <- c(NA, dl$hi)
  a$label <- c("SOFA-1", paste0("SOFA-1 with SOFA-2 ", c("brain", "respiratory", "cardiovascular", "liver", "kidney", "hemostasis"), " domain"),
               "SOFA-2 (official)")
  a
}))

# ---------------------------------------------------------------------
# R4 eICU 医院聚类 bootstrap（以医院为单位重抽样）
# ---------------------------------------------------------------------
cluster_boot <- function(d, B = B_BOOT) {
  hosp <- unique(d$hospitalid); idx <- split(seq_len(nrow(d)), d$hospitalid)
  stat <- function(ii) {
    z <- d[ii, ]
    a <- sapply(c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa1_sum"), function(s) delong_core(z[[y]], z[[s]])$auc)
    z0 <- z[z$brain_sofa2_a == 0, ]
    or <- tryCatch(exp(coef(glm(hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx, family = binomial,
                                data = z0))[["presed_unavailableTRUE"]]), error = function(e) NA)
    c(e_a = a[[2]] - a[[1]], b_a = a[[3]] - a[[1]], a_s1 = a[[1]] - a[[4]], or = or)
  }
  est <- stat(seq_len(nrow(d)))
  bt <- t(replicate(B, stat(unlist(idx[sample(as.character(hosp), length(hosp), replace = TRUE)], use.names = FALSE))))
  data.frame(quantity = c("AUROC difference E - A", "AUROC difference B - A", "AUROC difference A - SOFA-1", "Adjusted OR (M1), unknown pre-sedation GCS"),
             estimate = est, lo = apply(bt, 2, quantile, .025, na.rm = TRUE), hi = apply(bt, 2, quantile, .975, na.rm = TRUE),
             hospitals = length(hosp), resamples = B)
}
cboot <- cluster_boot(eicu)

# ---------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------
say("\n== R1. Mortality in the official brain-score-0 group ==");            show(mort0)
say("\n== R1/R2/R4. Adjusted OR for unknown pre-sedation GCS (official brain score 0) ==")
show(transform(core_or[, c("cohort", "model", "n", "events", "or", "lo", "hi", "p")], or = round(or, 2), lo = round(lo, 2), hi = round(hi, 2), p = format_p(p)))
say("\n== R5. Sedation wash-out sensitivity ==");                         show(transform(wash, or = round(or, 2), lo = round(lo, 2), hi = round(hi, 2)))
say("\n== R3/R6. Alternative handling rules: AUROC and difference vs official A ==")
show(rules[, c("cohort", "rule", "auc", "lo", "hi", "diff_vs_A", "diff_lo", "diff_hi", "p_vs_A")])
say("\n== R3. IDI vs official A ==");                                      show(idi_tab)
say("\n== R7. SOFA-1 to SOFA-2 domain-swap decomposition ==");             show(decomp[, c("cohort", "label", "auc", "lo", "hi", "gain_vs_sofa1", "lo_gain", "hi_gain")])
say("\n== R4. eICU-CRD hospital-cluster bootstrap ==");                     show(cboot)
write.csv(mort0, file.path(out, "r1_mortality_zero_group.csv"), row.names = FALSE)
write.csv(core_or, file.path(out, "r2_adjusted_or.csv"), row.names = FALSE)
write.csv(wash, file.path(out, "r5_washout.csv"), row.names = FALSE)
write.csv(rules, file.path(out, "r3_alternative_rules.csv"), row.names = FALSE)
write.csv(idi_tab, file.path(out, "r3_idi.csv"), row.names = FALSE)
write.csv(decomp, file.path(out, "r7_domain_decomposition.csv"), row.names = FALSE)
write.csv(cboot, file.path(out, "r4_cluster_bootstrap.csv"), row.names = FALSE)
write.csv(data.frame(term = rownames(ind_coef), ind_coef, row.names = NULL), file.path(out, "r3_indicator_model.csv"), row.names = FALSE)

# ---------------------------------------------------------------------
# R8 增量预测模型：未知镇静前 GCS 是否提供独立于通气 / 镇静的信息
#     在 MIMIC-IV 拟合，原样用于 eICU-CRD；同时报告官方脑部 0 分人群内部的 AUROC
# ---------------------------------------------------------------------
inc_forms <- list(
  "A: official SOFA-2"                                  = hospital_expire_flag ~ sofa2_total_a,
  "B: A + invasive ventilation"                         = hospital_expire_flag ~ sofa2_total_a + vent_d1,
  "C: A + unknown pre-sedation GCS"                     = hospital_expire_flag ~ sofa2_total_a + U,
  "D: A + ventilation + unknown pre-sedation GCS"       = hospital_expire_flag ~ sofa2_total_a + vent_d1 + U,
  "E: D + sedation characteristics"                     = hospital_expire_flag ~ sofa2_total_a + vent_d1 + U + sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1,
  "E0: E without unknown pre-sedation GCS"              = hospital_expire_flag ~ sofa2_total_a + vent_d1 + sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1)
inc_fits <- lapply(inc_forms, function(f) glm(f, family = binomial, data = mimic))
inc_perf <- bind_rows(lapply(names(inc_fits), function(nm) {
  bind_rows(lapply(list(list(mimic, "MIMIC-IV (apparent)"), list(eicu, "eICU-CRD (external)")), function(x) {
    z <- x[[1]]; p <- predict(inc_fits[[nm]], newdata = z, type = "response"); lp <- qlogis(p)
    a <- delong_core(z[[y]], p); se <- sqrt(a$cov[1, 1])
    z0 <- z$brain_sofa2_a == 0
    a0 <- delong_core(z[[y]][z0], p[z0])
    cs <- coef(glm(z[[y]] ~ lp, family = binomial)); ci <- coef(glm(z[[y]] ~ offset(lp), family = binomial))
    data.frame(model = nm, cohort = x[[2]], auc = a$auc, lo = a$auc - 1.96 * se, hi = a$auc + 1.96 * se,
               auc_brain0 = a0$auc, brier = mean((p - z[[y]])^2), cal_slope = cs[2], cal_intercept = ci[1])
  }))
}))
lrt <- function(f_big, f_small) {
  st <- 2 * (as.numeric(logLik(f_big)) - as.numeric(logLik(f_small)))
  pchisq(st, df = length(coef(f_big)) - length(coef(f_small)), lower.tail = FALSE)
}
u_or <- function(f) { co <- summary(f)$coefficients["U", ]; c(or = exp(co[1]), lo = exp(co[1] - 1.96 * co[2]), hi = exp(co[1] + 1.96 * co[2])) }
inc_u <- data.frame(
  comparison = c("C vs A (U alone)", "D vs B (U given ventilation)", "E vs E0 (U given ventilation and sedation)"),
  or_U = c(u_or(inc_fits[[3]])[["or.Estimate"]], u_or(inc_fits[[4]])[["or.Estimate"]], u_or(inc_fits[[5]])[["or.Estimate"]]),
  lo = c(u_or(inc_fits[[3]])[["lo.Estimate"]], u_or(inc_fits[[4]])[["lo.Estimate"]], u_or(inc_fits[[5]])[["lo.Estimate"]]),
  hi = c(u_or(inc_fits[[3]])[["hi.Estimate"]], u_or(inc_fits[[4]])[["hi.Estimate"]], u_or(inc_fits[[5]])[["hi.Estimate"]]),
  lrt_p = c(lrt(inc_fits[[3]], inc_fits[[1]]), lrt(inc_fits[[4]], inc_fits[[2]]), lrt(inc_fits[[5]], inc_fits[[6]])))
# eICU 中 D 相对 B、E 相对 E0 的 AUROC 差（DeLong）
inc_dl <- bind_rows(lapply(list(c(4, 2), c(5, 6)), function(ij) {
  pb <- predict(inc_fits[[ij[1]]], newdata = eicu, type = "response"); ps <- predict(inc_fits[[ij[2]]], newdata = eicu, type = "response")
  r <- delong_core(eicu[[y]], cbind(pb, ps)); d <- r$auc[1] - r$auc[2]; se <- sqrt(r$cov[1, 1] + r$cov[2, 2] - 2 * r$cov[1, 2])
  data.frame(cohort = "eICU-CRD (external)", comparison = paste(names(inc_fits)[ij[1]], "vs", names(inc_fits)[ij[2]]),
             diff = d, lo = d - 1.96 * se, hi = d + 1.96 * se, p = format_p(2 * pnorm(-abs(d / se))))
}))
say("\n== R8. Incremental models (fitted in MIMIC-IV) ==")
show(transform(inc_perf, auc = round(auc, 3), lo = round(lo, 3), hi = round(hi, 3), auc_brain0 = round(auc_brain0, 3),
               brier = round(brier, 4), cal_slope = round(cal_slope, 2), cal_intercept = round(cal_intercept, 2)))
show(transform(inc_u, or_U = round(or_U, 2), lo = round(lo, 2), hi = round(hi, 2), lrt_p = format_p(lrt_p)))
show(transform(inc_dl, diff = round(diff, 4), lo = round(lo, 4), hi = round(hi, 4)))
write.csv(inc_perf, file.path(out, "r8_incremental_models.csv"), row.names = FALSE)
write.csv(inc_u, file.path(out, "r8_incremental_U.csv"), row.names = FALSE)
write.csv(inc_dl, file.path(out, "r8_incremental_delong.csv"), row.names = FALSE)

# ---------------------------------------------------------------------
# R9 稀疏数据与共线性：Firth 惩罚 Logistic 回归（Jeffreys 先验）+ 方差膨胀因子
# ---------------------------------------------------------------------
firth <- function(form, data, maxit = 100, tol = 1e-8) {
  mf <- model.frame(form, data); X <- model.matrix(form, mf); yy <- model.response(mf)
  X <- X[, !is.na(coef(lm.fit(X, yy))), drop = FALSE]          # 去掉完全共线列
  b <- rep(0, ncol(X))
  for (it in seq_len(maxit)) {
    p <- plogis(drop(X %*% b)); w <- p * (1 - p)
    I <- crossprod(X * sqrt(w)); Ii <- solve(I)
    h <- rowSums((X * sqrt(w)) %*% Ii * (X * sqrt(w)))
    U <- crossprod(X, yy - p + h * (0.5 - p))
    step <- drop(Ii %*% U); b <- b + step
    if (max(abs(step)) < tol) break
  }
  p <- plogis(drop(X %*% b)); Ii <- solve(crossprod(X * sqrt(p * (1 - p))))
  names(b) <- colnames(X); list(coef = b, se = sqrt(diag(Ii)), X = X, iter = it)
}
vif_of <- function(X, term) {
  X <- X[, colnames(X) != "(Intercept)", drop = FALSE]
  v <- sapply(seq_len(ncol(X)), function(j) { r2 <- summary(lm(X[, j] ~ X[, -j]))$r.squared; 1 / (1 - r2) })
  names(v) <- colnames(X); c(vif_term = v[[term]], vif_max = max(v))
}
firth_tab <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(mimic_icu, "MIMIC-IV ICU only"), list(eicu, "eICU-CRD")), function(x) {
  z <- x[[1]][x[[1]]$brain_sofa2_a == 0, ]; z <- droplevels(z)
  fs <- list(
    M1 = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx,
    M2 = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1,
    M3 = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1 + sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1,
    M4 = hospital_expire_flag ~ presed_unavailable + age + sofa2_nonbrain + neuro_dx + vent_d1 + sed_hours_cat + nmb_d1 + propofol_d1 + benzo_d1 + dex_d1 + surgical + adm_source)
  bind_rows(lapply(names(fs), function(m) {
    f <- firth(fs[[m]], z); k <- "presed_unavailableTRUE"
    v <- vif_of(f$X, k)
    data.frame(cohort = x[[2]], model = m, or_firth = exp(f$coef[[k]]), lo = exp(f$coef[[k]] - 1.96 * f$se[[k]]),
               hi = exp(f$coef[[k]] + 1.96 * f$se[[k]]), vif_unknown = v[["vif_term"]], vif_max = v[["vif_max"]],
               n_known_sedated = sum(z$sedated_d1 & !z$presed_unavailable), deaths_known_sedated = sum(z[[y]][z$sedated_d1 & !z$presed_unavailable]))
  }))
}))
say("\n== R9. Firth penalized logistic regression and variance inflation factors ==")
show(transform(firth_tab, or_firth = round(or_firth, 2), lo = round(lo, 2), hi = round(hi, 2), vif_unknown = round(vif_unknown, 2), vif_max = round(vif_max, 2)))
write.csv(firth_tab, file.path(out, "r9_firth_vif.csv"), row.names = FALSE)

# ---------------------------------------------------------------------
# 核心结果图（新图 2）
#   AmsterdamUMCdb（28 天死亡）的结果由 R/umcdb.R 生成（output/umcdb/u3_*.csv），需先运行 umcdb.R
# ---------------------------------------------------------------------
lev <- c("MIMIC-IV", "MIMIC-IV ICU only", "eICU-CRD", "AmsterdamUMCdb")
g_unk <- "Pre-sedation GCS unknown (scored 0 by rule)"; g_gcs <- "GCS-based score of 0"
g_nog <- "Sedated, no GCS recorded on day 1 (scored 0 as missing)"
f_umc <- "output/umcdb/u3_zero_group_composition.csv"; f_umc_or <- "output/umcdb/u3_adjusted_or.csv"
has_umc <- file.exists(f_umc) && file.exists(f_umc_or)
mort0_fig <- mort0
if (has_umc) {
  gu <- read.csv(f_umc)
  gu <- gu[gu$cohort == "AmsterdamUMCdb (28-day)" & gu$group != "Not sedated, no GCS recorded", ]
  gu$group <- c("GCS-based score of 0" = g_gcs, "Pre-sedation GCS unknown" = g_unk,
                "Sedated, no GCS recorded on day 1" = g_nog)[gu$group]
  mort0_fig <- bind_rows(mort0, transmute(gu, cohort = "AmsterdamUMCdb", group, n, deaths, mort, lo, hi))
}
mort0_fig$group <- factor(mort0_fig$group, levels = c(g_gcs, g_unk, g_nog))

# 官方规则脑部 0 分组的构成（依据：观察到的 GCS / 镇静前未知 / 镇静中且第 1 天无 GCS / 未镇静且无 GCS）
comp_of <- function(d, cohort) {
  z <- d[d$brain_sofa2_a == 0, ]
  g <- ifelse(z$presed_unavailable, g_unk, ifelse(z$n_gcs == 0 & z$sed_hours_d1 > 0, g_nog,
              ifelse(z$n_gcs == 0, "Not sedated, no GCS recorded", g_gcs)))
  as.data.frame(table(group = g), responseName = "n") |> mutate(cohort = cohort, share = n / sum(n))
}
comp <- bind_rows(comp_of(mimic, "MIMIC-IV"), comp_of(mimic_icu, "MIMIC-IV ICU only"), comp_of(eicu, "eICU-CRD"))
if (has_umc) {
  U0 <- read.csv("data/umcdb_analysis.csv", stringsAsFactors = FALSE)
  U0 <- U0[lgl(U0$in_primary), ]; U0$presed_unavailable <- lgl(U0$presed_unavailable)
  comp <- bind_rows(comp, comp_of(U0, "AmsterdamUMCdb"))
}
write.csv(comp, file.path(out, "r1_zero_group_composition.csv"), row.names = FALSE)
say("\n== Composition of the official brain-score-0 group =="); show(comp)

pal_grp <- c("#0072B2", "#D55E00", "#E69F00"); names(pal_grp) <- c(g_gcs, g_unk, g_nog)
pA <- ggplot(mort0_fig, aes(factor(cohort, levels = lev), mort, fill = group)) +
  geom_col(position = position_dodge(0.8, preserve = "single"), width = 0.75) +
  geom_errorbar(aes(ymin = lo, ymax = hi), position = position_dodge(0.8, preserve = "single"), width = 0.2) +
  geom_text(aes(label = sprintf("%.1f%%\nn = %s", 100 * mort, format(n, big.mark = ",", trim = TRUE)), y = hi + 0.015),
            position = position_dodge(0.8, preserve = "single"), vjust = 0, size = 2.7, lineheight = 0.85) +
  scale_fill_manual(values = pal_grp, drop = TRUE) +
  scale_x_discrete(labels = c("MIMIC-IV" = "MIMIC-IV", "MIMIC-IV ICU only" = "MIMIC-IV\nICU only", "eICU-CRD" = "eICU-CRD",
                              "AmsterdamUMCdb" = "AmsterdamUMCdb\n(28-day)")) +
  scale_y_continuous(labels = function(x) paste0(x * 100, "%"), expand = expansion(mult = c(0, 0.18))) +
  labs(x = NULL, y = "Mortality (95% CI)", fill = "Official SOFA-2 brain score = 0") +
  guides(fill = guide_legend(nrow = 3, title.position = "top")) +
  theme_bw(base_size = 12) + theme(legend.position = "bottom")

comp$group <- factor(comp$group, levels = rev(c(g_gcs, g_unk, g_nog, "Not sedated, no GCS recorded")))
pC <- ggplot(comp, aes(share, factor(cohort, levels = rev(lev)), fill = group)) +
  geom_col(width = 0.7, colour = "white", linewidth = 0.2) +
  geom_text(aes(label = ifelse(share >= 0.06, sprintf("%.0f%%", 100 * share), "")), position = position_stack(vjust = 0.5),
            size = 3.2, colour = "white") +
  scale_fill_manual(values = c(pal_grp, "Not sedated, no GCS recorded" = "grey60"), breaks = c(g_gcs, g_unk, g_nog, "Not sedated, no GCS recorded")) +
  scale_x_continuous(labels = function(x) paste0(x * 100, "%"), expand = c(0, 0)) +
  labs(x = "Share of patients with an official brain score of 0", y = NULL, fill = NULL) +
  guides(fill = guide_legend(nrow = 2)) +
  theme_bw(base_size = 12) + theme(legend.position = "bottom")

fp <- bind_rows(
  core_or %>% transmute(cohort, analysis = model, or, lo, hi),
  wash %>% filter(washout_min != 60) %>% transmute(cohort, analysis = paste0("M1, sedation wash-out ", washout_min, " min"), or, lo, hi))
if (has_umc) {
  # AmsterdamUMCdb：仅 17 名患者以观察到的 GCS 得 0 分，用 Firth 惩罚回归；比较对象为“GCS 记录的 0 分”
  uo <- read.csv(f_umc_or)
  uo <- uo[uo$cohort == "AmsterdamUMCdb (28-day)" & uo$definition == "Unknown pre-sedation GCS vs GCS-based score of 0", ]
  fp <- bind_rows(fp, transmute(uo, cohort = "AmsterdamUMCdb",
                                analysis = ifelse(model == "M1", "M1: age, non-brain SOFA-2, diagnosis", "M2: M1 + invasive ventilation"),
                                or = or_firth, lo = lo_firth, hi = hi_firth))
}
fp <- fp[!is.na(fp$or), ]
fp$analysis <- sub("^M1: age, non-brain SOFA-2, diagnosis$", "M1: age, non-brain SOFA-2, diagnosis (primary)", fp$analysis)
ord <- c("M1: age, non-brain SOFA-2, diagnosis (primary)", "M2: M1 + invasive ventilation", "M3: M2 + sedation hours, NMB, sedative type",
         "M4: M3 + surgical admission, admission source", "M5: M4 + Charlson index", "M1 with hospital random intercept",
         "M4 with hospital random intercept", "Restricted: Invasively ventilated on day 1", "Restricted: Sedated on day 1",
         "M1, sedation wash-out 0 min", "M1, sedation wash-out 120 min")
fp$analysis <- factor(fp$analysis, levels = rev(ord))
fp$cohort <- factor(fp$cohort, levels = lev)
pB <- ggplot(fp, aes(or, analysis, colour = cohort)) +
  geom_vline(xintercept = 1, linetype = 2, colour = "grey50") +
  geom_errorbar(aes(xmin = lo, xmax = hi), width = 0.3, orientation = "y", position = position_dodge(0.7)) +
  geom_point(size = 2.2, position = position_dodge(0.7)) +
  scale_x_log10(breaks = c(0.5, 1, 2, 5, 10, 20, 50)) +
  scale_colour_manual(values = c("MIMIC-IV" = "#0072B2", "MIMIC-IV ICU only" = "#56B4E9", "eICU-CRD" = "#D55E00",
                                 "AmsterdamUMCdb" = "#009E73"),
                      labels = c("MIMIC-IV" = "MIMIC-IV", "MIMIC-IV ICU only" = "MIMIC-IV ICU only", "eICU-CRD" = "eICU-CRD",
                                 "AmsterdamUMCdb" = "AmsterdamUMCdb (28-day; Firth)")) +
  labs(x = "Adjusted odds ratio for death (95% CI, log scale)", y = NULL, colour = NULL) +
  theme_bw(base_size = 12) + theme(legend.position = "bottom")
fig <- ((pA / pC) + plot_layout(heights = c(1.5, 1)) | pB) + plot_layout(widths = c(1.4, 1.2)) +
  plot_annotation(tag_levels = "A") &
  theme(plot.tag = element_text(face = "bold", size = 16))
save_fig(fig, "fig2_core_finding", width = 18.5, height = 10)
say("\nDone. Output: ", out, " and output/figures/fig2_core_finding")
