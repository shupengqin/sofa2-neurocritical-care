-- =====================================================================
-- eICU：13_other_organs.sql  SOFA-2 其余 5 个器官 + 总分（第 1 天 = [0, 1440) 分钟）
-- 规则与 MIMIC 版本（05_other_organs.sql）一致；eICU 特有的适配在各段注释里说明
-- 依赖：11_cohort.sql、12_support_sedation_brain.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) 抽取：化验、生命体征（逐时汇总）、出量
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.lab_c;
CREATE TABLE sofa2_neuro.lab_c AS
SELECT l.patientunitstayid AS stay_id, l.labresultoffset AS off, l.labname, l.labresult AS v
FROM public.lab l
JOIN sofa2_neuro.cohort c ON c.stay_id = l.patientunitstayid
WHERE l.labresultoffset BETWEEN -360 AND 1440
  AND l.labname IN ('paO2', 'FiO2', 'pH', 'HCO3', 'bicarbonate', 'potassium',
                    'creatinine', 'total bilirubin', 'platelets x 1000')
  AND l.labresult IS NOT NULL;
CREATE INDEX ON sofa2_neuro.lab_c (stay_id, labname, off);

-- 体重：输注记录体重 -> 入科体重 -> 80 kg（标记）
DROP TABLE IF EXISTS sofa2_neuro.wt;
CREATE TABLE sofa2_neuro.wt AS
SELECT c.stay_id,
    COALESCE(
        (SELECT PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY i.inf_weight)
         FROM sofa2_neuro.inf_c i WHERE i.stay_id = c.stay_id AND i.inf_weight BETWEEN 30 AND 300),
        CASE WHEN c.admissionweight BETWEEN 30 AND 300 THEN c.admissionweight END,
        80)::numeric AS weight,
    NOT (c.admissionweight BETWEEN 30 AND 300) AS weight_imputed
FROM sofa2_neuro.cohort c;
CREATE INDEX ON sofa2_neuro.wt (stay_id);

-- 逐时生命体征：每小时 MAP 中位数（有效读数）、最低单次有效 MAP、最低 SpO2
--   有效 MAP：20–200 mmHg；有收缩压/舒张压时要求 SBP > DBP 且脉压 ≥ 10
DROP TABLE IF EXISTS sofa2_neuro.vital_hr;
CREATE TABLE sofa2_neuro.vital_hr AS
WITH v AS (
    SELECT vp.patientunitstayid AS stay_id, vp.observationoffset AS off,
           vp.systemicmean AS map, vp.systemicsystolic AS sbp, vp.systemicdiastolic AS dbp, vp.sao2
    FROM public.vitalperiodic vp
    JOIN sofa2_neuro.cohort c ON c.stay_id = vp.patientunitstayid
    WHERE vp.observationoffset >= 0 AND vp.observationoffset < 1440
    UNION ALL
    SELECT va.patientunitstayid, va.observationoffset,
           va.noninvasivemean, va.noninvasivesystolic, va.noninvasivediastolic, NULL
    FROM public.vitalaperiodic va
    JOIN sofa2_neuro.cohort c ON c.stay_id = va.patientunitstayid
    WHERE va.observationoffset >= 0 AND va.observationoffset < 1440
)
SELECT stay_id, off / 60 AS hr,
    PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY map) FILTER (
        WHERE map BETWEEN 20 AND 200
          AND NOT (sbp IS NOT NULL AND dbp IS NOT NULL AND (sbp <= dbp OR sbp - dbp < 10))) AS map_med,
    MIN(map) FILTER (
        WHERE map BETWEEN 20 AND 200
          AND NOT (sbp IS NOT NULL AND dbp IS NOT NULL AND (sbp <= dbp OR sbp - dbp < 10))) AS map_min,
    MIN(sao2) FILTER (WHERE sao2 BETWEEN 50 AND 100) AS spo2_min
FROM v
GROUP BY stay_id, off / 60;
CREATE INDEX ON sofa2_neuro.vital_hr (stay_id, hr);

