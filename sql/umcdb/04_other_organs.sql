-- =====================================================================
-- AmsterdamUMCdb：04_other_organs.sql  SOFA-2 其余 5 个器官 + 总分 + SOFA-1（第 1 天 = [0, 1440) 分钟）
-- 规则与 MIMIC（05_other_organs.sql）/ eICU（13_other_organs.sql）一致；本库特有的适配在各段注释里说明
-- 依赖：01–03 与筛选后导入的 public.numericitems
-- 单位换算：肌酐 µmol/L ÷ 88.4 = mg/dL；胆红素 µmol/L ÷ 17.1 = mg/dL；PO2 kPa × 7.50062 = mmHg
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) 抽取
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.num_c;
CREATE TABLE sofa2_neuro.num_c AS
SELECT n.admissionid AS stay_id, (n.measuredat - c.admittedat) / 60000.0 AS off, n.itemid,
    CASE
        WHEN n.itemid IN (7433, 9996) THEN 'pao2'
        WHEN n.itemid = 21214 THEN 'pao2_kpa'
        WHEN n.itemid IN (6699, 12279, 12282, 12369, 16246, 13076) THEN 'fio2_pct'
        WHEN n.itemid IN (8845, 10387, 18587) THEN 'o2_flow'
        WHEN n.itemid IN (6709, 8903) THEN 'spo2'
        WHEN n.itemid IN (6642, 6679, 8843) THEN 'map'
        WHEN n.itemid IN (6641, 6678, 8841) THEN 'sbp'
        WHEN n.itemid IN (6643, 6680, 8842) THEN 'dbp'
        WHEN n.itemid IN (6836, 9941, 14216) THEN 'creat_umol'
        WHEN n.itemid IN (6813, 9945) THEN 'bili_umol'
        WHEN n.itemid IN (9964, 6797, 10409, 14252) THEN 'platelets'
        WHEN n.itemid IN (6848, 12310) THEN 'ph'
        WHEN n.itemid IN (6810, 9992) THEN 'hco3'
        WHEN n.itemid IN (6835, 9927, 10285) THEN 'potassium'
        WHEN n.itemid IN (8794, 8796, 8798, 8800, 8803, 10743, 10745, 19921, 19922) THEN 'urine'
        WHEN n.itemid = 19500 THEN 'apache4'
        WHEN n.itemid = 19503 THEN 'saps2'
    END AS nm,
    n.value AS v
FROM public.numericitems n
JOIN sofa2_neuro.cohort c ON c.stay_id = n.admissionid
WHERE n.itemid IN (7433, 9996, 21214, 6699, 12279, 12282, 12369, 16246, 13076, 8845, 10387, 18587, 6709, 8903,
                   6642, 6679, 8843, 6641, 6678, 8841, 6643, 6680, 8842, 6836, 9941, 14216, 6813, 9945,
                   9964, 6797, 10409, 14252, 6848, 12310, 6810, 9992, 6835, 9927, 10285,
                   8794, 8796, 8798, 8800, 8803, 10743, 10745, 19921, 19922, 19500, 19503)
  AND n.value IS NOT NULL;
CREATE INDEX ON sofa2_neuro.num_c (stay_id, nm, off);

-- 化验（换算为 MIMIC / eICU 单位），入科前 6 h 至第 1 天末
DROP TABLE IF EXISTS sofa2_neuro.lab_c;
CREATE TABLE sofa2_neuro.lab_c AS
SELECT stay_id, off,
    CASE nm WHEN 'pao2_kpa' THEN 'pao2' WHEN 'creat_umol' THEN 'creatinine' WHEN 'bili_umol' THEN 'bilirubin' ELSE nm END AS labname,
    CASE nm WHEN 'pao2_kpa' THEN v * 7.50062 WHEN 'creat_umol' THEN v / 88.4 WHEN 'bili_umol' THEN v / 17.1 ELSE v END AS v
FROM sofa2_neuro.num_c
WHERE nm IN ('pao2', 'pao2_kpa', 'creat_umol', 'bili_umol', 'platelets', 'ph', 'hco3', 'potassium')
  AND off BETWEEN -360 AND 1440;
CREATE INDEX ON sofa2_neuro.lab_c (stay_id, labname, off);

