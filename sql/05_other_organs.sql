-- =====================================================================
-- 05_other_organs.sql  SOFA-2 其余 5 个器官 + 总分（入 ICU 第 1 天）
-- 依据：Moreno et al. JAMA Netw Open 2025;8(10):e2545040, Table 3 及脚注
-- 第 1 天缺失值一律计 0 分（脚注 b），并保留缺失标记供多重插补的敏感性分析
-- 输出：sofa2_neuro.resp_day1, cv_day1, kidney_day1, sofa2_day1
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) 工具表：第 1 天窗口、高级呼吸支持时间段、机械循环支持/ECMO
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.win;
CREATE TABLE sofa2_neuro.win AS
SELECT stay_id, subject_id, hadm_id, icu_intime AS t0, icu_intime + INTERVAL '24 hour' AS t1
FROM sofa2_neuro.cohort;
CREATE INDEX ON sofa2_neuro.win (stay_id);
CREATE INDEX ON sofa2_neuro.win (hadm_id);

-- 一次性抽取第 1 天（前推 4 h）需要的 chartevents，并建索引
-- （原库 chartevents 没有 stay_id/itemid 索引，相关子查询会反复全表扫描）
--   220277 SpO2；223835 FiO2；机械支持：224660/229270/229268 ECMO，224322 IABP，
--   228154/229671 Impella，229254 LVAD
DROP TABLE IF EXISTS sofa2_neuro.ce_d1;
CREATE TABLE sofa2_neuro.ce_d1 AS
SELECT ce.stay_id, ce.itemid, ce.charttime, ce.valuenum, ce.value
FROM mimiciv_icu.chartevents ce
JOIN sofa2_neuro.win w
  ON w.stay_id = ce.stay_id
 AND ce.charttime >= w.t0 - INTERVAL '4 hour' AND ce.charttime < w.t1
WHERE ce.itemid IN (220277, 223835, 224660, 229270, 229268, 224322, 228154, 229671, 229254);
CREATE INDEX ON sofa2_neuro.ce_d1 (stay_id, itemid, charttime);

DROP TABLE IF EXISTS sofa2_neuro.bg_d1;
CREATE TABLE sofa2_neuro.bg_d1 AS
SELECT w.stay_id, b.*
FROM mimiciv_derived.bg b
JOIN sofa2_neuro.win w
  ON w.hadm_id = b.hadm_id AND b.charttime >= w.t0 AND b.charttime < w.t1;
CREATE INDEX ON sofa2_neuro.bg_d1 (stay_id);

DROP TABLE IF EXISTS sofa2_neuro.o2_d1;
CREATE TABLE sofa2_neuro.o2_d1 AS
SELECT o.stay_id, o.charttime, o.o2_flow
FROM mimiciv_derived.oxygen_delivery o
JOIN sofa2_neuro.win w
  ON w.stay_id = o.stay_id
 AND o.charttime >= w.t0 - INTERVAL '4 hour' AND o.charttime < w.t1
WHERE o.o2_flow IS NOT NULL;
CREATE INDEX ON sofa2_neuro.o2_d1 (stay_id, charttime);

DROP TABLE IF EXISTS sofa2_neuro.vent_c;
CREATE TABLE sofa2_neuro.vent_c AS
SELECT v.* FROM mimiciv_derived.ventilation v
JOIN sofa2_neuro.win w ON w.stay_id = v.stay_id;
CREATE INDEX ON sofa2_neuro.vent_c (stay_id);

-- 脚注 g：高级呼吸支持 = HFNC、CPAP、BiPAP/NIV、有创通气（含气切）
DROP TABLE IF EXISTS sofa2_neuro.adv_resp;
CREATE TABLE sofa2_neuro.adv_resp AS
SELECT v.stay_id, v.starttime, v.endtime
FROM sofa2_neuro.vent_c v
WHERE v.ventilation_status IN ('InvasiveVent', 'Tracheostomy', 'NonInvasiveVent', 'HFNC');
CREATE INDEX ON sofa2_neuro.adv_resp (stay_id);