-- 出量：intakeoutput 中 cellpath 第 4 段为 'Output (ml)' 的记录，入科前 6 h 至第 2 天末（-360 ~ 2880 min）
--   供下文肾脏段（uo_rows）筛选尿量
DROP TABLE IF EXISTS sofa2_neuro.io_c;
CREATE TABLE sofa2_neuro.io_c AS
SELECT i.patientunitstayid AS stay_id, i.intakeoutputoffset AS off, i.celllabel, i.cellpath, i.cellvaluenumeric AS v
FROM public.intakeoutput i
JOIN sofa2_neuro.cohort c ON c.stay_id = i.patientunitstayid
WHERE i.intakeoutputoffset BETWEEN -360 AND 2880
  AND split_part(i.cellpath, '|', 4) = 'Output (ml)';
CREATE INDEX ON sofa2_neuro.io_c (stay_id, off);

-- ---------------------------------------------------------------------
-- 1) 呼吸
--    PaO2:FiO2：PaO2 配同 ±60 min 的化验 FiO2；否则配 4 h 内呼吸记录 FiO2；
--               否则 4 h 内氧流量估算（0.21 + 0.04 × L/min，上限 0.6）；否则 4 h 内记录“室内空气” -> 0.21
--    SpO2:FiO2：第 1 天无 PaO2:FiO2 时，用每小时最低 SpO2（< 98%）配同一套 FiO2
--    无高级呼吸支持者最高 2 分；eICU 无 ECMO 记录（神经重症中极少）
-- ---------------------------------------------------------------------
-- FiO2 查找表（实体表 + 索引；用 CTE 无法走索引，相关子查询会极慢）
DROP TABLE IF EXISTS sofa2_neuro.fio2_rc;
CREATE TABLE sofa2_neuro.fio2_rc AS
SELECT stay_id, off,
    CASE WHEN val::numeric > 1 THEN val::numeric / 100 ELSE val::numeric END AS fio2
FROM sofa2_neuro.rc_c
WHERE lab IN ('FiO2', 'FIO2 (%)', 'O2 Percentage') AND val ~ '^[0-9]*\.?[0-9]+$'
  AND val::numeric BETWEEN 0.21 AND 100;
