# =====================================================================
# SOFA-2 in neurocritical care: MIMIC-IV (development) + eICU-CRD (external validation)
# 统计分析主脚本
#
# 只依赖 base R + ggplot2 / dplyr / patchwork / boot（无需联网装包）
# DeLong 检验、校准、NRI/IDI、DCA 均在 R/functions.R 中用 base R 实现
#
# 运行（在 F:\claude\sofa2_neuro 目录下）：
#   & "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\analysis.R
# 输入：data/mimic_analysis.csv, data/eicu_analysis.csv（sql/export_analysis_data.sql 导出）
# 输出：output/tables/*.csv, output/figures/*.png|pdf, output/results_summary.txt
# =====================================================================

suppressPackageStartupMessages({
  library(dplyr)
  library(ggplot2)
  library(patchwork)
  library(boot)
})

set.seed(20261211)
B_BOOT <- 1000   # 自助法次数（NRI/IDI 置信区间）

get_script_dir <- function() {
  a <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(a)) dirname(normalizePath(sub("^--file=", "", a[1]))) else getwd()
}
root <- normalizePath(file.path(get_script_dir(), ".."))
setwd(root)
source(file.path("R", "functions.R"))

dir.create("output/tables",  recursive = TRUE, showWarnings = FALSE)
dir.create("output/figures", recursive = TRUE, showWarnings = FALSE)
log_file <- "output/results_summary.txt"
cat("", file = log_file)
say <- function(...) { txt <- paste0(...); cat(txt, "\n"); cat(txt, "\n", file = log_file, append = TRUE) }

# ---------------------------------------------------------------------
# 1. 读入与整理
# ---------------------------------------------------------------------
read_one <- function(f) {
  d <- read.csv(f, stringsAsFactors = FALSE, na.strings = c("", "NA"))
  lg <- c("in_primary", "is_stepdown", "hosp_infusion", "sedated_d1", "presed_unavailable",
          "intubated_gcs_d1", "uo_reliable", "miss_bilirubin", "miss_platelets", "miss_creatinine")
  for (v in intersect(lg, names(d))) d[[v]] <- d[[v]] %in% c("t", "true", "TRUE", TRUE)
  d
}
mimic_all <- read_one("data/mimic_analysis.csv")
eicu_all  <- read_one("data/eicu_analysis.csv")

mimic <- filter(mimic_all, in_primary)
eicu  <- filter(eicu_all,  in_primary, hosp_infusion)
say("MIMIC-IV primary cohort: n = ", nrow(mimic), ", deaths = ", sum(mimic$hospital_expire_flag))
say("eICU-CRD primary cohort: n = ", nrow(eicu),  ", deaths = ", sum(eicu$hospital_expire_flag),
    ", hospitals = ", length(unique(eicu$hospitalid)))

score_labels <- c(
  sofa2_total_a  = "SOFA-2 (official brain rule)",
  sofa2_total_b  = "SOFA-2 (recorded GCS)",
  sofa2_total_c  = "SOFA-2 (sedated/intubated = normal)",
  sofa2_total_d  = "SOFA-2 (post-sedation GCS)",
  sofa2_total_e  = "SOFA-2 (modified rule)",
  sofa2_nonbrain = "SOFA-2 without brain domain",
  sofa1_total    = "SOFA-1",
  sapsii         = "SAPS II",
  oasis          = "OASIS",
  apachescore    = "APACHE IV score"
)

# ---------------------------------------------------------------------
# 2. 表 1：基线特征
# ---------------------------------------------------------------------
t1 <- bind_rows(
  table_one(mimic, "MIMIC-IV"),
  table_one(eicu,  "eICU-CRD")
)
write.csv(t1, "output/tables/table1_baseline.csv", row.names = FALSE)
t1_out <- table_one_by_outcome(mimic, "MIMIC-IV") |> bind_rows(table_one_by_outcome(eicu, "eICU-CRD"))
write.csv(t1_out, "output/tables/table1b_by_outcome.csv", row.names = FALSE)

