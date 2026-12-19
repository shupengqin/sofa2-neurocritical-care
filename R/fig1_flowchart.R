# =====================================================================
# 图 1：三个队列的入组筛选流程图（MIMIC-IV 推导队列 / eICU-CRD、AmsterdamUMCdb 外部验证队列）
# 输入：data/{mimic,eicu,umcdb}_flowchart.csv, data/*_analysis.csv（诊断构成）
# 输出：output/figures/fig1_flowchart.{png,pdf,tif}（TIFF 600 dpi，LZW 压缩）
# 运行：& "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\fig1_flowchart.R
# =====================================================================
suppressPackageStartupMessages(library(grid))

get_script_dir <- function() {
  a <- grep("^--file=", commandArgs(FALSE), value = TRUE)
  if (length(a)) dirname(normalizePath(sub("^--file=", "", a[1]))) else getwd()
}
setwd(normalizePath(file.path(get_script_dir(), "..")))
dir.create("output/figures", recursive = TRUE, showWarnings = FALSE)

fm <- read.csv("data/mimic_flowchart.csv")
fe <- read.csv("data/eicu_flowchart.csv")
nm <- function(tab, k) tab$n[tab$step == k]
lgl <- function(x) x %in% c("t", "true", "TRUE", TRUE)
dm <- read.csv("data/mimic_analysis.csv"); dm <- dm[lgl(dm$in_primary), ]
de <- read.csv("data/eicu_analysis.csv");  de <- de[lgl(de$in_primary) & lgl(de$hosp_infusion), ]
fu <- read.csv("data/umcdb_flowchart.csv")
du <- read.csv("data/umcdb_analysis.csv"); du <- du[lgl(du$in_primary), ]
stopifnot(nrow(dm) == nm(fm, 5), nrow(de) == nm(fe, 7), nrow(du) == nm(fu, 5))

f <- function(x) format(x, big.mark = ",", scientific = FALSE, trim = TRUE)
dx_line <- function(d) {
  t <- table(factor(d$neuro_dx, levels = c("AIS", "ICH", "SAH", "TBI")))
  sprintf("AIS %s  |  ICH %s  |  SAH %s  |  TBI %s", f(t[["AIS"]]), f(t[["ICH"]]), f(t[["SAH"]]), f(t[["TBI"]]))
}
hosp_all <- fe$hospitals[fe$step == 8]; hosp_inf <- fe$hospitals[fe$step == 7]

# ---- 每列的主框与排除框 ----
mimic <- list(
  title = "MIMIC-IV v3.1 (development cohort)",
  main = list(
    sprintf("ICU stays in MIMIC-IV\nn = %s", f(nm(fm, 1))),
    sprintf("ICU stays with a primary diagnosis of\nAIS, ICH, SAH or TBI\nn = %s", f(nm(fm, 2))),
    sprintf("Development cohort\nn = %s\n%s", f(nm(fm, 5)), dx_line(dm))),
  excl = list(
    sprintf("Excluded: primary diagnosis not AIS,\nICH, SAH or TBI (n = %s)", f(nm(fm, 1) - nm(fm, 2))),
    sprintf("Excluded (n = %s)\n- Age < 18 years: %s\n- Not first hospital / ICU stay: %s\n- ICU stay < 24 h: %s",
            f(nm(fm, 2) - nm(fm, 5)), f(nm(fm, 2) - nm(fm, 3)), f(nm(fm, 3) - nm(fm, 4)), f(nm(fm, 4) - nm(fm, 5)))))

eicu <- list(
  title = "eICU-CRD v2.0 (external validation cohort)",
  main = list(
    sprintf("ICU stays in eICU-CRD (208 hospitals)\nn = %s", f(nm(fe, 1))),
    sprintf("ICU stays with an APACHE admission\ndiagnosis of AIS, ICH, SAH or TBI\nn = %s", f(nm(fe, 2))),
    sprintf("Eligible ICU stays (%s hospitals)\nn = %s", hosp_all, f(nm(fe, 6))),
    sprintf("External validation cohort (%s hospitals)\nn = %s\n%s", hosp_inf, f(nm(fe, 7)), dx_line(de))),
  excl = list(
    sprintf("Excluded: admission diagnosis not AIS,\nICH, SAH or TBI (n = %s)", f(nm(fe, 1) - nm(fe, 2))),
    sprintf("Excluded (n = %s)\n- Age < 18 years: %s\n- Not first hospital / ICU stay: %s\n- ICU stay < 24 h: %s\n- Hospital outcome unknown: %s",
            f(nm(fe, 2) - nm(fe, 6)), f(nm(fe, 2) - nm(fe, 3)), f(nm(fe, 3) - nm(fe, 4)),
            f(nm(fe, 4) - nm(fe, 5)), f(nm(fe, 5) - nm(fe, 6))),
    sprintf("Excluded: hospital without infusion\ncharting (n = %s; %s hospitals)", f(nm(fe, 6) - nm(fe, 7)), hosp_all - hosp_inf)))