-- 体重：分组中值（59- 记 55，110+ 记 115）；缺失记 80 kg（标记）
DROP TABLE IF EXISTS sofa2_neuro.wt;
CREATE TABLE sofa2_neuro.wt AS
SELECT stay_id,
    COALESCE(CASE weightgroup WHEN '59-' THEN 55 WHEN '60-69' THEN 65 WHEN '70-79' THEN 75 WHEN '80-89' THEN 85
                              WHEN '90-99' THEN 95 WHEN '100-109' THEN 105 WHEN '110+' THEN 115 END, 80)::numeric AS weight,
    (weightgroup IS NULL) AS weight_imputed
FROM sofa2_neuro.cohort;
CREATE INDEX ON sofa2_neuro.wt (stay_id);

-- 逐时生命体征：每小时有效 MAP 中位数、最低有效 MAP、最低 SpO2（同 eICU）
DROP TABLE IF EXISTS sofa2_neuro.vital_hr;
CREATE TABLE sofa2_neuro.vital_hr AS
WITH bp AS (
    SELECT stay_id, off,
        MAX(v) FILTER (WHERE nm = 'map') AS map, MAX(v) FILTER (WHERE nm = 'sbp') AS sbp, MAX(v) FILTER (WHERE nm = 'dbp') AS dbp
    FROM sofa2_neuro.num_c WHERE nm IN ('map', 'sbp', 'dbp') AND off >= 0 AND off < 1440
    GROUP BY stay_id, off, (itemid IN (6642, 6641, 6643)), (itemid IN (6679, 6678, 6680))
),
v AS (
    SELECT stay_id, off, map, sbp, dbp, NULL::numeric AS spo2 FROM bp
    UNION ALL
    SELECT stay_id, off, NULL, NULL, NULL, v FROM sofa2_neuro.num_c WHERE nm = 'spo2' AND off >= 0 AND off < 1440
)
SELECT stay_id, floor(off / 60)::int AS hr,
    PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY map) FILTER (
        WHERE map BETWEEN 20 AND 200 AND NOT (sbp IS NOT NULL AND dbp IS NOT NULL AND (sbp <= dbp OR sbp - dbp < 10))) AS map_med,
    MIN(map) FILTER (
        WHERE map BETWEEN 20 AND 200 AND NOT (sbp IS NOT NULL AND dbp IS NOT NULL AND (sbp <= dbp OR sbp - dbp < 10))) AS map_min,
    MIN(spo2) FILTER (WHERE spo2 BETWEEN 50 AND 100) AS spo2_min
FROM v GROUP BY stay_id, floor(off / 60)::int;
CREATE INDEX ON sofa2_neuro.vital_hr (stay_id, hr);

