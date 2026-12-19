# SOFA-2 in acute brain injury: MIMIC-IV development, eICU-CRD and AmsterdamUMCdb external validation

Code for: *Sedation handling in the SOFA-2 brain domain misclassifies critically ill patients with acute brain injury: a three-database validation study (MIMIC-IV, eICU-CRD and AmsterdamUMCdb).*

**No patient-level data are included.** MIMIC-IV v3.1 and eICU-CRD v2.0 are available to credentialed users through PhysioNet under their data-use agreements; AmsterdamUMCdb v1.0.2 is available through Amsterdam Medical Data Science under its end-user licence agreement.

| Path | Content |
|---|---|
| `sql/01–05_*.sql` | MIMIC-IV (PostgreSQL, requires mimic-code `mimiciv_derived` concepts): cohort, sedation/delirium, SOFA-2 brain domain (rules A–E), other organs and totals, checks |
| `sql/eicu/11–15_*.sql` | eICU-CRD equivalents and a SOFA-1 comparator |
| `sql/umcdb/00–05_*` | AmsterdamUMCdb: raw import (`00_load_raw.ps1`), cohort, stream-filtering and import of the 76-GB numeric table (`filter_numeric.py`, `02_load_numeric.ps1`), brain domain (rules A–E), other organs, SOFA-1 and covariates |
| `sql/export_analysis_data.sql` | Exports the analysis datasets (kept locally, not distributed) |
| `R/analysis.R`, `R/functions.R` | Main analysis: AUROC with DeLong tests, calibration, NRI/IDI, decision curves, subgroups, sensitivity analyses (base R + ggplot2/dplyr/patchwork/boot) |
| `R/revision.R` | Reviewer-requested analyses: ICU-only cohort, sequential confounder adjustment, indicator and fixed-point rules, hospital random intercept and cluster bootstrap, sedation wash-out, official-definition totals, SOFA-1→SOFA-2 domain decomposition (needs `sql/06_*`, `sql/eicu/16_*`) |
| `R/umcdb.R` | AmsterdamUMCdb external validation (28-day mortality): composition of the brain-score-0 group, Firth odds ratios, discrimination, calibration of MIMIC-IV models, sensitivity analyses |
| `R/explore_cap.R` | Exploratory analysis of a capped motor score (cap selected in MIMIC-IV, tested in eICU-CRD) |
| `run_all.ps1` | Runs the full pipeline (Windows PowerShell; edit the database connection and paths for your setup) |

SOFA-2 scoring follows Moreno et al., *JAMA Netw Open* 2025;8(10):e2545040 (Table 3, footnotes a–q). Detailed operational notes (in Chinese) follow below.

---

# SOFA-2 神经重症验证：MIMIC-IV 推导队列与 eICU 外部验证队列

数据库：本地 PostgreSQL（127.0.0.1:5442，库 `mimiciv31`），结果写入 schema `sofa2_neuro`，不改动原始 schema。
SQL 文件有中文注释，运行前把客户端编码设成 UTF8，否则会报 GBK 编码错误。

评分依据：Moreno et al. *JAMA Netw Open* 2025;8(10):e2545040，Table 3 及脚注 a–q
（与 Ranzani et al. *JAMA* 2025, PMID 41159833 为同一套评分）。

## 一键重跑（推荐）

```powershell
.\run_all.ps1
```

