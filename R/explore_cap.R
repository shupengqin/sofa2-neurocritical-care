# =====================================================================
# 探索性分析：镇静中运动评分设上限（算法 F_k）
#
# 规则：同官方规则（A），但“镇静中且镇静前 GCS 未知”的评估，用当次运动评分计分并封顶为 k：
#   脑部 F_k = max(gcs_pts_known, min(motor_pts_unknown, k), 谵妄用药)
#   k = 0 即官方规则 A；k = 4 即修正规则 E
#
# 预先设定（看结果之前）：
#   1. 只在 MIMIC-IV 里选 k，候选 k = 0, 1, 2, 3, 4
#   2. 选择标准：SOFA-2 总分预测院内死亡的 AUROC 最大；并列时取较小的 k
#   3. 自助法 1000 次：选择稳定性（各 k 被选中的频率）+ Harrell 乐观度校正
#   4. 选定的 k 在 eICU-CRD 中独立检验（与 A、E、B 比较：AUROC、校准、IDI）
#   eICU 中各 k 的结果只作描述，不用于选择
#
# 运行：& "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\explore_cap.R
# 输出：output/explore_cap/
# =====================================================================

suppressPackageStartupMessages({ library(dplyr); library(ggplot2) })
set.seed(20261212)
B_BOOT <- 1000
K_GRID <- 0:4

get_script_dir <- function() {
  a <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(a)) dirname(normalizePath(sub("^--file=", "", a[1]))) else getwd()
}
setwd(normalizePath(file.path(get_script_dir(), "..")))
source(file.path("R", "functions.R"))

out_dir <- "output/explore_cap"
dir.create(out_dir, recursive = TRUE, showWarnings = FALSE)
log_file <- file.path(out_dir, "summary.txt"); cat("", file = log_file)
say <- function(...) { txt <- paste0(...); cat(txt, "\n"); cat(txt, "\n", file = log_file, append = TRUE) }
show <- function(x) say(paste(capture.output(print(x, row.names = FALSE)), collapse = "\n"))

lgl <- function(x) x %in% c("t", "true", "TRUE", TRUE)
prep <- function(f) {
  d <- read.csv(f, stringsAsFactors = FALSE)
  for (v in c("in_primary", "hosp_infusion", "presed_unavailable", "sedated_d1", "intubated_gcs_d1")) d[[v]] <- lgl(d[[v]])
  d$motor_u <- ifelse(is.na(d$motor_pts_unknown), 0, d$motor_pts_unknown)
  for (k in K_GRID) {
    brain <- pmax(d$gcs_pts_known, pmin(d$motor_u, k), d$delirium_drug_d1)
    d[[paste0("brain_f", k)]] <- brain
    d[[paste0("total_f", k)]] <- d$sofa2_nonbrain + brain
  }
  stopifnot(all(d$total_f0 == d$sofa2_total_a), all(d$total_f4 == d$sofa2_total_e))
  d
}
mimic <- prep("data/mimic_analysis.csv") |> filter(in_primary)
eicu  <- prep("data/eicu_analysis.csv")  |> filter(in_primary, hosp_infusion)
y <- "hospital_expire_flag"
say("MIMIC-IV n = ", nrow(mimic), "; eICU-CRD n = ", nrow(eicu))
say("Check: F_0 reproduces official rule A and F_4 reproduces modified rule E in both cohorts (passed).")

auc_vec <- function(d, idx = seq_len(nrow(d))) {
  yy <- d[[y]][idx]
  sapply(K_GRID, function(k) delong_core(yy, d[[paste0("total_f", k)]][idx])$auc)
}
pick_k <- function(aucs) K_GRID[which(aucs == max(aucs))[1]]   # 并列取较小 k