# ---------------------------------------------------------------------
# 3. 各分值死亡率（四种脑部算法；核心发现）
# ---------------------------------------------------------------------
mort_brain <- bind_rows(
  mortality_by_brain(mimic, "MIMIC-IV"),
  mortality_by_brain(eicu,  "eICU-CRD")
)
write.csv(mort_brain, "output/tables/table2_mortality_by_brain_score.csv", row.names = FALSE)

# 官方规则 0 分组的错误分级
mis <- bind_rows(misclass_table(mimic, "MIMIC-IV"), misclass_table(eicu, "eICU-CRD"))
write.csv(mis, "output/tables/table3_brain0_misclassification.csv", row.names = FALSE)
say("\n== Brain score 0 under the official rule: pre-sedation GCS unavailable vs available ==")
capture.output(print(mis, row.names = FALSE)) |> paste(collapse = "\n") |> say()

# 修正规则把这批“镇静前 GCS 未知”患者重新分到哪里：按算法 E 分值的死亡率
reassign <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(eicu, "eICU-CRD")), function(x) {
  z <- x[[1]][x[[1]]$presed_unavailable & x[[1]]$brain_sofa2_a == 0, ]
  do.call(rbind, lapply(sort(unique(z$brain_sofa2_e)), function(s) {
    y <- z$hospital_expire_flag[z$brain_sofa2_e == s]; ci <- wilson_ci(sum(y), length(y))
    data.frame(cohort = x[[2]], brain_score_modified = s, n = length(y), deaths = sum(y),
               mortality = round(mean(y), 3), lo = round(ci[["lo"]], 3), hi = round(ci[["hi"]], 3))
  }))
}))
write.csv(reassign, "output/tables/table3c_reassigned_by_modified_rule.csv", row.names = FALSE)
say("\n== Official-rule score-0 patients with unknown pre-sedation GCS, re-scored by the modified rule ==")
capture.output(print(reassign, row.names = FALSE)) |> paste(collapse = "\n") |> say()

# 校正分析：0 分组内，“镇静前 GCS 未知”与死亡的关联
adj <- bind_rows(misclass_adjusted(mimic, "MIMIC-IV"), misclass_adjusted(eicu, "eICU-CRD"))
write.csv(adj, "output/tables/table3b_brain0_adjusted_or.csv", row.names = FALSE)
say("\n== Adjusted OR (brain score 0, official rule): pre-sedation GCS unknown ==")
capture.output(print(adj, row.names = FALSE)) |> paste(collapse = "\n") |> say()

# ---------------------------------------------------------------------
# 4. 区分度：AUROC（DeLong 95% CI）+ 两两 DeLong 比较
# ---------------------------------------------------------------------
sc_mimic <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa2_total_d",
              "sofa2_nonbrain", "sofa1_total", "sapsii", "oasis")
sc_eicu  <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa2_total_d",
              "sofa2_nonbrain", "sofa1_total", "apachescore")

auc_tab <- bind_rows(
  auc_table(mimic, sc_mimic, "MIMIC-IV", "hospital_expire_flag"),
  auc_table(eicu,  sc_eicu,  "eICU-CRD", "hospital_expire_flag"),
  auc_table(filter(mimic, !is.na(death_90d)), sc_mimic, "MIMIC-IV (90-day mortality)", "death_90d")
)
auc_tab$score_label <- score_labels[auc_tab$score]
write.csv(auc_tab, "output/tables/table4_auroc.csv", row.names = FALSE)
say("\n== AUROC (DeLong 95% CI) ==")
capture.output(print(auc_tab[, c("cohort", "score_label", "n", "auc", "lo", "hi")], row.names = FALSE)) |>
  paste(collapse = "\n") |> say()