-- 机械支持：ECMO（224660 ECMO, 229270 ECMO 流量, 229268 回路构型），
--          IABP（224322 IABP Mean），Impella（228154 / 229671 流量），LVAD（229254 流量）
DROP TABLE IF EXISTS sofa2_neuro.mech_support_d1;
CREATE TABLE sofa2_neuro.mech_support_d1 AS
SELECT w.stay_id,
    MAX(CASE WHEN ce.itemid IN (224660, 229270, 229268) THEN 1 ELSE 0 END) AS ecmo_any,
    MAX(CASE WHEN ce.itemid = 229268 AND ce.value ~* 'V-?A' THEN 1 ELSE 0 END) AS ecmo_va,
    MAX(CASE WHEN ce.itemid IN (224322, 228154, 229671, 229254) THEN 1 ELSE 0 END) AS mcs_device
FROM sofa2_neuro.win w
JOIN sofa2_neuro.ce_d1 ce
  ON ce.stay_id = w.stay_id
 AND ce.charttime >= w.t0 AND ce.charttime < w.t1
 AND ce.itemid IN (224660, 229270, 229268, 224322, 228154, 229671, 229254)
GROUP BY w.stay_id;

-- ---------------------------------------------------------------------
-- 1) 呼吸
--    PaO2:FiO2  0 >300；1 ≤300；2 ≤225；3 ≤150 且高级呼吸支持；4 ≤75 且高级呼吸支持 或 ECMO
--    无高级呼吸支持者最高 2 分（脚注 h；研究数据无法判断“治疗上限”，按最高 2 分处理）
--    SpO2:FiO2 仅在第 1 天无 PaO2:FiO2 且 SpO2 < 98% 时使用（脚注 f）：
--               0 >300；1 ≤300；2 ≤250；3 ≤200 且支持；4 ≤120 且支持 或 ECMO
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.resp_day1;
CREATE TABLE sofa2_neuro.resp_day1 AS
WITH pf AS (
    SELECT b.stay_id, b.charttime, b.pao2fio2ratio AS pf,
        EXISTS (SELECT 1 FROM sofa2_neuro.adv_resp a
                WHERE a.stay_id = b.stay_id
                  AND b.charttime >= a.starttime AND b.charttime <= a.endtime) AS adv
    FROM sofa2_neuro.bg_d1 b
    WHERE b.specimen = 'ART.'
      AND b.pao2fio2ratio IS NOT NULL AND b.pao2fio2ratio > 0
),
pf_pts AS (
    SELECT stay_id, COUNT(*) AS n_pf, MIN(pf) AS pf_min,
        MAX(CASE
            WHEN pf <= 75  AND adv THEN 4
            WHEN pf <= 150 AND adv THEN 3
            WHEN pf <= 225 THEN 2
            WHEN pf <= 300 THEN 1
            ELSE 0 END) AS pts_pf
    FROM pf GROUP BY stay_id
),
spo2 AS (   -- SpO2 < 98%（220277）
    SELECT w.stay_id, ce.charttime, ce.valuenum AS spo2
    FROM sofa2_neuro.win w
    JOIN sofa2_neuro.ce_d1 ce
      ON ce.stay_id = w.stay_id AND ce.itemid = 220277
     AND ce.charttime >= w.t0 AND ce.charttime < w.t1
    WHERE ce.valuenum > 0 AND ce.valuenum < 98
      AND NOT EXISTS (SELECT 1 FROM pf_pts p WHERE p.stay_id = w.stay_id)
),
sf AS (
    SELECT s.stay_id, s.charttime, s.spo2,
        -- FiO2：4 h 内的记录值（223835，% 或小数）；无记录且当时无任何吸氧 -> 0.21；
        --       有鼻导管等吸氧但无 FiO2 -> 0.21 + 0.04 × 氧流量（L/min），上限 0.60
        COALESCE(
            (SELECT CASE WHEN ce.valuenum > 1 THEN ce.valuenum / 100.0 ELSE ce.valuenum END
             FROM sofa2_neuro.ce_d1 ce
             WHERE ce.stay_id = s.stay_id AND ce.itemid = 223835
               AND ce.charttime <= s.charttime AND ce.charttime > s.charttime - INTERVAL '4 hour'
               AND ce.valuenum BETWEEN 0.21 AND 100
             ORDER BY ce.charttime DESC LIMIT 1),
            (SELECT LEAST(0.60, 0.21 + 0.04 * o.o2_flow)
             FROM sofa2_neuro.o2_d1 o
             WHERE o.stay_id = s.stay_id
               AND o.charttime <= s.charttime AND o.charttime > s.charttime - INTERVAL '4 hour'
             ORDER BY o.charttime DESC LIMIT 1),
            CASE WHEN NOT EXISTS (SELECT 1 FROM sofa2_neuro.vent_c v
                                  WHERE v.stay_id = s.stay_id
                                    AND s.charttime >= v.starttime AND s.charttime <= v.endtime
                                    AND v.ventilation_status <> 'None')
                 THEN 0.21 END
        ) AS fio2,
        EXISTS (SELECT 1 FROM sofa2_neuro.adv_resp a
                WHERE a.stay_id = s.stay_id
                  AND s.charttime >= a.starttime AND s.charttime <= a.endtime) AS adv
    FROM spo2 s
),
sf_pts AS (
    SELECT stay_id, COUNT(*) AS n_sf, MIN(spo2 / fio2) AS sf_min,
        MAX(CASE
            WHEN spo2 / fio2 <= 120 AND adv THEN 4
            WHEN spo2 / fio2 <= 200 AND adv THEN 3
            WHEN spo2 / fio2 <= 250 THEN 2
            WHEN spo2 / fio2 <= 300 THEN 1
            ELSE 0 END) AS pts_sf
    FROM sf WHERE fio2 IS NOT NULL
    GROUP BY stay_id
)
SELECT w.stay_id,
    p.n_pf, p.pf_min, s.n_sf, s.sf_min,
    COALESCE(m.ecmo_any, 0) AS ecmo_any,
    EXISTS (SELECT 1 FROM sofa2_neuro.adv_resp a
            WHERE a.stay_id = w.stay_id AND a.starttime < w.t1 AND a.endtime > w.t0) AS adv_resp_d1,
    CASE WHEN p.n_pf IS NOT NULL THEN 'PF' WHEN s.n_sf IS NOT NULL THEN 'SF' ELSE 'missing' END AS resp_source,
    CASE WHEN COALESCE(m.ecmo_any, 0) = 1 THEN 4
         ELSE COALESCE(p.pts_pf, s.pts_sf, 0) END AS resp_sofa2