# ---------------------------------------------------------------------
# 1. MIMIC：各 k 的 AUROC，选 k
# ---------------------------------------------------------------------
grid_tab <- function(d, cohort) {
  do.call(rbind, lapply(K_GRID, function(k) {
    s <- paste0("total_f", k)
    a <- auc_table(d, s, cohort, y)
    dl <- delong_pairs(d, list(c(s, "sofa2_total_a")), cohort, y)
    fit <- glm(reformulate(s, y), family = binomial, data = d)
    data.frame(cohort = cohort, k = k, auc = a$auc, lo = a$lo, hi = a$hi,
               diff_vs_A = dl$diff, diff_lo = dl$lo, diff_hi = dl$hi, p_vs_A = format_p(dl$p),
               loglik = round(as.numeric(logLik(fit)), 1))
  }))
}
g_m <- grid_tab(mimic, "MIMIC-IV")
k_star <- pick_k(auc_vec(mimic))
say("\n== Step 1. MIMIC-IV: AUROC of SOFA-2 total by cap k (selection cohort) ==")
show(g_m)
say("Selected cap (max AUROC, ties -> smaller k): k* = ", k_star)

# ---------------------------------------------------------------------
# 2. 自助法：选择稳定性 + 乐观度校正（k* 相对 A 的 AUROC 增益）
# ---------------------------------------------------------------------
orig_auc <- auc_vec(mimic)
gain_orig <- orig_auc - orig_auc[1]
boot_k <- integer(B_BOOT); optim <- numeric(B_BOOT)
for (b in seq_len(B_BOOT)) {
  i <- sample.int(nrow(mimic), replace = TRUE)
  ab <- auc_vec(mimic, i)
  kb <- pick_k(ab)
  boot_k[b] <- kb
  # Harrell：在自助样本上选出的 k_b，其增益在自助样本上的值 − 在原样本上的值
  optim[b] <- (ab[kb + 1] - ab[1]) - gain_orig[kb + 1]
}
stab <- data.frame(k = K_GRID, times_selected = sapply(K_GRID, function(k) sum(boot_k == k)),
                   pct = round(100 * sapply(K_GRID, function(k) mean(boot_k == k)), 1))
say("\n== Step 2. Bootstrap selection stability in MIMIC-IV (", B_BOOT, " resamples) ==")
show(stab)
opt_corr <- gain_orig[k_star + 1] - mean(optim)
say(sprintf("AUROC gain of k* over official rule: apparent %.4f, optimism %.4f, optimism-corrected %.4f",
            gain_orig[k_star + 1], mean(optim), opt_corr))

# ---------------------------------------------------------------------
# 3. eICU：独立检验 k*
# ---------------------------------------------------------------------
sk <- paste0("total_f", k_star)
say("\n== Step 3. eICU-CRD: independent test of k* = ", k_star, " ==")
auc_e <- auc_table(eicu, c("sofa2_total_a", sk, "sofa2_total_e", "sofa2_total_b"), "eICU-CRD", y)
show(auc_e)
cmp_e <- delong_pairs(eicu, list(c(sk, "sofa2_total_a"), c(sk, "sofa2_total_e"), c("sofa2_total_b", sk)), "eICU-CRD", y)
cmp_e$p <- format_p(cmp_e$p)
show(cmp_e)

fits <- lapply(setNames(c("sofa2_total_a", sk, "sofa2_total_e"), c("A", "Fk", "E")),
               function(s) glm(reformulate(s, y), family = binomial, data = mimic))
cal <- bind_rows(lapply(names(fits), function(m) {
  s <- c(A = "sofa2_total_a", Fk = sk, E = "sofa2_total_e")[[m]]
  calibration_stats(fits[[m]], eicu, s, "eICU-CRD (external, model from MIMIC-IV)")
}))
say("\nCalibration in eICU-CRD:"); show(cal[, c("score", "cal_intercept", "cal_slope", "brier", "o_e")])