CREATE INDEX ON sofa2_neuro.fio2_rc (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.flow_rc;
CREATE TABLE sofa2_neuro.flow_rc AS
SELECT stay_id, off, LEAST(0.60, 0.21 + 0.04 * val::numeric) AS fio2
FROM sofa2_neuro.rc_c
WHERE lab = 'LPM O2' AND val ~ '^[0-9]*\.?[0-9]+$' AND val::numeric BETWEEN 0 AND 60;
CREATE INDEX ON sofa2_neuro.flow_rc (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.ra_rc;
CREATE TABLE sofa2_neuro.ra_rc AS
SELECT stay_id, off FROM sofa2_neuro.rc_c
WHERE lab = 'O2 Device' AND val IN ('None (Room air)', 'Room air');
CREATE INDEX ON sofa2_neuro.ra_rc (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.resp_day1;
CREATE TABLE sofa2_neuro.resp_day1 AS
WITH pao2 AS (
    SELECT p.stay_id, p.off, p.v AS pao2,
        COALESCE(
            (SELECT CASE WHEN f.v > 1 THEN f.v / 100 ELSE f.v END FROM sofa2_neuro.lab_c f
             WHERE f.stay_id = p.stay_id AND f.labname = 'FiO2' AND f.v BETWEEN 0.21 AND 100
               AND f.off BETWEEN p.off - 60 AND p.off + 60
             ORDER BY ABS(f.off - p.off) LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off LIMIT 1)
        ) AS fio2,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = p.stay_id
                AND p.off BETWEEN s.start_off AND s.end_off) AS adv
    FROM sofa2_neuro.lab_c p
    WHERE p.labname = 'paO2' AND p.off >= 0 AND p.off < 1440 AND p.v > 0
),
pf_pts AS (
    SELECT stay_id, COUNT(*) AS n_pf, MIN(pao2 / fio2) AS pf_min,
        MAX(CASE WHEN pao2 / fio2 <= 75  AND adv THEN 4
                 WHEN pao2 / fio2 <= 150 AND adv THEN 3
                 WHEN pao2 / fio2 <= 225 THEN 2
                 WHEN pao2 / fio2 <= 300 THEN 1 ELSE 0 END) AS pts_pf
    FROM pao2 WHERE fio2 IS NOT NULL GROUP BY stay_id
),
sf AS (
    SELECT h.stay_id, h.hr * 60 + 30 AS off, h.spo2_min AS spo2,
        COALESCE(
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 ORDER BY r.off DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 ORDER BY r.off DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 LIMIT 1)
        ) AS fio2,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = h.stay_id
                AND h.hr * 60 + 30 BETWEEN s.start_off AND s.end_off) AS adv
    FROM sofa2_neuro.vital_hr h
    WHERE h.spo2_min < 98
      AND NOT EXISTS (SELECT 1 FROM pf_pts p WHERE p.stay_id = h.stay_id)
),
sf_pts AS (
    SELECT stay_id, COUNT(*) AS n_sf, MIN(spo2 / fio2) AS sf_min,
        MAX(CASE WHEN spo2 / fio2 <= 120 AND adv THEN 4
                 WHEN spo2 / fio2 <= 200 AND adv THEN 3
                 WHEN spo2 / fio2 <= 250 THEN 2
                 WHEN spo2 / fio2 <= 300 THEN 1 ELSE 0 END) AS pts_sf
    FROM sf WHERE fio2 IS NOT NULL GROUP BY stay_id
)
SELECT c.stay_id, p.n_pf, p.pf_min, s.n_sf, s.sf_min,
    EXISTS (SELECT 1 FROM sofa2_neuro.resp_support r
            WHERE r.stay_id = c.stay_id AND r.start_off < 1440 AND r.end_off > 0) AS adv_resp_d1,
    CASE WHEN p.n_pf IS NOT NULL THEN 'PF' WHEN s.n_sf IS NOT NULL THEN 'SF' ELSE 'missing' END AS resp_source,
    COALESCE(p.pts_pf, s.pts_sf, 0) AS resp_sofa2
FROM sofa2_neuro.cohort c
LEFT JOIN pf_pts p ON p.stay_id = c.stay_id
LEFT JOIN sf_pts s ON s.stay_id = c.stay_id;