FROM sofa2_neuro.win w
LEFT JOIN pf_pts p ON p.stay_id = w.stay_id
LEFT JOIN sf_pts s ON s.stay_id = w.stay_id
LEFT JOIN sofa2_neuro.mech_support_d1 m ON m.stay_id = w.stay_id;

-- ---------------------------------------------------------------------
-- 2) 心血管
--    0 MAP ≥70 无升压/正性肌力药；1 MAP <70 无药
--    2 NE+E ≤0.2 或任何剂量其他升压/正性肌力药
--    3 NE+E >0.2–0.4，或 NE+E ≤0.2 合用其他药
--    4 NE+E >0.4，或 NE+E >0.2–0.4 合用其他药，或机械循环支持（含 VA-ECMO）
--    多巴胺单用：≤20 → 2；>20–40 → 3；>40 → 4（脚注 l）
--    只计持续输注 ≥1 h 的药物（脚注 j）
--    注：mimic-code 的 norepinephrine 剂量按记录值（μg/kg/min）使用，未做盐/碱基换算（脚注 k）
--        血管紧张素 II 未纳入（mimic-code vasoactive_agent 不含，神经重症中极少用）
-- ---------------------------------------------------------------------
-- MAP 去伪差（心血管 1 分“MAP < 70 且无药”）
--   有效读数：MAP 20–200 mmHg；且若同时有收缩压/舒张压，要求 SBP > DBP 且脉压 ≥ 10（排除波形阻尼/冲洗伪差）
--   主分析：连续 ≥ 2 次有效读数 < 70，且两次间隔 ≤ 2 h（持续低血压）
--   敏感性分析：保留原始做法，24 h 内单次最低 MAP < 70（cv_sofa2_singlemin）
DROP TABLE IF EXISTS sofa2_neuro.map_d1;
CREATE TABLE sofa2_neuro.map_d1 AS
SELECT v.stay_id, v.charttime, v.sbp, v.dbp, v.mbp
FROM mimiciv_derived.vitalsign v
JOIN sofa2_neuro.win w
  ON w.stay_id = v.stay_id AND v.charttime >= w.t0 AND v.charttime < w.t1