-- FiO2 查找表（同一时刻有多条记录时取较高的 FiO2，保证结果可重复）：呼吸机设定（%）；氧流量估算（0.21 + 0.04 × L/min，上限 0.6）；给氧方式“B.Lucht”（室内空气）= 0.21
DROP TABLE IF EXISTS sofa2_neuro.fio2_rc;
CREATE TABLE sofa2_neuro.fio2_rc AS
SELECT stay_id, off, CASE WHEN v > 1 THEN v / 100 ELSE v END AS fio2
FROM sofa2_neuro.num_c WHERE nm = 'fio2_pct' AND v BETWEEN 0.21 AND 100 AND NOT (v > 1 AND v < 21);
CREATE INDEX ON sofa2_neuro.fio2_rc (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.flow_rc;
CREATE TABLE sofa2_neuro.flow_rc AS
SELECT stay_id, off, LEAST(0.60, 0.21 + 0.04 * v) AS fio2
FROM sofa2_neuro.num_c WHERE nm = 'o2_flow' AND v BETWEEN 0 AND 60;
CREATE INDEX ON sofa2_neuro.flow_rc (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.ra_rc;
CREATE TABLE sofa2_neuro.ra_rc AS
SELECT l.admissionid AS stay_id, (l.measuredat - c.admittedat) / 60000.0 AS off
FROM public.listitems l JOIN sofa2_neuro.cohort c ON c.stay_id = l.admissionid
WHERE l.itemid = 8189 AND l.value = 'B.Lucht';
CREATE INDEX ON sofa2_neuro.ra_rc (stay_id, off);

-- 机械循环 / 呼吸支持（IABP、ECMO）：第 1 天
DROP TABLE IF EXISTS sofa2_neuro.mech_support_d1;
CREATE TABLE sofa2_neuro.mech_support_d1 AS
SELECT c.stay_id,
    BOOL_OR(p.itemid IN (10430, 9164)) AS iabp_d1,
    BOOL_OR(p.itemid IN (20664, 21091, 21092)) AS ecmo_d1
FROM sofa2_neuro.cohort c
JOIN public.processitems p ON p.admissionid = c.stay_id
WHERE p.itemid IN (10430, 9164, 20664, 21091, 21092)
  AND (p.start - c.admittedat) < 86400000 AND (p.stop - c.admittedat) > 0
GROUP BY c.stay_id;

-- ---------------------------------------------------------------------
-- 1) 呼吸（同 eICU：PaO2 配 4 h 内最近 FiO2；无 PaO2:FiO2 时用 SpO2:FiO2；无高级呼吸支持者最高 2 分；ECMO 4 分）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.resp_day1;
CREATE TABLE sofa2_neuro.resp_day1 AS
WITH pao2 AS (
    SELECT p.stay_id, p.off, p.v AS pao2,
        COALESCE(
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off + 15 ORDER BY ABS(r.off - p.off), r.fio2 DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC, r.fio2 DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off LIMIT 1)
        ) AS fio2,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = p.stay_id
                AND p.off BETWEEN s.start_off AND s.end_off) AS adv
    FROM sofa2_neuro.lab_c p
    WHERE p.labname = 'pao2' AND p.off >= 0 AND p.off < 1440 AND p.v BETWEEN 20 AND 800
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
    SELECT h.stay_id, h.spo2_min AS spo2,
        COALESCE(
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 ORDER BY r.off DESC, r.fio2 DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 ORDER BY r.off DESC, r.fio2 DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = h.stay_id
               AND r.off BETWEEN h.hr * 60 - 240 AND h.hr * 60 + 59 LIMIT 1)
        ) AS fio2,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = h.stay_id
                AND h.hr * 60 + 30 BETWEEN s.start_off AND s.end_off) AS adv
    FROM sofa2_neuro.vital_hr h
    WHERE h.spo2_min < 98 AND NOT EXISTS (SELECT 1 FROM pf_pts p WHERE p.stay_id = h.stay_id)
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
    EXISTS (SELECT 1 FROM sofa2_neuro.resp_support r WHERE r.stay_id = c.stay_id AND r.start_off < 1440 AND r.end_off > 0) AS adv_resp_d1,
    CASE WHEN p.n_pf IS NOT NULL THEN 'PF' WHEN s.n_sf IS NOT NULL THEN 'SF' ELSE 'missing' END AS resp_source,
    CASE WHEN COALESCE(m.ecmo_d1, FALSE) THEN 4 ELSE COALESCE(p.pts_pf, s.pts_sf, 0) END AS resp_sofa2
FROM sofa2_neuro.cohort c
LEFT JOIN pf_pts p ON p.stay_id = c.stay_id
LEFT JOIN sf_pts s ON s.stay_id = c.stay_id
LEFT JOIN sofa2_neuro.mech_support_d1 m ON m.stay_id = c.stay_id;

-- ---------------------------------------------------------------------
-- 2) 心血管
--    drugitems 持续输注（有起止时间，同 MIMIC inputevents）；剂量换算到 µg/kg/min：
--      doserateperkg = 1：已是每 kg 剂量（µg/kg/min）；否则 dose（mg 或 µg）/ 时间单位（uur 或 min）÷ 体重
--    只计持续 ≥ 60 min 的输注段（重叠或间隔 ≤ 1 h 合并）；评估时间点 = 第 1 天内各输注段起点
--    其他升压/正性肌力药：多巴酚丁胺、依诺昔酮（PDE3 抑制剂，同米力农）、异丙肾上腺素、去氧肾上腺素、特利加压素
--    机械循环支持（IABP、ECMO）= 4 分
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.vaso_rows;
CREATE TABLE sofa2_neuro.vaso_rows AS
SELECT d.admissionid AS stay_id,
    (d.start - c.admittedat) / 60000.0 AS start_off, (d.stop - c.admittedat) / 60000.0 AS end_off,
    CASE d.itemid WHEN 7229 THEN 'ne' WHEN 6818 THEN 'epi' WHEN 7179 THEN 'dopa' WHEN 7178 THEN 'dobu'
                  WHEN 7196 THEN 'milr' WHEN 7135 THEN 'iso' WHEN 19929 THEN 'phen' WHEN 12467 THEN 'vaso' END AS drug,
    CASE
        WHEN d.itemid NOT IN (7229, 6818, 7179) THEN NULL
        WHEN d.doserateperkg = 1 THEN d.dose * CASE WHEN d.doseunit = 'mg' THEN 1000 ELSE 1 END
                                             / CASE WHEN d.doserateunit = 'uur' THEN 60 ELSE 1 END
        ELSE d.dose * CASE WHEN d.doseunit = 'mg' THEN 1000 ELSE 1 END
                    / CASE WHEN d.doserateunit = 'uur' THEN 60 ELSE 1 END / w.weight
    END AS dose