-- ---------------------------------------------------------------------
-- 2) 心血管
--    剂量换算到 μg/kg/min：
--      (mcg/kg/min) 原值；(mcg/min) ÷ 体重；(mg/kg/min) × 1000（eICU 单位标注常有误，>5 视为 mcg 已换算）
--      (ml/hr)：按标准浓度换算（去甲肾上腺素/肾上腺素 4 mg/250 mL = 16 μg/mL；多巴胺 400 mg/250 mL = 1600 μg/mL），
--               dose_assumed 标记；单位缺失（“()”）视为“剂量未知” -> 按低剂量（2 分）计，dose_unknown 标记
--    只计持续 ≥ 60 min 的输注段（相邻阳性记录间隔 ≤ 2 h 合并）
--    MAP < 70：与 MIMIC 一致，主分析为“连续 ≥ 2 小时（每小时中位数）< 70”；敏感性分析为单次最低有效读数
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.vaso_rows;
CREATE TABLE sofa2_neuro.vaso_rows AS
WITH r AS (
    SELECT i.stay_id, i.off, i.drugname, i.rate,
        CASE
            WHEN i.drugname ~* '(norepi|levophed)' THEN 'ne'
            WHEN i.drugname ~* 'epinephrine|adrenalin' THEN 'epi'
            WHEN i.drugname ~* 'dopamine' THEN 'dopa'
            WHEN i.drugname ~* 'dobutamine' THEN 'dobu'
            WHEN i.drugname ~* 'milrinone' THEN 'milr'
            WHEN i.drugname ~* 'vasopressin' THEN 'vaso'
            WHEN i.drugname ~* 'phenylephrine|neo-?syn' THEN 'phen'
            WHEN i.drugname ~* 'angiotensin' THEN 'ang'
        END AS drug,
        CASE
            WHEN i.drugname ~* 'mcg/kg/min' THEN 'mcgkgmin'
            WHEN i.drugname ~* 'mg/kg/min'  THEN 'mgkgmin'
            WHEN i.drugname ~* 'mcg/min'    THEN 'mcgmin'
            WHEN i.drugname ~* 'ml/hr'      THEN 'mlhr'
            ELSE 'unknown'
        END AS unit
    FROM sofa2_neuro.inf_c i
    WHERE i.drugname ~* '(norepi|levophed|epinephrine|adrenalin|dopamine|dobutamine|milrinone|vasopressin|phenylephrine|neo-?syn|angiotensin)'
      AND i.drugname !~* '^Volume'
)
SELECT r.stay_id, r.off, r.drug, r.unit, r.rate,
    CASE
        WHEN r.drug NOT IN ('ne', 'epi', 'dopa') OR r.rate IS NULL THEN NULL
        WHEN r.unit = 'mcgkgmin' THEN r.rate
        WHEN r.unit = 'mgkgmin'  THEN CASE WHEN r.rate > 5 THEN r.rate ELSE r.rate * 1000 END
        WHEN r.unit = 'mcgmin'   THEN r.rate / w.weight
        WHEN r.unit = 'mlhr' AND r.drug IN ('ne', 'epi') THEN r.rate * 16 / 60.0 / w.weight
        WHEN r.unit = 'mlhr' AND r.drug = 'dopa'         THEN r.rate * 1600 / 60.0 / w.weight
    END AS dose,
    (r.unit = 'mlhr' AND r.drug IN ('ne', 'epi', 'dopa')) AS dose_assumed,
    (r.unit = 'unknown' AND r.drug IN ('ne', 'epi', 'dopa')) AS dose_unknown
FROM r JOIN sofa2_neuro.wt w ON w.stay_id = r.stay_id
WHERE r.drug IS NOT NULL;
CREATE INDEX ON sofa2_neuro.vaso_rows (stay_id, drug, off);

-- 合格输注段（持续 ≥ 60 min）内的升压药记录，实体表 + 索引
DROP TABLE IF EXISTS sofa2_neuro.vaso_q;
CREATE TABLE sofa2_neuro.vaso_q AS
WITH pos AS (SELECT * FROM sofa2_neuro.vaso_rows WHERE COALESCE(rate, 0) > 0),
o AS (
    SELECT pos.*, CASE WHEN LAG(off) OVER (PARTITION BY stay_id, drug ORDER BY off) >= off - 120
                       THEN 0 ELSE 1 END AS new_ep
    FROM pos
),
g AS (SELECT o.*, SUM(new_ep) OVER (PARTITION BY stay_id, drug ORDER BY off) AS ep FROM o),
ep AS (
    SELECT stay_id, drug, ep FROM g GROUP BY stay_id, drug, ep
    HAVING MAX(off) - MIN(off) >= 60          -- 持续 ≥ 60 min
)
SELECT g.stay_id, g.off, g.drug, g.dose, g.dose_unknown
FROM g JOIN ep USING (stay_id, drug, ep);
CREATE INDEX ON sofa2_neuro.vaso_q (stay_id, drug, off);