WHERE v.mbp IS NOT NULL;
CREATE INDEX ON sofa2_neuro.map_d1 (stay_id, charttime);

DROP TABLE IF EXISTS sofa2_neuro.map_summary_d1;
CREATE TABLE sofa2_neuro.map_summary_d1 AS
WITH valid AS (
    SELECT stay_id, charttime, mbp
    FROM sofa2_neuro.map_d1
    WHERE mbp BETWEEN 20 AND 200
      AND NOT (sbp IS NOT NULL AND dbp IS NOT NULL AND (sbp <= dbp OR sbp - dbp < 10))
),
l AS (
    SELECT stay_id, charttime, mbp,
        LAG(mbp)       OVER (PARTITION BY stay_id ORDER BY charttime) AS prev_mbp,
        LAG(charttime) OVER (PARTITION BY stay_id ORDER BY charttime) AS prev_t
    FROM valid
)
SELECT stay_id,
    COUNT(*)                                   AS n_map_valid,
    MIN(mbp)                                   AS mbp_min_valid,
    COUNT(*) FILTER (WHERE mbp < 70)           AS n_map_lt70,
    COALESCE(BOOL_OR(mbp < 70 AND prev_mbp < 70
                     AND charttime - prev_t <= INTERVAL '2 hour'), FALSE) AS map_lt70_sustained
FROM l
GROUP BY stay_id;