FROM public.drugitems d
JOIN sofa2_neuro.cohort c ON c.stay_id = d.admissionid
JOIN sofa2_neuro.wt w ON w.stay_id = d.admissionid
WHERE d.itemid IN (7229, 6818, 7179, 7178, 7196, 7135, 19929, 12467)
  AND d.iscontinuous = 1 AND d.stop > d.start
  AND (COALESCE(d.rate, 0) > 0 OR COALESCE(d.dose, 0) > 0);
CREATE INDEX ON sofa2_neuro.vaso_rows (stay_id, drug);

DROP TABLE IF EXISTS sofa2_neuro.vaso_q;
CREATE TABLE sofa2_neuro.vaso_q AS
WITH o AS (
    SELECT r.*, MAX(end_off) OVER (PARTITION BY stay_id, drug ORDER BY start_off, end_off
                                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_end
    FROM sofa2_neuro.vaso_rows r
),
g AS (
    SELECT o.*, SUM(CASE WHEN prev_max_end IS NULL OR start_off > prev_max_end + 60 THEN 1 ELSE 0 END)
                OVER (PARTITION BY stay_id, drug ORDER BY start_off, end_off) AS ep
    FROM o
),
ep AS (SELECT stay_id, drug, ep FROM g GROUP BY 1, 2, 3 HAVING MAX(end_off) - MIN(start_off) >= 60)
SELECT g.stay_id, g.drug, g.start_off, g.end_off, g.dose FROM g JOIN ep USING (stay_id, drug, ep);
CREATE INDEX ON sofa2_neuro.vaso_q (stay_id, drug, start_off);

DROP TABLE IF EXISTS sofa2_neuro.cv_day1;
CREATE TABLE sofa2_neuro.cv_day1 AS
WITH tp AS (
    SELECT DISTINCT stay_id, GREATEST(start_off, 0) AS t FROM sofa2_neuro.vaso_q
    WHERE start_off < 1440 AND end_off > 0
),
pt AS (
    SELECT tp.stay_id, tp.t,
        COALESCE(SUM(q.dose) FILTER (WHERE q.drug IN ('ne', 'epi')), 0) AS ne_epi,
        BOOL_OR(q.drug IN ('ne', 'epi')) AS ne_epi_on,
        MAX(q.dose) FILTER (WHERE q.drug = 'dopa') AS dopa,
        COALESCE(BOOL_OR(q.drug = 'dopa'), FALSE) AS dopa_on,
        COALESCE(BOOL_OR(q.drug IN ('dobu', 'milr', 'iso', 'phen', 'vaso')), FALSE) AS other_nondopa
    FROM tp JOIN sofa2_neuro.vaso_q q ON q.stay_id = tp.stay_id AND tp.t >= q.start_off AND tp.t < q.end_off
    GROUP BY tp.stay_id, tp.t
),
pts AS (
    SELECT stay_id, ne_epi,
        CASE
            WHEN NOT COALESCE(ne_epi_on, FALSE) AND NOT other_nondopa AND dopa_on THEN
                CASE WHEN dopa > 40 THEN 4 WHEN dopa > 20 THEN 3 ELSE 2 END
            WHEN ne_epi > 0.4 THEN 4
            WHEN ne_epi > 0.2 AND (other_nondopa OR dopa_on) THEN 4
            WHEN ne_epi > 0.2 THEN 3
            WHEN ne_epi_on AND (other_nondopa OR dopa_on) THEN 3
            WHEN ne_epi_on THEN 2
            WHEN other_nondopa OR dopa_on THEN 2
            ELSE 0
        END AS p
    FROM pt
),
agg AS (SELECT stay_id, MAX(p) AS pts_drug, MAX(ne_epi) AS ne_epi_max FROM pts GROUP BY stay_id),
mh AS (
    SELECT h.stay_id, h.hr, h.map_med, h.map_min,
        LAG(h.map_med) OVER (PARTITION BY h.stay_id ORDER BY h.hr) AS prev_med,
        LAG(h.hr)      OVER (PARTITION BY h.stay_id ORDER BY h.hr) AS prev_hr
    FROM sofa2_neuro.vital_hr h WHERE h.map_med IS NOT NULL
),
map AS (
    SELECT stay_id, MIN(map_min) AS mbp_min_valid,
        BOOL_OR(map_med < 70 AND prev_med < 70 AND hr - prev_hr <= 2) AS map_lt70_sustained
    FROM mh GROUP BY stay_id
)
SELECT c.stay_id, a.ne_epi_max, m.mbp_min_valid, m.map_lt70_sustained,
    COALESCE(ms.iabp_d1 OR ms.ecmo_d1, FALSE) AS mcs_d1,
    CASE WHEN COALESCE(ms.iabp_d1 OR ms.ecmo_d1, FALSE) THEN 4
         WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
         WHEN COALESCE(m.map_lt70_sustained, FALSE) THEN 1 ELSE 0 END AS cv_sofa2,
    CASE WHEN COALESCE(ms.iabp_d1 OR ms.ecmo_d1, FALSE) THEN 4
         WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
         WHEN m.mbp_min_valid < 70 THEN 1 ELSE 0 END AS cv_sofa2_singlemin
FROM sofa2_neuro.cohort c
LEFT JOIN agg a ON a.stay_id = c.stay_id
LEFT JOIN map m ON m.stay_id = c.stay_id
LEFT JOIN sofa2_neuro.mech_support_d1 ms ON ms.stay_id = c.stay_id;

-- ---------------------------------------------------------------------
-- 3) 肾
--    尿量：UrineCAD（留置导尿）、耻骨上、肾造瘘、输尿管支架为“导尿管类”；自主排尿、失禁、UrineUP 为非导尿管类
--    尿量可靠性：同 MIMIC，第 1 天导尿管类记录 ≥ 50%
--    滚动窗口与覆盖要求同 eICU；RRT：流程 CVVH（12465）/ Hemodialyse（16363）与第 1 天重叠
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.uo_rows;
CREATE TABLE sofa2_neuro.uo_rows AS
SELECT stay_id, off, v AS ml, (itemid IN (8794, 8796, 10743, 10745, 19921, 19922)) AS cath
FROM sofa2_neuro.num_c
WHERE nm = 'urine' AND v >= 0 AND v < 5000 AND off BETWEEN -360 AND 2880;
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
    WHERE p.labname = 'ph' AND p.v <= 7.20 AND p.off >= 0
      AND EXISTS (SELECT 1 FROM sofa2_neuro.lab_c h WHERE h.stay_id = p.stay_id
                  AND h.labname = 'hco3' AND h.v <= 12 AND h.off BETWEEN p.off - 60 AND p.off + 60)
    GROUP BY p.stay_id
),
rrt AS (
    SELECT DISTINCT p.admissionid AS stay_id, 1 AS rrt_d1
    FROM public.processitems p JOIN sofa2_neuro.cohort c ON c.stay_id = p.admissionid
    WHERE p.itemid IN (12465, 16363) AND (p.start - c.admittedat) < 86400000 AND (p.stop - c.admittedat) > 0
),
k0 AS (
    SELECT c.stay_id, l.creatinine_max, COALESCE(r.rrt_d1, 0) AS rrt_d1,
        (l.potassium_max >= 6.0 OR COALESCE(a.acidosis, 0) = 1) IS TRUE AS rrt_metabolic,
        COALESCE(s.n_cath >= 0.5 * s.n_uo, FALSE) AS uo_reliable,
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
        MAX(v) FILTER (WHERE labname = 'bilirubin' AND off >= 0) AS bilirubin_max,
        MIN(v) FILTER (WHERE labname = 'platelets' AND off >= 0) AS platelets_min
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
    r.resp_source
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

-- ---------------------------------------------------------------------
-- 5) SOFA-1 对照（同 eICU 15_sofa1.sql 的定义）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sofa1_day1;
CREATE TABLE sofa2_neuro.sofa1_day1 AS
WITH pf AS (
    SELECT p.stay_id, p.v / COALESCE(
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off + 15 ORDER BY ABS(r.off - p.off), r.fio2 DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC, r.fio2 DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off LIMIT 1)) AS pf,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = p.stay_id AND s.kind = 'invasive'
                AND p.off BETWEEN s.start_off AND s.end_off) AS vent
    FROM sofa2_neuro.lab_c p
    WHERE p.labname = 'pao2' AND p.off >= 0 AND p.off < 1440 AND p.v BETWEEN 20 AND 800
),
resp AS (
    SELECT stay_id, MAX(CASE WHEN pf < 100 AND vent THEN 4 WHEN pf < 200 AND vent THEN 3
                             WHEN pf < 300 THEN 2 WHEN pf < 400 THEN 1 ELSE 0 END) AS resp
    FROM pf WHERE pf IS NOT NULL GROUP BY stay_id
),
lab AS (
    SELECT stay_id,
        MAX(v) FILTER (WHERE labname = 'bilirubin'  AND off >= 0) AS bili,
        MIN(v) FILTER (WHERE labname = 'platelets'  AND off >= 0) AS plt,
        MAX(v) FILTER (WHERE labname = 'creatinine' AND off >= 0) AS cr
    FROM sofa2_neuro.lab_c GROUP BY stay_id
),
vaso AS (
    SELECT stay_id,
        MAX(dose) FILTER (WHERE drug = 'ne')   AS ne,
        MAX(dose) FILTER (WHERE drug = 'epi')  AS epi,
        MAX(dose) FILTER (WHERE drug = 'dopa') AS dopa,
        BOOL_OR(drug = 'dobu')                 AS dobu
    FROM sofa2_neuro.vaso_q WHERE start_off < 1440 AND end_off > 0 GROUP BY stay_id
),
map AS (SELECT stay_id, MIN(map_min) AS map_min FROM sofa2_neuro.vital_hr GROUP BY stay_id),
uo AS (SELECT stay_id, SUM(ml) AS uo_24h FROM sofa2_neuro.uo_rows WHERE off >= 0 AND off < 1440 GROUP BY stay_id),
gcs AS (
    SELECT stay_id, MIN(CASE WHEN sedated OR verbal_na THEN 15 ELSE gcs_raw END) AS gcs_min
    FROM sofa2_neuro.gcs_obs WHERE off >= 0 AND off < 1440 GROUP BY stay_id
)
SELECT c.stay_id,
    COALESCE(r.resp, 0) AS resp_sofa1,
    CASE WHEN l.plt IS NULL THEN 0 WHEN l.plt < 20 THEN 4 WHEN l.plt < 50 THEN 3
         WHEN l.plt < 100 THEN 2 WHEN l.plt < 150 THEN 1 ELSE 0 END AS coag_sofa1,
    CASE WHEN l.bili IS NULL THEN 0 WHEN l.bili >= 12 THEN 4 WHEN l.bili >= 6 THEN 3
         WHEN l.bili >= 2 THEN 2 WHEN l.bili >= 1.2 THEN 1 ELSE 0 END AS liver_sofa1,
    CASE WHEN v.ne > 0.1 OR v.epi > 0.1 OR v.dopa > 15 THEN 4
         WHEN v.ne > 0 OR v.epi > 0 OR v.dopa > 5 THEN 3
         WHEN v.dopa > 0 OR v.dobu THEN 2
         WHEN m.map_min < 70 THEN 1 ELSE 0 END AS cv_sofa1,
    CASE WHEN l.cr >= 5 OR u.uo_24h < 200 THEN 4
         WHEN l.cr >= 3.5 OR u.uo_24h < 500 THEN 3
         WHEN l.cr >= 2 THEN 2 WHEN l.cr >= 1.2 THEN 1 ELSE 0 END AS renal_sofa1,
    CASE WHEN g.gcs_min IS NULL THEN 0 WHEN g.gcs_min < 6 THEN 4 WHEN g.gcs_min < 10 THEN 3
         WHEN g.gcs_min < 13 THEN 2 WHEN g.gcs_min < 15 THEN 1 ELSE 0 END AS cns_sofa1
FROM sofa2_neuro.cohort c
LEFT JOIN resp r ON r.stay_id = c.stay_id
LEFT JOIN lab  l ON l.stay_id = c.stay_id
LEFT JOIN vaso v ON v.stay_id = c.stay_id
LEFT JOIN map  m ON m.stay_id = c.stay_id
LEFT JOIN uo   u ON u.stay_id = c.stay_id
LEFT JOIN gcs  g ON g.stay_id = c.stay_id;
ALTER TABLE sofa2_neuro.sofa1_day1 ADD COLUMN sofa1_total INT;
UPDATE sofa2_neuro.sofa1_day1 SET sofa1_total = resp_sofa1 + coag_sofa1 + liver_sofa1 + cv_sofa1 + renal_sofa1 + cns_sofa1;