pairs_mimic <- list(c("sofa2_total_e", "sofa2_total_a"), c("sofa2_total_e", "sofa2_total_b"),
                    c("sofa2_total_e", "sofa1_total"), c("sofa2_total_a", "sofa1_total"), c("sofa2_total_b", "sofa2_total_a"),
                    c("sofa2_total_a", "sofa2_total_c"), c("sofa2_total_d", "sofa2_total_a"),
                    c("sofa2_total_a", "sofa2_nonbrain"), c("sofa2_total_a", "sapsii"))
pairs_eicu  <- list(c("sofa2_total_e", "sofa2_total_a"), c("sofa2_total_e", "sofa2_total_b"),
                    c("sofa2_total_e", "apachescore"), c("sofa2_total_e", "sofa1_total"),
                    c("sofa2_total_a", "sofa1_total"), c("sofa2_total_b", "sofa2_total_a"), c("sofa2_total_a", "sofa2_total_c"),
                    c("sofa2_total_d", "sofa2_total_a"), c("sofa2_total_a", "sofa2_nonbrain"),
                    c("sofa2_total_a", "apachescore"))
cmp_tab <- bind_rows(
  delong_pairs(mimic, pairs_mimic, "MIMIC-IV"),
  delong_pairs(eicu,  pairs_eicu,  "eICU-CRD")
)
cmp_tab$score1_label <- score_labels[cmp_tab$score1]
cmp_tab$score2_label <- score_labels[cmp_tab$score2]
cmp_tab$p_fmt <- format_p(cmp_tab$p)
write.csv(cmp_tab, "output/tables/table5_delong_comparisons.csv", row.names = FALSE)
say("\n== Paired DeLong comparisons (difference = score1 - score2) ==")
capture.output(print(cmp_tab[, c("cohort", "score1_label", "score2_label", "n", "diff", "lo", "hi", "p_fmt")], row.names = FALSE)) |>
  paste(collapse = "\n") |> say()

# 全图统一配色（色盲友好的 Okabe-Ito 色板）：同一评分在各面板颜色一致
pal_score <- c("SOFA-2 (official brain rule)"        = "#0072B2",
               "SOFA-2 (modified rule)"              = "#009E73",
               "SOFA-2 (recorded GCS)"               = "#E69F00",
               "SOFA-2 (sedated/intubated = normal)" = "#CC79A7",
               "SOFA-2 (post-sedation GCS)"          = "#56B4E9",
               "SOFA-1"                              = "#000000",
               "Treat all"                           = "grey55",
               "Treat none"                          = "grey80")
pal_algo <- c("A: official (pre-sedation GCS; unknown = 0)"       = "#0072B2",
              "B: recorded GCS"                                   = "#E69F00",
              "C: sedated/intubated = normal"                     = "#CC79A7",
              "D: post-sedation GCS if pre-sedation unknown"      = "#56B4E9",
              "E: modified (motor score if pre-sedation unknown)" = "#009E73")
scale_score <- function(present) scale_colour_manual(values = pal_score, breaks = intersect(names(pal_score), present))