DROP TABLE IF EXISTS sofa2_neuro.cv_day1;
CREATE TABLE sofa2_neuro.cv_day1 AS
WITH seg AS (   -- 与第 1 天重叠的血管活性药时间段
    SELECT va.*
    FROM mimiciv_derived.vasoactive_agent va
    JOIN sofa2_neuro.win w ON w.stay_id = va.stay_id
),
long_drug AS (  -- 每种药物的连续输注段，只保留 ≥ 1 h 的
    SELECT stay_id, drug, MIN(starttime) AS ep_start, MAX(endtime) AS ep_end
    FROM (
        SELECT stay_id, drug, starttime, endtime,
            SUM(new_ep) OVER (PARTITION BY stay_id, drug ORDER BY starttime) AS ep
        FROM (
            SELECT stay_id, drug, starttime, endtime,
                CASE WHEN LAG(endtime) OVER (PARTITION BY stay_id, drug ORDER BY starttime) >= starttime
                     THEN 0 ELSE 1 END AS new_ep
            FROM (
                SELECT stay_id, starttime, endtime, d.drug
                FROM seg
                CROSS JOIN LATERAL (VALUES
                    ('ne',   norepinephrine), ('epi',  epinephrine), ('dopa', dopamine),
                    ('phen', phenylephrine),  ('vaso', vasopressin), ('dobu', dobutamine),
                    ('milr', milrinone)) d(drug, dose)
                WHERE d.dose > 0
            ) x
        ) y
    ) z
    GROUP BY stay_id, drug, ep
    HAVING MAX(endtime) - MIN(starttime) >= INTERVAL '1 hour'
),
seg_q AS (   -- 每个时间段里只保留“属于 ≥1 h 输注”的药物
    SELECT s.stay_id, s.starttime, s.endtime,
        CASE WHEN EXISTS (SELECT 1 FROM long_drug l WHERE l.stay_id = s.stay_id AND l.drug = 'ne'
                          AND s.starttime >= l.ep_start AND s.starttime < l.ep_end) THEN COALESCE(s.norepinephrine, 0) ELSE 0 END AS ne,
        CASE WHEN EXISTS (SELECT 1 FROM long_drug l WHERE l.stay_id = s.stay_id AND l.drug = 'epi'
                          AND s.starttime >= l.ep_start AND s.starttime < l.ep_end) THEN COALESCE(s.epinephrine, 0) ELSE 0 END AS epi,
        CASE WHEN EXISTS (SELECT 1 FROM long_drug l WHERE l.stay_id = s.stay_id AND l.drug = 'dopa'
                          AND s.starttime >= l.ep_start AND s.starttime < l.ep_end) THEN COALESCE(s.dopamine, 0) ELSE 0 END AS dopa,
        (EXISTS (SELECT 1 FROM long_drug l WHERE l.stay_id = s.stay_id AND l.drug IN ('phen', 'vaso', 'dobu', 'milr')
                 AND s.starttime >= l.ep_start AND s.starttime < l.ep_end)) AS other_nondopa
    FROM seg s
    JOIN sofa2_neuro.win w ON w.stay_id = s.stay_id
    WHERE s.starttime < w.t1 AND s.endtime > w.t0
),
seg_pts AS (
    SELECT stay_id, ne + epi AS ne_epi, dopa, other_nondopa,
        CASE
            -- 多巴胺单用
            WHEN ne + epi = 0 AND NOT other_nondopa AND dopa > 0 THEN
                CASE WHEN dopa > 40 THEN 4 WHEN dopa > 20 THEN 3 ELSE 2 END
            WHEN ne + epi > 0.4 THEN 4
            WHEN ne + epi > 0.2 AND (other_nondopa OR dopa > 0) THEN 4
            WHEN ne + epi > 0.2 THEN 3
            WHEN ne + epi > 0   AND (other_nondopa OR dopa > 0) THEN 3
            WHEN ne + epi > 0 THEN 2
            WHEN other_nondopa OR dopa > 0 THEN 2
            ELSE 0
        END AS pts
    FROM seg_q
),
agg AS (
    SELECT stay_id, MAX(ne_epi) AS ne_epi_max, MAX(pts) AS pts_drug
    FROM seg_pts GROUP BY stay_id
)
SELECT w.stay_id,
    a.ne_epi_max,
    v.mbp_min AS mbp_min_raw, ms.mbp_min_valid, ms.n_map_valid, ms.n_map_lt70, ms.map_lt70_sustained,
    COALESCE(m.mcs_device, 0) AS mcs_device, COALESCE(m.ecmo_va, 0) AS ecmo_va,
    -- 主分析：去伪差 + 持续低血压
    CASE
        WHEN COALESCE(m.mcs_device, 0) = 1 OR COALESCE(m.ecmo_va, 0) = 1 THEN 4
        WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
        WHEN COALESCE(ms.map_lt70_sustained, FALSE) THEN 1
        ELSE 0
    END AS cv_sofa2,
    -- 敏感性分析：原始单次最低 MAP
    CASE
        WHEN COALESCE(m.mcs_device, 0) = 1 OR COALESCE(m.ecmo_va, 0) = 1 THEN 4
        WHEN COALESCE(a.pts_drug, 0) > 0 THEN a.pts_drug
        WHEN v.mbp_min < 70 THEN 1
        ELSE 0
    END AS cv_sofa2_singlemin
FROM sofa2_neuro.win w
LEFT JOIN agg a ON a.stay_id = w.stay_id
LEFT JOIN mimiciv_derived.first_day_vitalsign v ON v.stay_id = w.stay_id
LEFT JOIN sofa2_neuro.map_summary_d1 ms ON ms.stay_id = w.stay_id
LEFT JOIN sofa2_neuro.mech_support_d1 m ON m.stay_id = w.stay_id;