按顺序跑完两个库的全部 SQL（含 eICU 的 SOFA-1 对照 `sql\eicu\15_sofa1.sql`）、导出分析数据、R 主分析和探索性分析，约 5 分钟（实测 297 秒）。前提是本地 PostgreSQL 已启动。论文初稿在 `manuscript\manuscript_draft.md`，所有数字取自 `output\`。

## 运行顺序（MIMIC-IV 部分单独运行，约 4 分钟）

```powershell
$env:PGCLIENTENCODING = "UTF8"
$psql = "F:\MIMIC\PostgreSQL\bin\psql.exe"
$conn = "-w -h 127.0.0.1 -p 5442 -U postgres -d mimiciv31 -v ON_ERROR_STOP=1".Split(" ")
& $psql @conn -f sql\01_cohort.sql
& $psql @conn -f sql\02_sedation_delirium.sql
& $psql @conn -f sql\03_brain_score.sql
& $psql @conn -f sql\05_other_organs.sql
& $psql @conn -f sql\04_checks.sql
```

注意 04 要在 05 之后跑（第 7–9 项依赖 05 的输出）。

## 输出表

| 表 | 内容 |
|---|---|
| `cohort` | 每个 ICU stay 一行；`in_primary`（主诊断）/ `in_sens_seq3`（前 3 诊断）/ `is_stepdown`；结局 |
| `flowchart` | 纳入流程计数 |
| `sedation_raw` / `sedation_episode` | 持续镇静输注及合并后的镇静段 |
| `delirium_drug` / `psych_flag` | 抗精神病药给药记录（含 `long_acting`）；慢性精神病与入 ICU 前用药标记 |
| `gcs_obs` / `gcs_obs_v` | 逐次 GCS 及四种算法下的得分 |
| `brain_day1` | 第 1 天脑部评分 `brain_sofa2_a/b/c/d` |
| `resp_day1` / `cv_day1` / `kidney_day1` | 呼吸、心血管、肾评分及中间变量 |
| `sofa2_day1` | **分析用总表**：6 个器官、`sofa2_nonbrain`、`sofa2_total_a/b/c/d`、缺失标记、mimic-code SOFA-1 各项 |
| `win` / `ce_d1` / `bg_d1` / `o2_d1` / `vent_c` / `adv_resp` / `mech_support_d1` / `map_d1` / `map_summary_d1` / `uo_src_d1` | 中间抽取表（为提速建了索引） |

## 脑部评分的四种算法

| 算法 | 镇静中 | 插管（言语无法评估） | 用途 |
|---|---|---|---|
| A 官方 | 镇静前最后一次评估；未知计 0 分 | 运动评分（脚注 d） | 主分析 |
| B 原始 | 不处理，按记录 | 按记录总分（言语 = 1） | 对照 |
| C 假定正常 | 视为 GCS 15 | 视为 GCS 15 | 对照（mimic-code SOFA-1 做法） |
| D 镇静后 | A；未知时用停镇静后 72 h 内首次评估 | 运动评分 | 敏感性分析（用到第 1 天以后的信息） |

## 关键预设（写进方法学）

- 队列：成人；首次住院的首次 ICU；ICU ≥ 24 h；主诊断为 AIS / ICH / SAH / TBI。
- 镇静：丙泊酚、咪达唑仑、右美托咪定、劳拉西泮、氯胺酮、戊巴比妥、神经肌肉阻滞剂的持续输注；间隔 ≤1 h 合并；结束后 1 h 内仍算镇静。芬太尼不算镇静。
- 右美托咪定算镇静药，不算谵妄治疗药（官方脚注 e 只说“见 PADIS 指南”，需自行预设）。
- 谵妄用药：eMAR 实际给药的抗精神病药，短期和长期都算（脚注 e）。
- 呼吸：无 PaO2:FiO2 时用 SpO2:FiO2（SpO2 < 98%）；FiO2 依次取 4 h 内记录值 → 0.21 + 0.04 × 氧流量（上限 0.6）→ 未吸氧按 0.21。无高级呼吸支持者最高 2 分。
- 心血管：去甲肾上腺素 + 肾上腺素剂量相加；只计连续输注 ≥1 h 的药物；剂量未做盐/碱基换算；未纳入血管紧张素 II。
- 肾：RRT 或符合 RRT 指征计 4 分；无法识别“非肾性原因 RRT”。
- 第 1 天缺失一律计 0 分（脚注 b），缺失标记保留供多重插补。

- 心血管 1 分（MAP < 70 且无药）的 MAP 去伪差：
  - 有效读数：MAP 20–200 mmHg；同时有收缩压/舒张压时，要求 SBP > DBP 且脉压 ≥ 10 mmHg（排除动脉波形阻尼、冲洗等伪差）。
  - 主分析（`cv_sofa2`）：第 1 天内连续 ≥ 2 次有效读数 < 70，且两次间隔 ≤ 2 h。
  - 敏感性分析（`cv_sofa2_singlemin`、`sofa2_total_a_singlemap`）：原始做法，24 h 内单次最低 MAP < 70。
  - 理由：只出现过一次 < 70 的患者院内死亡率（12.1%）接近完全没有低血压的患者（9.4%），持续低血压者为 17.3%。

- 肾脏尿量标准只用于“尿量可靠收集”的患者：
  - 定义（`uo_reliable`）：第 1 天 ≥ 50% 的尿量记录来自留置/持续收集装置（Foley、耻骨上造瘘、外接尿套、回肠导管、肾造瘘）。
  - 主分析（`kidney_sofa2`）：不可靠者的尿量按缺失处理，肾脏评分只看肌酐和 RRT（含 RRT 指征中的尿量条件）。
  - 敏感性分析（`kidney_sofa2_alluo`、`sofa2_total_a_alluo`）：所有患者都用尿量标准（原始做法）。
  - 理由：未插尿管者第 1 天平均只有 4.6 条尿量记录，自主排尿大量漏记；在肌酐正常、仅因尿量被计 2 分的患者中，未插尿管者院内死亡率 2.7%，低于尿量正常的同类患者（4.0%），属于假阳性；插尿管者为 20.4%，高于对照（17.2%）。体重异常（< 35 或 > 150 kg）和 ≤ 1 mL 的占位记录都很少，不是主要原因。

## 已知问题（待定）

- 心血管 1 分和肾脏的尿量标准都改为更严格的定义，正式分析时要在补充材料里同时报告原始算法的结果。

## eICU 外部验证队列（`sql/eicu/`）

库：同一 PostgreSQL 实例的 `eicu`（原始表在 `public`），结果写入该库的 `sofa2_neuro` schema；不改动 `public` 及其他已有 schema。

```powershell
$env:PGCLIENTENCODING = "UTF8"
$psql = "F:\MIMIC\PostgreSQL\bin\psql.exe"
$conn = "-w -h 127.0.0.1 -p 5442 -U postgres -d eicu -v ON_ERROR_STOP=1".Split(" ")
& $psql @conn -f sql\eicu\11_cohort.sql
& $psql @conn -f sql\eicu\12_support_sedation_brain.sql
& $psql @conn -f sql\eicu\13_other_organs.sql
& $psql @conn -f sql\eicu\14_checks.sql
```

全部约 2–3 分钟。分析用总表同样是 `sofa2_neuro.sofa2_day1`，列名与 MIMIC 一致。

**主分析队列**：`in_primary AND hosp_infusion`（6498 例，125 家医院）；全部医院（8007 例）作敏感性分析。

### 与 MIMIC 的差异及适配（写进方法学和局限）

| 项目 | MIMIC-IV | eICU 适配 |
|---|---|---|
| 主诊断 | 出院 ICD 主诊断（seq_num = 1） | APACHE 入科诊断；CVA 中 diagnosis 表提示出血者改归 ICH/SAH；硬膜下血肿无法区分创伤与否，主分析不纳入（`in_sens_sdh`） |
| 首次住院/ICU | `first_hosp_stay` / `first_icu_stay` | 每名患者按出院年份和住院号排序取首次，且 `unitvisitnumber = 1` |
| 输注药 | 有起止时间 | 快照式记录：相邻阳性记录间隔 ≤ 2 h 合并，段末 + 60 min；**只纳入在 infusiondrug 中记录输注的医院**（152/208 家）作主分析 |
| GCS | 护理记录，有 ETT 标记 | 护理记录 + 医生体格检查合并；仍缺失者用 APACHE 变量中的 GCS；“因用药无法评分”视为镇静中；无 ETT 标记，“言语无法评估”= 有创通气时段内言语 1 分 |
| 呼吸支持时段 | mimic-code `ventilation` | 呼吸机参数、O2 Device、treatment 的证据时间点，间隔 ≤ 8 h 合并，段末 + 60 min |
| 谵妄用药 | eMAR 实际给药 | 只有医嘱：第 1 天内有效的非取消医嘱（含 PRN；`delirium_prn_only` 供敏感性分析） |
| 升压药剂量 | μg/kg/min | 按单位换算；ml/hr 按标准浓度（去甲/肾上腺素 16 μg/mL，多巴胺 1600 μg/mL）；单位缺失按低剂量 |
| 持续低血压 | 连续 2 次读数 < 70，间隔 ≤ 2 h | 每小时有效 MAP 中位数，相邻有记录的 2 个小时（间隔 ≤ 2 h）都 < 70 |
| 尿量可靠性 | 按收集装置 | 尿管类标签 ≥ 50%，或第 1 天 ≥ 8 条尿量记录（eICU 多数只标“Urine”；在 MIMIC 中该替代指标与按装置判断的一致率 83.8%） |
| 尿量窗口 | mimic-code `kdigo_uo` | 自建滚动窗口：每条记录时刻 t 取 (t − 窗长, t]，要求窗口起点前 4 h 内有记录 |
| 对照评分 | mimic-code SOFA-1 | 无现成 SOFA-1；用 APACHE IV 评分作对照 |
| 远期结局 | 90 天死亡 | 无出院后随访，只有院内死亡 |

### 已知问题（eICU）

- 呼吸评分缺失 49%：很多医院不在 respiratorycharting 中记录 FiO2/给氧方式，SpO2:FiO2 无法计算，按规则计 0 分。
- 总胆红素第 1 天缺失 65%（按 0 分），各器官缺失标记已保留，可做多重插补敏感性分析。

## 统计分析（R）

只依赖 base R 与已装的 ggplot2 / dplyr / patchwork / boot，无需联网装包。DeLong（Sun & Xu 快速算法）、校准、NRI/IDI、DCA 都在 `R/functions.R` 中实现。

```powershell
# 1) 导出分析数据（个体水平数据，只存本地 data/，受 PhysioNet 数据使用协议约束，不得外传）
$env:PGCLIENTENCODING = "UTF8"
$psql = "F:\MIMIC\PostgreSQL\bin\psql.exe"
& $psql -w -h 127.0.0.1 -p 5442 -U postgres -d mimiciv31 -v db=mimic -f sql\export_analysis_data.sql
& $psql -w -h 127.0.0.1 -p 5442 -U postgres -d eicu -v db=eicu -f sql\export_analysis_data.sql
# 2) 运行分析（约 15 秒）
& "C:\Program Files\R\R-4.6.0\bin\Rscript.exe" R\analysis.R
```

| 输出 | 内容 |
|---|---|
| `table1_baseline` / `table1b_by_outcome` | 基线特征（按队列 / 按结局） |
| `table2_mortality_by_brain_score` | 四种脑部算法下各分值死亡率（Wilson 95% CI） |
| `table3_brain0_misclassification` / `table3b_brain0_adjusted_or` | 官方规则 0 分组的错误分级及校正 OR |
| `table4_auroc` / `table5_delong_comparisons` | AUROC（DeLong CI）及两两比较 |
| `table6_calibration` | 在 MIMIC 拟合 logit(死亡) ~ 评分，eICU 外部校准：截距、斜率、Brier、O/E |
| `table7_nri_idi` | 连续 NRI、IDI（自助法 1000 次） |
| `table8_dca` | 决策曲线净获益 |
| `table9_subgroups` | 亚组：原始 GCS 减官方规则的 AUROC 差值 |
| `table10_sensitivity` | 敏感性分析 |
| `fig1_flowchart` | 图 1 入组流程图（`R/fig1_flowchart.R`） |
| `fig2_core_finding` | 图 2 核心结果：官方脑部 0 分组内两类患者的死亡率与逐层校正 OR（`R/revision.R`） |
| `fig3_discrimination_calibration` | 图 3 多面板：A 各分值死亡率；B ROC；C eICU 外部校准；D 决策曲线 |
| `fig4_subgroups` | 图 4 亚组森林图 |
| 格式 | 每张图输出 PNG（300 dpi，预览）、PDF（矢量）、TIFF（600 dpi，LZW，投稿用）；探索性分析图为 `output/explore_cap/figS1_cap_auroc` |

## 修正规则（算法 E）验证结果

定义：同官方规则（A），但镇静前 GCS 未知时，不计 0 分，改用当次评估的运动评分计分（遵嘱 0、定位 1、回缩 2、屈曲 3、伸直/无反应 4）；运动评分也缺失才计 0。只用第 1 天的信息。列名 `brain_sofa2_e` / `sofa2_total_e`。

| 指标 | MIMIC-IV | eICU-CRD |
|---|---|---|
| AUROC：E vs A（官方） | 0.811 vs 0.802，差 +0.009（0.002–0.016），p = 0.010 | 0.800 vs 0.794，差 +0.005（0.001–0.010），p = 0.011 |
| AUROC：E vs B（原始 GCS） | −0.003（−0.007–0.002），p = 0.30 | −0.005（−0.009–−0.001），p = 0.011 |
| eICU 外部校准斜率 / Brier | — | 1.04 / 0.0884（A 为 0.99 / 0.0886） |
| IDI：E vs A | −0.005（−0.009–−0.001） | −0.010（−0.013–−0.008） |
| 90 天死亡 AUROC：E − A | 0.000，p = 0.91 | — |
| 剔除降级病房：E − A | +0.006，p = 0.14 | — |

局限：深镇静时运动评分受药物影响，被修正规则计 4 分的这批患者死亡率只有 25%（MIMIC），低于计 3 分者（48%），说明运动评分在深镇静下会高估脑功能障碍；IDI 为负也提示概率层面的分离没有改善。

## 探索性分析：镇静中运动评分设上限（`R/explore_cap.R`）

规则 F_k：同官方规则，但“镇静中且镇静前 GCS 未知”的评估用当次运动评分计分并封顶为 k（k = 0 即 A，k = 4 即 E）。脑部 = max(`gcs_pts_known`, min(`motor_pts_unknown`, k), 谵妄用药)，两个中间量在 `brain_day1` 中。

预先设定：只在 MIMIC 中选 k（AUROC 最大，并列取较小 k）；自助法 1000 次看选择稳定性和乐观度；选定的 k 在 eICU 独立检验。**这是数据驱动的探索性分析，论文中须明确标注。**

| 结果 | MIMIC-IV（选择） | eICU-CRD（检验） |
|---|---|---|
| 选定上限 | k* = 3（自助法中 67% 选 3，25% 选 4，8% 选 2） | — |
| AUROC：F_3 vs A | +0.010（0.004–0.016）；乐观度校正后 +0.009 | +0.005（0.001–0.009），p = 0.007 |
| AUROC：F_3 vs E | 0.812 vs 0.811 | 0.800 vs 0.800，p = 0.29 |
| IDI：F_3 vs E | +0.0045（0.0032–0.0061） | +0.0052（0.0043–0.0060） |
| IDI：F_3 vs A | −0.0005（−0.0039–0.0034） | −0.0049（−0.0067–−0.0029） |
| eICU 外部校准斜率 / Brier | — | 1.00 / 0.0885 |
| 重新分级者死亡率（0/1/2/3 分） | 8.8% / 12.8% / 17.8% / 28.4%（单调） | 23.5% / 12.5% / 13.3% / 35.7%（样本小，不单调） |

输出：`output/explore_cap/`（各 k 的 AUROC、自助法稳定性、eICU 检验、校准、IDI、重新分级死亡率、`fig_cap_auroc`）。

## AmsterdamUMCdb 外部验证队列（`sql/umcdb/`，`R/umcdb.R`）

库：同一 PostgreSQL 实例的 `umcdb`（原始表在 `public`，结果在 `sofa2_neuro`）。原始数据只需导入一次：

```powershell
.\sql\umcdb\00_load_raw.ps1 -Src "<AmsterdamUMCdb 解压目录>"        # 小表（listitems、drugitems 等），约 2 分钟
& $psql @conn -d umcdb -f sql\umcdb\01_cohort.sql                   # 先定队列
.\sql\umcdb\02_load_numeric.ps1 -Src "<AmsterdamUMCdb 解压目录>"   # numericitems 76 GB 流式筛选（队列 + 入科 -6 h 至 72 h），约 10 分钟
```

之后由 `run_all.ps1` 依次运行 01、03、04、05 与导出。队列改变时需重跑 `02_load_numeric.ps1`。

| 项目 | AmsterdamUMCdb 适配 |
|---|---|
| 诊断 | NICE 登记 APACHE IV 入科诊断（最后更新）；缺失或笼统类别时用本院分级诊断末级条目；笼统创伤类别下的脑出血/蛛网膜下腔出血归 TBI；硬膜下血肿只进敏感性分析；本院诊断无缺血性卒中条目 |
| 年龄 / 体重 | 只有分组，取组中值（80+ 记 85；体重缺失 80 kg） |
| GCS | 床旁 EMV（及麻醉、恢复室、中级病房表单），按文字映射；言语“Geïntubeerd”= 无法评估；NICE 24 h 最差 EMV 作补充 |
| 镇静 | 持续输注（有起止时间）；可乐定持续输注按 α2 激动剂与右美托咪定同样处理 |
| 结局 | 无出院时间：主要结局 28 天死亡（死亡日期与人口登记链接），ICU 死亡、90 天死亡作敏感性分析 |
| 特有现象 | 深镇静时常不记录 GCS：80 例镇静中第 1 天无任何 GCS，按缺失计 0 分，单独分组分析；比较组（GCS 记录的 0 分）仅 17 例，用 Firth 回归 |