DROP TABLE IF EXISTS sofa2_neuro.cv_day1;
CREATE TABLE sofa2_neuro.cv_day1 AS
WITH tp AS (   -- 评估时间点：第 1 天内合格输注段的所有记录时间
    SELECT DISTINCT stay_id, off FROM sofa2_neuro.vaso_q WHERE off >= 0 AND off < 1440
),
at_t AS (   -- 每个时间点各药物的当前状态：该药 2 h 内最近一次记录
    SELECT t.stay_id, t.off, d.drug, x.dose, (x.off IS NOT NULL) AS on_drug, COALESCE(x.dose_unknown, FALSE) AS unknown_dose
    FROM tp t
    CROSS JOIN (VALUES ('ne'), ('epi'), ('dopa'), ('dobu'), ('milr'), ('vaso'), ('phen'), ('ang')) d(drug)
    LEFT JOIN LATERAL (
        SELECT q.off, q.dose, q.dose_unknown FROM sofa2_neuro.vaso_q q
        WHERE q.stay_id = t.stay_id AND q.drug = d.drug AND q.off BETWEEN t.off - 120 AND t.off
        ORDER BY q.off DESC LIMIT 1
    ) x ON TRUE
),
pt AS (
    SELECT stay_id, off,
        SUM(CASE WHEN drug IN ('ne', 'epi') AND on_drug THEN COALESCE(dose, 0) ELSE 0 END) AS ne_epi,
        BOOL_OR(drug IN ('ne', 'epi') AND on_drug) AS ne_epi_on,
        MAX(CASE WHEN drug = 'dopa' AND on_drug THEN COALESCE(dose, 0) END) AS dopa,
        BOOL_OR(drug = 'dopa' AND on_drug) AS dopa_on,
        BOOL_OR(drug IN ('dobu', 'milr', 'vaso', 'phen', 'ang') AND on_drug) AS other_nondopa,
        BOOL_OR(unknown_dose) AS any_unknown
    FROM at_t GROUP BY stay_id, off
),
pts AS (
    SELECT stay_id, any_unknown, ne_epi,
        CASE
            WHEN NOT ne_epi_on AND NOT other_nondopa AND dopa_on THEN
                CASE WHEN dopa > 40 THEN 4 WHEN dopa > 20 THEN 3 ELSE 2 END
            WHEN ne_epi > 0.4 THEN 4
            WHEN ne_epi > 0.2 AND (other_nondopa OR dopa_on) THEN 4
            WHEN ne_epi > 0.2 THEN 3
            WHEN ne_epi_on AND (other_nondopa OR dopa_on) THEN 3
            WHEN ne_epi_on THEN 2                    -- 含剂量未知者（按低剂量）
            WHEN other_nondopa OR dopa_on THEN 2
            ELSE 0
        END AS p
    FROM pt
),
agg AS (
    SELECT stay_id, MAX(p) AS pts_drug, MAX(ne_epi) AS ne_epi_max, BOOL_OR(any_unknown) AS dose_unknown_d1
    FROM pts GROUP BY stay_id
),
mh AS (   -- 每小时有效 MAP 中位数；与上一个有记录的小时（间隔 ≤ 2 h）同时 < 70 视为持续低血压
    SELECT h.stay_id, h.hr, h.map_med, h.map_min,
        LAG(h.map_med) OVER (PARTITION BY h.stay_id ORDER BY h.hr) AS prev_med,
        LAG(h.hr)      OVER (PARTITION BY h.stay_id ORDER BY h.hr) AS prev_hr
    FROM sofa2_neuro.vital_hr h
    WHERE h.map_med IS NOT NULL
),
map AS (
    SELECT stay_id, MIN(map_min) AS mbp_min_valid,
        BOOL_OR(map_med < 70 AND prev_med < 70 AND hr - prev_hr <= 2) AS map_lt70_sustained
    FROM mh GROUP BY stay_id
)
SELECT c.stay_id, a.ne_epi_max, a.dose_unknown_d1, m.mbp_min_valid, m.map_lt70_sustained,
    CASE WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
         WHEN COALESCE(m.map_lt70_sustained, FALSE) THEN 1 ELSE 0 END AS cv_sofa2,
    CASE WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
         WHEN m.mbp_min_valid < 70 THEN 1 ELSE 0 END AS cv_sofa2_singlemin
FROM sofa2_neuro.cohort c
LEFT JOIN agg a ON a.stay_id = c.stay_id
LEFT JOIN map m ON m.stay_id = c.stay_id;