-- ---------------------------------------------------------------------
-- 3) 肾
--    0 Cr ≤1.20；1 Cr ≤2.0 或 UO <0.5 mL/kg/h 6–12 h；2 Cr ≤3.50 或 UO <0.5 ≥12 h；
--    3 Cr >3.50 或 UO <0.3 ≥24 h 或无尿 ≥12 h；
--    4 正在接受 RRT（含慢性透析）或符合 RRT 指征：
--      (Cr >1.2 或 UO <0.3 mL/kg/h >6 h) 且 (K ≥6.0 或 [pH ≤7.20 且 HCO3 ≤12])
--    注：无法区分“非肾性原因 RRT”（脚注 o），按 RRT 计
--
--    尿量可靠性（主分析）：第 1 天 ≥50% 的尿量记录来自留置/持续收集装置
--      （Foley 226559、耻骨上 226563、外接尿套 226561、回肠导管 226584、肾造瘘 226564/226565）
--      才使用尿量标准；未插尿管者（自主排尿 Void、间歇导尿等）漏记多，尿量按缺失处理
--      -> 肾脏评分只看肌酐和 RRT（缺失计 0 分，脚注 b）
--    敏感性分析：kidney_sofa2_alluo 对所有患者使用尿量标准（原始做法）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.uo_src_d1;
CREATE TABLE sofa2_neuro.uo_src_d1 AS
SELECT w.stay_id,
    COUNT(*) AS n_uo,
    COUNT(*) FILTER (WHERE o.itemid IN (226559, 226563, 226561, 226584, 226564, 226565)) AS n_cath,
    COUNT(*) FILTER (WHERE o.itemid = 226560) AS n_void,
    SUM(o.value) AS uo_total_ml
FROM sofa2_neuro.win w
JOIN mimiciv_icu.outputevents o
  ON o.stay_id = w.stay_id AND o.charttime >= w.t0 AND o.charttime < w.t1
WHERE o.itemid IN (226559, 226560, 226561, 226584, 226563, 226564, 226565, 226567,
                   226557, 226558, 227489, 226627, 226631, 226566)
GROUP BY w.stay_id;
CREATE INDEX ON sofa2_neuro.uo_src_d1 (stay_id);