# ROC 曲线
roc_df <- bind_rows(
  roc_points(mimic, c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa1_total"), "MIMIC-IV"),
  roc_points(eicu,  c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa1_total"), "eICU-CRD")
)
roc_df$score_label <- score_labels[roc_df$score]
p_roc <- ggplot(roc_df, aes(fpr, tpr, colour = score_label)) +
  geom_abline(linetype = 2, colour = "grey70") +
  geom_step(linewidth = 0.7) +
  facet_wrap(~factor(cohort, levels = c("MIMIC-IV", "eICU-CRD"))) +
  scale_score(unique(roc_df$score_label)) +
  labs(x = "1 - Specificity", y = "Sensitivity", colour = NULL) +
  theme_bw(base_size = 11) + theme(legend.position = "bottom") +
  guides(colour = guide_legend(nrow = 2))

# 各算法下脑部分值的死亡率图（图 3A）
p_mort <- ggplot(mort_brain, aes(factor(score), mort, fill = algorithm)) +
  geom_col(position = position_dodge(0.8), width = 0.75) +
  geom_errorbar(aes(ymin = lo, ymax = hi), position = position_dodge(0.8), width = 0.25, linewidth = 0.3) +
  facet_wrap(~factor(cohort, levels = c("MIMIC-IV", "eICU-CRD"))) +
  scale_y_continuous(labels = function(x) paste0(x * 100, "%")) +
  scale_fill_manual(values = pal_algo) +
  labs(x = "SOFA-2 brain score (day 1)", y = "In-hospital mortality (95% CI)", fill = "Brain-score rule") +
  theme_bw(base_size = 11) + theme(legend.position = "bottom") +
  guides(fill = guide_legend(nrow = 2))

# ---------------------------------------------------------------------
# 5. 校准：在 MIMIC 拟合 logit(死亡) ~ 评分，外推到 eICU
# ---------------------------------------------------------------------
cal_scores <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c", "sofa2_total_d")
fits <- lapply(setNames(cal_scores, cal_scores), function(s)
  glm(reformulate(s, "hospital_expire_flag"), family = binomial, data = mimic))
cal_tab <- bind_rows(lapply(cal_scores, function(s) bind_rows(
  calibration_stats(fits[[s]], mimic, s, "MIMIC-IV (apparent)"),
  calibration_stats(fits[[s]], eicu,  s, "eICU-CRD (external)")
)))
cal_tab$score_label <- score_labels[cal_tab$score]
write.csv(cal_tab, "output/tables/table6_calibration.csv", row.names = FALSE)
say("\n== Calibration (model fitted in MIMIC-IV) ==")
capture.output(print(cal_tab[, c("cohort", "score_label", "cal_intercept", "cal_slope", "brier", "o_e")], row.names = FALSE)) |>
  paste(collapse = "\n") |> say()

cal_df <- bind_rows(lapply(cal_scores[1:3], function(s) calibration_points(fits[[s]], eicu, s, "eICU-CRD (external)")))
cal_df$score_label <- score_labels[cal_df$score]
p_cal <- ggplot(cal_df, aes(pred, obs, colour = score_label)) +
  geom_abline(linetype = 2, colour = "grey60") +
  geom_point(aes(size = n), alpha = 0.8) +
  geom_line(alpha = 0.6) +
  geom_errorbar(aes(ymin = lo, ymax = hi), width = 0.005, alpha = 0.5) +
  coord_equal(xlim = c(0, 0.7), ylim = c(0, 0.7)) +
  scale_score(unique(cal_df$score_label)) +
  guides(size = "none") +
  labs(x = "Predicted mortality (model from MIMIC-IV)", y = "Observed mortality in eICU-CRD", colour = NULL) +
  theme_bw(base_size = 11) +
  theme(legend.position = "inside", legend.position.inside = c(0.02, 0.98), legend.justification = c(0, 1),
        legend.background = element_rect(fill = scales::alpha("white", 0.85), colour = NA))

# ---------------------------------------------------------------------
# 6. 重新分类：连续 NRI 与 IDI（自助法 95% CI）
# ---------------------------------------------------------------------
fit_sofa1 <- glm(hospital_expire_flag ~ sofa1_total, family = binomial, data = mimic)
nri_tab <- bind_rows(
  nri_idi_boot(fits$sofa2_total_e, fits$sofa2_total_a, mimic, "SOFA-2 modified rule vs official rule", "MIMIC-IV", B_BOOT),
  nri_idi_boot(fits$sofa2_total_e, fits$sofa2_total_a, eicu,  "SOFA-2 modified rule vs official rule", "eICU-CRD", B_BOOT),
  nri_idi_boot(fits$sofa2_total_a, fit_sofa1, mimic, "SOFA-2 (official) vs SOFA-1", "MIMIC-IV", B_BOOT),
  nri_idi_boot(fits$sofa2_total_a, fit_sofa1, eicu,  "SOFA-2 (official) vs SOFA-1", "eICU-CRD", B_BOOT),
  nri_idi_boot(fits$sofa2_total_b, fits$sofa2_total_a, mimic, "SOFA-2 recorded GCS vs official rule", "MIMIC-IV", B_BOOT),
  nri_idi_boot(fits$sofa2_total_b, fits$sofa2_total_a, eicu,  "SOFA-2 recorded GCS vs official rule", "eICU-CRD", B_BOOT),
  nri_idi_boot(fits$sofa2_total_a, fits$sofa2_total_c, mimic, "SOFA-2 official vs sedated/intubated = normal", "MIMIC-IV", B_BOOT),
  nri_idi_boot(fits$sofa2_total_a, fits$sofa2_total_c, eicu,  "SOFA-2 official vs sedated/intubated = normal", "eICU-CRD", B_BOOT)
)
write.csv(nri_tab, "output/tables/table7_nri_idi.csv", row.names = FALSE)
say("\n== Continuous NRI and IDI (new vs reference; bootstrap 95% CI) ==")
capture.output(print(nri_tab, row.names = FALSE)) |> paste(collapse = "\n") |> say()

# ---------------------------------------------------------------------
# 7. 决策曲线
# ---------------------------------------------------------------------
dca_df <- bind_rows(
  dca_curve(mimic, list("SOFA-2 (official brain rule)" = fits$sofa2_total_a,
                        "SOFA-2 (modified rule)"       = fits$sofa2_total_e,
                        "SOFA-2 (recorded GCS)"        = fits$sofa2_total_b,
                        "SOFA-1"                       = fit_sofa1), "MIMIC-IV"),
  dca_curve(eicu,  list("SOFA-1"                       = fit_sofa1,
                        "SOFA-2 (official brain rule)" = fits$sofa2_total_a,
                        "SOFA-2 (modified rule)"       = fits$sofa2_total_e,
                        "SOFA-2 (recorded GCS)"        = fits$sofa2_total_b), "eICU-CRD")
)
write.csv(dca_df, "output/tables/table8_dca.csv", row.names = FALSE)
p_dca <- ggplot(dca_df, aes(threshold, net_benefit, colour = model)) +
  geom_line(linewidth = 0.7) +
  facet_wrap(~factor(cohort, levels = c("MIMIC-IV", "eICU-CRD"))) +
  coord_cartesian(ylim = c(-0.02, max(dca_df$net_benefit, na.rm = TRUE) + 0.01), xlim = c(0, 0.6)) +
  scale_score(unique(dca_df$model)) +
  labs(x = "Threshold probability", y = "Net benefit", colour = NULL) +
  theme_bw(base_size = 11) + theme(legend.position = "bottom") +
  guides(colour = guide_legend(nrow = 2))

# 图 3：多面板合并图（A 各分值死亡率；B ROC；C eICU 外部校准；D 决策曲线）
fig2 <- (p_mort / p_roc / ((p_cal | p_dca) + plot_layout(widths = c(1, 2)))) +
  plot_layout(heights = c(1, 1.15, 1.25)) +
  plot_annotation(tag_levels = "A") &
  theme(plot.tag = element_text(face = "bold", size = 18),
        text = element_text(size = 13), legend.text = element_text(size = 11))
save_fig(fig2, "fig3_discrimination_calibration", width = 14, height = 18)

# ---------------------------------------------------------------------
# 8. 亚组分析：官方规则 vs 原始 GCS 的 AUROC 差值
# ---------------------------------------------------------------------
sub_tab <- bind_rows(
  subgroup_auc(mimic, "MIMIC-IV", "sofa2_total_e", "sofa2_total_a", "Modified rule minus official rule"),
  subgroup_auc(eicu,  "eICU-CRD", "sofa2_total_e", "sofa2_total_a", "Modified rule minus official rule"),
  subgroup_auc(mimic, "MIMIC-IV", "sofa2_total_b", "sofa2_total_a", "Recorded GCS minus official rule"),
  subgroup_auc(eicu,  "eICU-CRD", "sofa2_total_b", "sofa2_total_a", "Recorded GCS minus official rule"))
write.csv(sub_tab, "output/tables/table9_subgroups.csv", row.names = FALSE)
p_forest <- forest_plot(sub_tab)
save_fig(p_forest, "fig4_subgroups", width = 10, height = 11)

# ---------------------------------------------------------------------
# 9. 敏感性分析
# ---------------------------------------------------------------------
sens_sets <- list(
  "MIMIC-IV primary"                         = list(d = mimic, y = "hospital_expire_flag"),
  "MIMIC-IV excluding step-down units"       = list(d = filter(mimic, !is_stepdown), y = "hospital_expire_flag"),
  "MIMIC-IV neuro dx in top-3 diagnoses"     = list(d = mimic_all, y = "hospital_expire_flag"),
  "MIMIC-IV 90-day mortality"                = list(d = filter(mimic, !is.na(death_90d)), y = "death_90d"),
  "MIMIC-IV complete labs (Cr, platelets, bilirubin)" = list(d = filter(mimic, !miss_creatinine, !miss_platelets, !miss_bilirubin), y = "hospital_expire_flag"),
  "eICU-CRD primary"                         = list(d = eicu, y = "hospital_expire_flag"),
  "eICU-CRD complete labs (Cr, platelets, bilirubin)" = list(d = filter(eicu, !miss_creatinine, !miss_platelets, !miss_bilirubin), y = "hospital_expire_flag"),
  "eICU-CRD measured oxygenation (PaO2 or SpO2/FiO2)" = list(d = filter(eicu, resp_source != "missing"), y = "hospital_expire_flag"),
  "eICU-CRD all hospitals"                   = list(d = filter(eicu_all, in_primary), y = "hospital_expire_flag"),
  "eICU-CRD including subdural hematoma"     = list(d = filter(eicu_all, hosp_infusion), y = "hospital_expire_flag")
)
sens_scores <- c("sofa2_total_a", "sofa2_total_e", "sofa2_total_b", "sofa2_total_c",
                 "sofa2_total_a_singlemap", "sofa2_total_a_alluo")
sens_tab <- bind_rows(lapply(names(sens_sets), function(nm) {
  s <- sens_sets[[nm]]
  out <- auc_table(s$d, sens_scores, nm, s$y)
  dl <- delong_pairs(s$d, list(c("sofa2_total_e", "sofa2_total_a"), c("sofa2_total_b", "sofa2_total_a")), nm, s$y)
  out$e_minus_a <- sprintf("%.3f (%.3f to %.3f), p=%s", dl$diff[1], dl$lo[1], dl$hi[1], format_p(dl$p[1]))
  out$b_minus_a <- sprintf("%.3f (%.3f to %.3f), p=%s", dl$diff[2], dl$lo[2], dl$hi[2], format_p(dl$p[2]))
  out
}))
sens_tab$score_label <- c(score_labels,
  sofa2_total_a_singlemap = "SOFA-2 official, single-min MAP",
  sofa2_total_a_alluo     = "SOFA-2 official, urine output for all")[sens_tab$score]
write.csv(sens_tab, "output/tables/table10_sensitivity.csv", row.names = FALSE)
say("\n== Sensitivity analyses (AUROC) ==")
capture.output(print(sens_tab[, c("cohort", "score_label", "n", "auc", "lo", "hi")], row.names = FALSE)) |>
  paste(collapse = "\n") |> say()

say("\nDone. Tables: output/tables/  Figures: output/figures/")