-- ---------------------------------------------------------------------
-- 3) 肾
--    尿量记录：出量中路径/标签含 urine/foley/void/catheter 的数值记录，排除“次数”、失禁、脑室引流等
--    尿量可靠性（eICU 适配）：尿管类标签占 ≥ 50%，或第 1 天 ≥ 8 条尿量记录
--      （eICU 多数只标“Urine”，无法区分收集方式；在 MIMIC 中“≥ 8 条”与“按装置判断”一致率 83.8%）
--    滚动窗口：在第 1 天每条尿量记录时刻 t，取 (t − 窗长, t] 内的尿量之和 ÷ 体重 ÷ 窗长；
--             要求窗口起点前 4 h 内有一条记录（保证窗口被完整覆盖）
--    RRT：treatment 中透析/CRRT 类条目，或 APACHE 慢性透析标记
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.uo_rows;
CREATE TABLE sofa2_neuro.uo_rows AS
SELECT stay_id, off, v AS ml,
    (celllabel ~* '(foley|catheter|indwelling|urethral|condom|external urinary|suprapubic|nephrostomy)') AS cath
FROM sofa2_neuro.io_c
WHERE (cellpath ~* 'urin' OR celllabel ~* '(urin|foley|void|catheter)')
  AND celllabel !~* '(count|occurrence|incontinence|ICP|ventric|drain|stool|emesis|blood)'
  AND v IS NOT NULL AND v >= 0 AND v < 5000;