DROP TABLE IF EXISTS sofa2_neuro.kidney_day1;
CREATE TABLE sofa2_neuro.kidney_day1 AS
WITH uo AS (
    SELECT w.stay_id,
        MAX(CASE WHEN k.uo_tm_6hr  >= 6  AND k.uo_rt_6hr  < 0.5 THEN 1 ELSE 0 END) AS uo_lt05_6h,
        MAX(CASE WHEN k.uo_tm_12hr >= 12 AND k.uo_rt_12hr < 0.5 THEN 1 ELSE 0 END) AS uo_lt05_12h,
        MAX(CASE WHEN k.uo_tm_24hr >= 24 AND k.uo_rt_24hr < 0.3 THEN 1 ELSE 0 END) AS uo_lt03_24h,
        MAX(CASE WHEN k.uo_tm_12hr >= 12 AND k.urineoutput_12hr = 0 THEN 1 ELSE 0 END) AS anuria_12h,
        MAX(CASE WHEN k.uo_tm_6hr  >= 6  AND k.uo_rt_6hr  < 0.3 THEN 1 ELSE 0 END) AS uo_lt03_6h
    FROM sofa2_neuro.win w
    JOIN mimiciv_derived.kdigo_uo k
      ON k.stay_id = w.stay_id AND k.charttime >= w.t0 AND k.charttime < w.t1
    GROUP BY w.stay_id
),
rrt AS (
    SELECT w.stay_id, 1 AS rrt_d1
    FROM sofa2_neuro.win w
    JOIN mimiciv_derived.rrt r
      ON r.stay_id = w.stay_id AND r.charttime >= w.t0 AND r.charttime < w.t1
    WHERE r.dialysis_active = 1
    GROUP BY w.stay_id
),
acid AS (
    SELECT w.stay_id,
        MAX(CASE WHEN b.potassium >= 6.0 THEN 1 ELSE 0 END) AS k_ge6_bg,
        MAX(CASE WHEN b.ph <= 7.20 AND b.bicarbonate <= 12 THEN 1 ELSE 0 END) AS acidosis_bg
    FROM sofa2_neuro.win w
    JOIN sofa2_neuro.bg_d1 b ON b.stay_id = w.stay_id
    GROUP BY w.stay_id
),
k0 AS (
    SELECT w.stay_id,
        l.creatinine_max,
        COALESCE(r.rrt_d1, 0) AS rrt_d1,
        (l.potassium_max >= 6.0 OR COALESCE(a.k_ge6_bg, 0) = 1 OR COALESCE(a.acidosis_bg, 0) = 1) IS TRUE AS rrt_metabolic,
        COALESCE(us.n_cath >= 0.5 * us.n_uo, FALSE) AS uo_reliable,
        us.n_uo, us.n_cath, us.n_void,
        COALESCE(u.uo_lt05_6h, 0) AS uo_lt05_6h, COALESCE(u.uo_lt05_12h, 0) AS uo_lt05_12h,
        COALESCE(u.uo_lt03_24h, 0) AS uo_lt03_24h, COALESCE(u.anuria_12h, 0) AS anuria_12h,
        COALESCE(u.uo_lt03_6h, 0) AS uo_lt03_6h
    FROM sofa2_neuro.win w
    LEFT JOIN mimiciv_derived.first_day_lab l ON l.stay_id = w.stay_id
    LEFT JOIN uo   u ON u.stay_id = w.stay_id
    LEFT JOIN rrt  r ON r.stay_id = w.stay_id
    LEFT JOIN acid a ON a.stay_id = w.stay_id
    LEFT JOIN sofa2_neuro.uo_src_d1 us ON us.stay_id = w.stay_id
),
k1 AS (   -- 主分析：尿量不可靠者，尿量标记一律置 0
    SELECT k0.*,
        CASE WHEN uo_reliable THEN uo_lt05_6h  ELSE 0 END AS g_uo6,
        CASE WHEN uo_reliable THEN uo_lt05_12h ELSE 0 END AS g_uo12,
        CASE WHEN uo_reliable THEN GREATEST(uo_lt03_24h, anuria_12h) ELSE 0 END AS g_uo24,
        CASE WHEN uo_reliable THEN uo_lt03_6h  ELSE 0 END AS g_uo03_6
    FROM k0
)
SELECT stay_id, creatinine_max, rrt_d1, rrt_metabolic, uo_reliable, n_uo, n_cath, n_void,
    uo_lt05_6h, uo_lt05_12h, uo_lt03_24h, anuria_12h, uo_lt03_6h,
    ((creatinine_max > 1.2 OR g_uo03_6 = 1) AND rrt_metabolic) IS TRUE AS rrt_criteria,
    -- 主分析
    CASE
        WHEN rrt_d1 = 1 THEN 4
        WHEN ((creatinine_max > 1.2 OR g_uo03_6 = 1) AND rrt_metabolic) IS TRUE THEN 4
        WHEN creatinine_max > 3.5 OR g_uo24 = 1 THEN 3
        WHEN creatinine_max > 2.0 OR g_uo12 = 1 THEN 2
        WHEN creatinine_max > 1.2 OR g_uo6  = 1 THEN 1
        ELSE 0
    END AS kidney_sofa2,
    -- 敏感性分析：所有患者都用尿量标准
    CASE
        WHEN rrt_d1 = 1 THEN 4
        WHEN ((creatinine_max > 1.2 OR uo_lt03_6h = 1) AND rrt_metabolic) IS TRUE THEN 4
        WHEN creatinine_max > 3.5 OR uo_lt03_24h = 1 OR anuria_12h = 1 THEN 3
        WHEN creatinine_max > 2.0 OR uo_lt05_12h = 1 THEN 2
        WHEN creatinine_max > 1.2 OR uo_lt05_6h  = 1 THEN 1
        ELSE 0
    END AS kidney_sofa2_alluo
FROM k1;