umc <- list(
  title = "AmsterdamUMCdb v1.0.2 (external validation cohort)",
  main = list(
    sprintf("ICU / medium-care admissions in\nAmsterdamUMCdb (2003-2016)\nn = %s", f(nm(fu, 1))),
    sprintf("Admissions with an admission diagnosis\nof AIS, ICH, SAH or TBI\nn = %s", f(nm(fu, 3))),
    sprintf("External validation cohort\nn = %s\n%s", f(nm(fu, 5)), dx_line(du))),
  excl = list(
    sprintf("Excluded (n = %s)\n- No admission diagnosis recorded: %s\n- Diagnosis not AIS, ICH, SAH or TBI: %s",
            f(nm(fu, 1) - nm(fu, 3)), f(nm(fu, 1) - nm(fu, 2)), f(nm(fu, 2) - nm(fu, 3))),
    sprintf("Excluded (n = %s)\n- Not first ICU admission: %s\n- ICU stay < 24 h: %s",
            f(nm(fu, 3) - nm(fu, 5)), f(nm(fu, 3) - nm(fu, 4)), f(nm(fu, 4) - nm(fu, 5)))))

# ---- 绘图 ----
FS <- 8.5        # 字号
LH <- 0.037      # 每行高度（npc，按 9 英寸高）
box <- function(x, y, w, label, fill = "white", bold_first = FALSE, just_left = FALSE) {
  n <- length(strsplit(label, "\n")[[1]])
  h <- n * LH * 0.62 + 0.035
  grid.roundrect(x, y, w, h, r = unit(0.01, "snpc"), gp = gpar(fill = fill, col = "grey25", lwd = 0.9))
  if (just_left) {
    grid.text(label, x - w / 2 + 0.012, y, just = "left", gp = gpar(fontsize = FS, lineheight = 1.05))
  } else {
    grid.text(label, x, y, gp = gpar(fontsize = FS, lineheight = 1.05,
                                     fontface = if (bold_first) "plain" else "plain"))
  }
  h
}
arrow_v <- function(x, y0, y1) grid.lines(c(x, x), c(y0, y1), arrow = arrow(length = unit(1.6, "mm"), type = "closed"),
                                          gp = gpar(col = "grey25", fill = "grey25", lwd = 0.9))
arrow_h <- function(x0, x1, y) grid.lines(c(x0, x1), c(y, y), arrow = arrow(length = unit(1.6, "mm"), type = "closed"),
                                          gp = gpar(col = "grey25", fill = "grey25", lwd = 0.9))

SLOTS <- seq(0.83, 0.12, length.out = 4)   # 两列共用的纵向位置，最终队列框对齐在最下一格
draw_column <- function(col, x_main, x_excl, w_main, w_excl, y_top, slots) {
  grid.text(col$title, x_main + (x_excl - x_main) / 2 + 0.02, y_top + 0.045,
            gp = gpar(fontsize = FS + 1.5, fontface = "bold"))
  nmain <- length(col$main)
  ys <- SLOTS[slots]
  hs <- numeric(nmain)
  for (i in seq_len(nmain)) {
    fill <- if (i == nmain) "#E8F0F8" else "white"
    hs[i] <- box(x_main, ys[i], w_main, col$main[[i]], fill = fill)
  }
  for (i in seq_len(nmain - 1)) {
    y0 <- ys[i] - hs[i] / 2; y1 <- ys[i + 1] + hs[i + 1] / 2
    arrow_v(x_main, y0, y1)
    ym <- (y0 + y1) / 2
    box(x_excl, ym, w_excl, col$excl[[i]], fill = "#F7F7F7", just_left = TRUE)
    arrow_h(x_main, x_excl - w_excl / 2, ym)
  }
}

draw_all <- function() {
  grid.newpage()
  pushViewport(viewport(x = 1 / 6, width = 1 / 3))
  draw_column(mimic, x_main = 0.27, x_excl = 0.765, w_main = 0.46, w_excl = 0.42, y_top = 0.90, slots = c(1, 2, 4))
  popViewport()
  pushViewport(viewport(x = 0.5, width = 1 / 3))
  draw_column(eicu,  x_main = 0.27, x_excl = 0.765, w_main = 0.46, w_excl = 0.42, y_top = 0.90, slots = 1:4)
  popViewport()
  pushViewport(viewport(x = 5 / 6, width = 1 / 3))
  draw_column(umc,   x_main = 0.27, x_excl = 0.765, w_main = 0.46, w_excl = 0.42, y_top = 0.90, slots = c(1, 2, 4))
  popViewport()
  grid.text("AIS, acute ischemic stroke; ICH, intracerebral hemorrhage; SAH, subarachnoid hemorrhage; TBI, traumatic brain injury.",
            0.5, 0.025, gp = gpar(fontsize = FS - 0.5, col = "grey30"))
}

W <- 19.5; H <- 9
png("output/figures/fig1_flowchart.png", width = W, height = H, units = "in", res = 300); draw_all(); invisible(dev.off())
pdf("output/figures/fig1_flowchart.pdf", width = W, height = H); draw_all(); invisible(dev.off())
tiff("output/figures/fig1_flowchart.tif", width = W, height = H, units = "in", res = 600, compression = "lzw"); draw_all(); invisible(dev.off())
cat("Figure 1 written: output/figures/fig1_flowchart.{png,pdf,tif}\n")