idi_ci <- function(fn, fo, d, B = B_BOOT) {
  pn <- predict(fn, newdata = d, type = "response"); po <- predict(fo, newdata = d, type = "response")
  yy <- d[[y]]
  est <- nri_idi_stat(pn, po, yy)[["idi"]]
  bt <- replicate(B, { i <- sample.int(length(yy), replace = TRUE); nri_idi_stat(pn[i], po[i], yy[i])[["idi"]] })
  sprintf("%.4f (%.4f to %.4f)", est, quantile(bt, .025), quantile(bt, .975))
}
idi_tab <- data.frame(
  comparison = c(paste0("F_", k_star, " vs A (official)"), paste0("F_", k_star, " vs E (uncapped)")),
  MIMIC_IV = c(idi_ci(fits$Fk, fits$A, mimic), idi_ci(fits$Fk, fits$E, mimic)),
  eICU_CRD = c(idi_ci(fits$Fk, fits$A, eicu),  idi_ci(fits$Fk, fits$E, eicu)))
say("\nIDI (bootstrap 95% CI):"); show(idi_tab)

# 重新分级的患者：官方规则 0 分、镇静前 GCS 未知者，按 F_k 的分值看死亡率
reassign <- bind_rows(lapply(list(list(mimic, "MIMIC-IV"), list(eicu, "eICU-CRD")), function(x) {
  z <- x[[1]][x[[1]]$presed_unavailable & x[[1]]$brain_sofa2_a == 0, ]
  b <- z[[paste0("brain_f", k_star)]]
  do.call(rbind, lapply(sort(unique(b)), function(s) {
    yy <- z[[y]][b == s]; ci <- wilson_ci(sum(yy), length(yy))
    data.frame(cohort = x[[2]], brain_score_capped = s, n = length(yy), deaths = sum(yy),
               mortality = round(mean(yy), 3), lo = round(ci[["lo"]], 3), hi = round(ci[["hi"]], 3))
  }))
}))
say("\nOfficial-rule score-0 patients with unknown pre-sedation GCS, re-scored with cap k*:"); show(reassign)

# eICU 各 k（仅描述）
g_e <- grid_tab(eicu, "eICU-CRD")
say("\n(Descriptive only, not used for selection) eICU-CRD AUROC by k:"); show(g_e)

# ---------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------
write.csv(rbind(g_m, g_e), file.path(out_dir, "auroc_by_cap.csv"), row.names = FALSE)
write.csv(stab, file.path(out_dir, "bootstrap_selection_stability.csv"), row.names = FALSE)
write.csv(auc_e, file.path(out_dir, "eicu_test_auroc.csv"), row.names = FALSE)
write.csv(cmp_e, file.path(out_dir, "eicu_test_delong.csv"), row.names = FALSE)
write.csv(cal, file.path(out_dir, "eicu_test_calibration.csv"), row.names = FALSE)
write.csv(idi_tab, file.path(out_dir, "idi.csv"), row.names = FALSE)
write.csv(reassign, file.path(out_dir, "reassigned_mortality.csv"), row.names = FALSE)

plot_df <- rbind(g_m, g_e)
plot_df$role <- ifelse(plot_df$cohort == "MIMIC-IV", "MIMIC-IV (selection)", "eICU-CRD (test)")
p <- ggplot(plot_df, aes(k, diff_vs_A)) +
  geom_hline(yintercept = 0, linetype = 2, colour = "grey50") +
  geom_errorbar(aes(ymin = diff_lo, ymax = diff_hi), width = 0.15) +
  geom_point(aes(colour = k == k_star), size = 2.5) +
  scale_colour_manual(values = c(`FALSE` = "grey30", `TRUE` = "#C0392B"), labels = c("other k", "selected k*")) +
  facet_wrap(~factor(role, levels = c("MIMIC-IV (selection)", "eICU-CRD (test)"))) +
  scale_x_continuous(breaks = K_GRID, labels = c("0\n(A)", "1", "2", "3", "4\n(E)")) +
  labs(x = "Cap on motor-based brain points when pre-sedation GCS is unknown",
       y = "AUROC difference vs official rule (95% CI)", colour = NULL) +
  theme_bw(base_size = 11) + theme(legend.position = "bottom")
ggsave(file.path(out_dir, "fig_cap_auroc.png"), p, width = 8, height = 4.5, dpi = 300)
ggsave(file.path(out_dir, "fig_cap_auroc.pdf"), p, width = 8, height = 4.5)
say("\nDone. Output: ", out_dir)