CREATE INDEX ON sofa2_neuro.uo_rows (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.kidney_day1;
CREATE TABLE sofa2_neuro.kidney_day1 AS
WITH src AS (
    SELECT stay_id, COUNT(*) AS n_uo, COUNT(*) FILTER (WHERE cath) AS n_cath
    FROM sofa2_neuro.uo_rows WHERE off >= 0 AND off < 1440 GROUP BY stay_id
),
win AS (
    SELECT u.stay_id, u.off, x.hrs,
        (SELECT SUM(u2.ml) FROM sofa2_neuro.uo_rows u2
         WHERE u2.stay_id = u.stay_id AND u2.off > u.off - x.hrs * 60 AND u2.off <= u.off) AS ml,
        EXISTS (SELECT 1 FROM sofa2_neuro.uo_rows u3
                WHERE u3.stay_id = u.stay_id
                  AND u3.off <= u.off - x.hrs * 60 AND u3.off > u.off - x.hrs * 60 - 240) AS covered
    FROM sofa2_neuro.uo_rows u
    CROSS JOIN (VALUES (6), (12), (24)) x(hrs)
    WHERE u.off >= 0 AND u.off < 1440
),
uo AS (
    SELECT w.stay_id,
        MAX(CASE WHEN hrs = 6  AND covered AND ml / wt.weight / 6  < 0.5 THEN 1 ELSE 0 END) AS uo_lt05_6h,
        MAX(CASE WHEN hrs = 12 AND covered AND ml / wt.weight / 12 < 0.5 THEN 1 ELSE 0 END) AS uo_lt05_12h,
        MAX(CASE WHEN hrs = 24 AND covered AND ml / wt.weight / 24 < 0.3 THEN 1 ELSE 0 END) AS uo_lt03_24h,
        MAX(CASE WHEN hrs = 12 AND covered AND ml = 0 THEN 1 ELSE 0 END) AS anuria_12h,
        MAX(CASE WHEN hrs = 6  AND covered AND ml / wt.weight / 6  < 0.3 THEN 1 ELSE 0 END) AS uo_lt03_6h
    FROM win w JOIN sofa2_neuro.wt wt ON wt.stay_id = w.stay_id
    GROUP BY w.stay_id
),
lab AS (
    SELECT stay_id,
        MAX(v) FILTER (WHERE labname = 'creatinine' AND off >= 0) AS creatinine_max,
        MAX(v) FILTER (WHERE labname = 'potassium'  AND off >= 0) AS potassium_max
    FROM sofa2_neuro.lab_c GROUP BY stay_id
),
acid AS (
    SELECT p.stay_id, 1 AS acidosis
    FROM sofa2_neuro.lab_c p
    WHERE p.labname = 'pH' AND p.v <= 7.20 AND p.off >= 0
      AND EXISTS (SELECT 1 FROM sofa2_neuro.lab_c h WHERE h.stay_id = p.stay_id
                  AND h.labname IN ('HCO3', 'bicarbonate') AND h.v <= 12 AND h.off BETWEEN p.off - 60 AND p.off + 60)
    GROUP BY p.stay_id
),
rrt AS (
    SELECT c.stay_id, 1 AS rrt_d1
    FROM sofa2_neuro.cohort c
    WHERE EXISTS (SELECT 1 FROM sofa2_neuro.tx_c t WHERE t.stay_id = c.stay_id AND t.off >= 0 AND t.off < 1440
                  AND t.s ~* '(dialysis|hemodialysis|C ?V ?V ?H|CRRT|ultrafiltration|hemofiltration)')
       OR EXISTS (SELECT 1 FROM public.apacheapsvar a WHERE a.patientunitstayid = c.stay_id AND a.dialysis = 1)
),
k0 AS (
    SELECT c.stay_id, l.creatinine_max, COALESCE(r.rrt_d1, 0) AS rrt_d1,
        (l.potassium_max >= 6.0 OR COALESCE(a.acidosis, 0) = 1) IS TRUE AS rrt_metabolic,
        COALESCE(s.n_cath >= 0.5 * s.n_uo OR s.n_uo >= 8, FALSE) AS uo_reliable,
        s.n_uo, s.n_cath,
        COALESCE(u.uo_lt05_6h, 0) AS uo_lt05_6h, COALESCE(u.uo_lt05_12h, 0) AS uo_lt05_12h,
        COALESCE(u.uo_lt03_24h, 0) AS uo_lt03_24h, COALESCE(u.anuria_12h, 0) AS anuria_12h,
        COALESCE(u.uo_lt03_6h, 0) AS uo_lt03_6h
    FROM sofa2_neuro.cohort c
    LEFT JOIN lab l ON l.stay_id = c.stay_id
    LEFT JOIN uo u ON u.stay_id = c.stay_id
    LEFT JOIN src s ON s.stay_id = c.stay_id
    LEFT JOIN acid a ON a.stay_id = c.stay_id
    LEFT JOIN rrt r ON r.stay_id = c.stay_id
),
k1 AS (
    SELECT k0.*,
        CASE WHEN uo_reliable THEN uo_lt05_6h  ELSE 0 END AS g_uo6,
        CASE WHEN uo_reliable THEN uo_lt05_12h ELSE 0 END AS g_uo12,
        CASE WHEN uo_reliable THEN GREATEST(uo_lt03_24h, anuria_12h) ELSE 0 END AS g_uo24,
        CASE WHEN uo_reliable THEN uo_lt03_6h  ELSE 0 END AS g_uo03_6
    FROM k0
)
SELECT stay_id, creatinine_max, rrt_d1, rrt_metabolic, uo_reliable, n_uo, n_cath,
    uo_lt05_6h, uo_lt05_12h, uo_lt03_24h, anuria_12h,
    CASE WHEN rrt_d1 = 1 THEN 4
         WHEN ((creatinine_max > 1.2 OR g_uo03_6 = 1) AND rrt_metabolic) IS TRUE THEN 4
         WHEN creatinine_max > 3.5 OR g_uo24 = 1 THEN 3
         WHEN creatinine_max > 2.0 OR g_uo12 = 1 THEN 2
         WHEN creatinine_max > 1.2 OR g_uo6 = 1 THEN 1 ELSE 0 END AS kidney_sofa2,
    CASE WHEN rrt_d1 = 1 THEN 4
         WHEN ((creatinine_max > 1.2 OR uo_lt03_6h = 1) AND rrt_metabolic) IS TRUE THEN 4
         WHEN creatinine_max > 3.5 OR uo_lt03_24h = 1 OR anuria_12h = 1 THEN 3
         WHEN creatinine_max > 2.0 OR uo_lt05_12h = 1 THEN 2
         WHEN creatinine_max > 1.2 OR uo_lt05_6h = 1 THEN 1 ELSE 0 END AS kidney_sofa2_alluo
FROM k1;

-- ---------------------------------------------------------------------
-- 4) 总表
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sofa2_day1;
CREATE TABLE sofa2_neuro.sofa2_day1 AS
WITH lab AS (
    SELECT stay_id,
        MAX(v) FILTER (WHERE labname = 'total bilirubin'  AND off >= 0) AS bilirubin_max,
        MIN(v) FILTER (WHERE labname = 'platelets x 1000' AND off >= 0) AS platelets_min
    FROM sofa2_neuro.lab_c GROUP BY stay_id
)
SELECT c.stay_id,
    b.brain_sofa2_a, b.brain_sofa2_b, b.brain_sofa2_c, b.brain_sofa2_d, b.brain_sofa2_e,
    r.resp_sofa2, v.cv_sofa2, v.cv_sofa2_singlemin,
    CASE WHEN l.bilirubin_max IS NULL THEN 0
         WHEN l.bilirubin_max <= 1.2 THEN 0 WHEN l.bilirubin_max <= 3.0 THEN 1
         WHEN l.bilirubin_max <= 6.0 THEN 2 WHEN l.bilirubin_max <= 12.0 THEN 3 ELSE 4 END AS liver_sofa2,
    k.kidney_sofa2, k.kidney_sofa2_alluo, k.uo_reliable,
    CASE WHEN l.platelets_min IS NULL THEN 0
         WHEN l.platelets_min > 150 THEN 0 WHEN l.platelets_min > 100 THEN 1
         WHEN l.platelets_min > 80  THEN 2 WHEN l.platelets_min > 50  THEN 3 ELSE 4 END AS hemostasis_sofa2,
    (l.bilirubin_max IS NULL) AS miss_bilirubin,
    (l.platelets_min IS NULL) AS miss_platelets,
    (k.creatinine_max IS NULL) AS miss_creatinine,
    r.resp_source, v.dose_unknown_d1