-- ---------------------------------------------------------------------
-- 4) 总表：肝、凝血 + 各器官 + 总分（脑部用四种算法分别求总分）
--    肝    0 ≤1.20；1 ≤3.0；2 ≤6.0；3 ≤12.0；4 >12.0（总胆红素 mg/dL）
--    凝血  0 >150；1 ≤150；2 ≤100；3 ≤80；4 ≤50（血小板 ×10^3/μL）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sofa2_day1;
CREATE TABLE sofa2_neuro.sofa2_day1 AS
SELECT c.stay_id,
    b.brain_sofa2_a, b.brain_sofa2_b, b.brain_sofa2_c, b.brain_sofa2_d, b.brain_sofa2_e,
    r.resp_sofa2, v.cv_sofa2, v.cv_sofa2_singlemin,
    CASE WHEN l.bilirubin_total_max IS NULL THEN 0
         WHEN l.bilirubin_total_max <= 1.2 THEN 0 WHEN l.bilirubin_total_max <= 3.0 THEN 1
         WHEN l.bilirubin_total_max <= 6.0 THEN 2 WHEN l.bilirubin_total_max <= 12.0 THEN 3
         ELSE 4 END AS liver_sofa2,
    k.kidney_sofa2, k.kidney_sofa2_alluo, k.uo_reliable,
    CASE WHEN l.platelets_min IS NULL THEN 0
         WHEN l.platelets_min > 150 THEN 0 WHEN l.platelets_min > 100 THEN 1
         WHEN l.platelets_min > 80  THEN 2 WHEN l.platelets_min > 50  THEN 3
         ELSE 4 END AS hemostasis_sofa2,
    -- 缺失标记
    (l.bilirubin_total_max IS NULL) AS miss_bilirubin,
    (l.platelets_min IS NULL)       AS miss_platelets,
    (l.creatinine_max IS NULL)      AS miss_creatinine,
    (r.resp_source = 'missing')     AS miss_resp,
    r.resp_source,
    -- SOFA-1 对照（mimic-code）
    f.sofa AS sofa1_total, f.respiration AS resp_sofa1, f.cardiovascular AS cv_sofa1,
    f.liver AS liver_sofa1, f.renal AS kidney_sofa1, f.coagulation AS coag_sofa1, f.cns AS cns_sofa1
FROM sofa2_neuro.cohort c
JOIN sofa2_neuro.brain_day1   b ON b.stay_id = c.stay_id
JOIN sofa2_neuro.resp_day1    r ON r.stay_id = c.stay_id
JOIN sofa2_neuro.cv_day1      v ON v.stay_id = c.stay_id
JOIN sofa2_neuro.kidney_day1  k ON k.stay_id = c.stay_id
LEFT JOIN mimiciv_derived.first_day_lab  l ON l.stay_id = c.stay_id
LEFT JOIN mimiciv_derived.first_day_sofa f ON f.stay_id = c.stay_id;

ALTER TABLE sofa2_neuro.sofa2_day1
    ADD COLUMN sofa2_nonbrain INT,
    ADD COLUMN sofa2_total_a INT, ADD COLUMN sofa2_total_b INT,
    ADD COLUMN sofa2_total_c INT, ADD COLUMN sofa2_total_d INT, ADD COLUMN sofa2_total_e INT,
    ADD COLUMN sofa2_total_a_singlemap INT,   -- 敏感性分析：官方脑部 + 单次最低 MAP
    ADD COLUMN sofa2_total_a_alluo INT;       -- 敏感性分析：官方脑部 + 所有患者都用尿量标准
UPDATE sofa2_neuro.sofa2_day1 SET
    sofa2_nonbrain = resp_sofa2 + cv_sofa2 + liver_sofa2 + kidney_sofa2 + hemostasis_sofa2,
    sofa2_total_a_singlemap = brain_sofa2_a + resp_sofa2 + cv_sofa2_singlemin
                              + liver_sofa2 + kidney_sofa2 + hemostasis_sofa2,
    sofa2_total_a_alluo = brain_sofa2_a + resp_sofa2 + cv_sofa2
                          + liver_sofa2 + kidney_sofa2_alluo + hemostasis_sofa2;
UPDATE sofa2_neuro.sofa2_day1 SET
    sofa2_total_a = sofa2_nonbrain + brain_sofa2_a,
    sofa2_total_b = sofa2_nonbrain + brain_sofa2_b,
    sofa2_total_c = sofa2_nonbrain + brain_sofa2_c,
    sofa2_total_d = sofa2_nonbrain + brain_sofa2_d,
    sofa2_total_e = sofa2_nonbrain + brain_sofa2_e;