FROM sofa2_neuro.cohort c
JOIN sofa2_neuro.brain_day1  b ON b.stay_id = c.stay_id
JOIN sofa2_neuro.resp_day1   r ON r.stay_id = c.stay_id
JOIN sofa2_neuro.cv_day1     v ON v.stay_id = c.stay_id
JOIN sofa2_neuro.kidney_day1 k ON k.stay_id = c.stay_id
LEFT JOIN lab l ON l.stay_id = c.stay_id;

ALTER TABLE sofa2_neuro.sofa2_day1
    ADD COLUMN sofa2_nonbrain INT,
    ADD COLUMN sofa2_total_a INT, ADD COLUMN sofa2_total_b INT,
    ADD COLUMN sofa2_total_c INT, ADD COLUMN sofa2_total_d INT, ADD COLUMN sofa2_total_e INT,
    ADD COLUMN sofa2_total_a_singlemap INT, ADD COLUMN sofa2_total_a_alluo INT;
UPDATE sofa2_neuro.sofa2_day1 SET
    sofa2_nonbrain = resp_sofa2 + cv_sofa2 + liver_sofa2 + kidney_sofa2 + hemostasis_sofa2,
    sofa2_total_a_singlemap = brain_sofa2_a + resp_sofa2 + cv_sofa2_singlemin + liver_sofa2 + kidney_sofa2 + hemostasis_sofa2,
    sofa2_total_a_alluo     = brain_sofa2_a + resp_sofa2 + cv_sofa2 + liver_sofa2 + kidney_sofa2_alluo + hemostasis_sofa2;
UPDATE sofa2_neuro.sofa2_day1 SET
    sofa2_total_a = sofa2_nonbrain + brain_sofa2_a,
    sofa2_total_b = sofa2_nonbrain + brain_sofa2_b,
    sofa2_total_c = sofa2_nonbrain + brain_sofa2_c,
    sofa2_total_d = sofa2_nonbrain + brain_sofa2_d,
    sofa2_total_e = sofa2_nonbrain + brain_sofa2_e;
