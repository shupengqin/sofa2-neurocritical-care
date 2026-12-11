-- =====================================================================
-- eICU：12_support_sedation_brain.sql
-- 呼吸支持时间段、镇静时间段、谵妄用药、GCS 与 SOFA-2 脑部评分（A–E 五种算法，与 MIMIC 同定义）
-- 依赖 11_cohort.sql；抽取表：nc_gcs, inf_c, tx_c, rc_c, med_c（本脚本开头重建）
-- 时间单位：分钟（相对入 ICU），第 1 天 = [0, 1440)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) 医院是否记录输注药（infusiondrug）：没有记录的医院，镇静和升压药全部不可知
-- ---------------------------------------------------------------------
ALTER TABLE sofa2_neuro.cohort DROP COLUMN IF EXISTS hosp_infusion;
ALTER TABLE sofa2_neuro.cohort ADD COLUMN hosp_infusion BOOLEAN;
UPDATE sofa2_neuro.cohort c SET hosp_infusion = c.hospitalid IN (
    SELECT DISTINCT p.hospitalid FROM public.infusiondrug i JOIN public.patient p USING (patientunitstayid));

-- ---------------------------------------------------------------------
-- 1) 一次性抽取（原始大表多数没有 stay 索引）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.nc_gcs;
CREATE TABLE sofa2_neuro.nc_gcs AS
SELECT n.patientunitstayid AS stay_id, n.nursingchartoffset AS off,
       n.nursingchartcelltypevalname AS nm, n.nursingchartvalue AS val
FROM public.nursecharting n
JOIN sofa2_neuro.cohort c ON c.stay_id = n.patientunitstayid
WHERE n.nursingchartoffset BETWEEN -360 AND 5760
  AND n.nursingchartcelltypecat = 'Scores'
  AND n.nursingchartcelltypevallabel = 'Glasgow coma score';
-- 补充来源 1：医生体格检查（physicalexam）里的 GCS，转成与护理记录相同的格式后合并
--   路径形如 .../Neurologic/GCS/Eyes Score/3；“.../GCS/Score/unable to score due to meds” = 镇静中
INSERT INTO sofa2_neuro.nc_gcs (stay_id, off, nm, val)
SELECT p.patientunitstayid, p.physicalexamoffset,
    CASE WHEN p.physicalexampath ~ '/GCS/Eyes Score/[0-9]$'   THEN 'Eyes'
         WHEN p.physicalexampath ~ '/GCS/Verbal Score/[0-9]$' THEN 'Verbal'
         WHEN p.physicalexampath ~ '/GCS/Motor Score/[0-9]$'  THEN 'Motor'
         ELSE 'GCS Total' END,
    CASE WHEN p.physicalexampath ~ 'unable to score due to meds' THEN 'Unable to score due to medication'
         ELSE substring(p.physicalexampath FROM '([0-9])$') END
FROM public.physicalexam p
JOIN sofa2_neuro.cohort c ON c.stay_id = p.patientunitstayid
WHERE p.physicalexamoffset BETWEEN -360 AND 5760
  AND (p.physicalexampath ~ '/GCS/(Eyes|Verbal|Motor) Score/[0-9]$'
       OR p.physicalexampath ~ '/GCS/Score/unable to score due to meds');

-- 补充来源 2：APACHE 变量（apacheapsvar，第 1 天最差 GCS；meds = 1 表示因用药无法评估）
--   只用于第 1 天在以上两个来源中都没有任何 GCS 的患者，时间记为 720 分钟（第 1 天中点）
INSERT INTO sofa2_neuro.nc_gcs (stay_id, off, nm, val)
SELECT a.patientunitstayid, 720, x.nm, x.val
FROM public.apacheapsvar a
JOIN sofa2_neuro.cohort c ON c.stay_id = a.patientunitstayid
CROSS JOIN LATERAL (VALUES
    ('Eyes',   CASE WHEN a.meds = 1 THEN NULL ELSE a.eyes::text END),
    ('Verbal', CASE WHEN a.meds = 1 THEN NULL ELSE a.verbal::text END),
    ('Motor',  CASE WHEN a.meds = 1 THEN NULL ELSE a.motor::text END),
    ('GCS Total', CASE WHEN a.meds = 1 THEN 'Unable to score due to medication' END)
) x(nm, val)
WHERE x.val IS NOT NULL
  AND ((a.meds = 1) OR (a.eyes > 0 AND a.verbal > 0 AND a.motor > 0))
  AND NOT EXISTS (SELECT 1 FROM sofa2_neuro.nc_gcs g
                  WHERE g.stay_id = a.patientunitstayid AND g.off >= 0 AND g.off < 1440);

DROP TABLE IF EXISTS sofa2_neuro.inf_c;
CREATE TABLE sofa2_neuro.inf_c AS
SELECT i.patientunitstayid AS stay_id, i.infusionoffset AS off, i.drugname,
       CASE WHEN i.drugrate ~ '^[0-9]*\.?[0-9]+$' THEN i.drugrate::numeric END AS rate,
       CASE WHEN i.patientweight ~ '^[0-9]*\.?[0-9]+$' THEN i.patientweight::numeric END AS inf_weight
FROM public.infusiondrug i
JOIN sofa2_neuro.cohort c ON c.stay_id = i.patientunitstayid
WHERE i.infusionoffset BETWEEN -360 AND 5760;
CREATE INDEX ON sofa2_neuro.inf_c (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.tx_c;
CREATE TABLE sofa2_neuro.tx_c AS
SELECT t.patientunitstayid AS stay_id, t.treatmentoffset AS off, t.treatmentstring AS s
FROM public.treatment t
JOIN sofa2_neuro.cohort c ON c.stay_id = t.patientunitstayid
WHERE t.treatmentoffset BETWEEN -360 AND 5760;
CREATE INDEX ON sofa2_neuro.tx_c (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.rc_c;
CREATE TABLE sofa2_neuro.rc_c AS
SELECT r.patientunitstayid AS stay_id, r.respchartoffset AS off,
       r.respchartvaluelabel AS lab, r.respchartvalue AS val
FROM public.respiratorycharting r
JOIN sofa2_neuro.cohort c ON c.stay_id = r.patientunitstayid
WHERE r.respchartoffset BETWEEN -360 AND 5760;
CREATE INDEX ON sofa2_neuro.rc_c (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.med_c;
CREATE TABLE sofa2_neuro.med_c AS
SELECT m.patientunitstayid AS stay_id, m.drugstartoffset AS off, m.drugstopoffset AS stopoff,
       m.drugname, m.prn
FROM public.medication m
JOIN sofa2_neuro.cohort c ON c.stay_id = m.patientunitstayid
WHERE m.drugname ~* '(haloperidol|haldol|quetiapine|seroquel|olanzapine|zyprexa|risperidone|risperdal|ziprasidone|geodon|aripiprazole|abilify)'
  AND COALESCE(m.drugordercancelled, 'No') <> 'Yes';
CREATE INDEX ON sofa2_neuro.med_c (stay_id);

-- ---------------------------------------------------------------------
-- 2) 呼吸支持时间段
--    有创：呼吸机参数（设定潮气量、呼吸机频率、平台压、峰压、平均气道压、机器呼出潮气量/分钟通气量、
--          压力支持、压力控制）、O2 Device = Ventilator/ETT、treatment“mechanical ventilation”
--    无创/高流量：O2 Device = HFNC/BiPAP/CPAP，treatment“non-invasive ventilation”
--    证据时间点间隔 ≤ 8 h 合并为一段，段末 + 60 min
--    （eICU 没有明确的插管/拔管时间，这是近似，写进局限）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.resp_support;
CREATE TABLE sofa2_neuro.resp_support AS
WITH ev AS (
    SELECT stay_id, off, 'invasive' AS kind FROM sofa2_neuro.rc_c
    WHERE lab IN ('Tidal Volume (set)', 'Vent Rate', 'Plateau Pressure', 'Peak Insp. Pressure',
                  'Mean Airway Pressure', 'Exhaled TV (machine)', 'Exhaled MV', 'Pressure Support',
                  'Pressure Control', 'Adult Con Setting Set Vt', 'Set Vt (Servo,LTV)')
       OR (lab = 'O2 Device' AND val IN ('Ventilator', 'Mechanical ventilator', 'ETT'))
    UNION ALL
    SELECT stay_id, off, 'invasive' FROM sofa2_neuro.tx_c
    WHERE s ~* 'mechanical ventilation' AND s !~* 'non-invasive'
    UNION ALL
    SELECT stay_id, off, 'noninvasive' FROM sofa2_neuro.rc_c
    WHERE lab = 'O2 Device' AND val ~* '(high flow|bi-?pap|cpap)'
    UNION ALL
    SELECT stay_id, off, 'noninvasive' FROM sofa2_neuro.tx_c
    WHERE s ~* 'non-invasive ventilation'
),
o AS (
    SELECT ev.*,
        CASE WHEN LAG(off) OVER (PARTITION BY stay_id, kind ORDER BY off) >= off - 480 THEN 0 ELSE 1 END AS new_ep
    FROM ev
),
g AS (SELECT o.*, SUM(new_ep) OVER (PARTITION BY stay_id, kind ORDER BY off) AS ep FROM o)
SELECT stay_id, kind, ep, MIN(off) AS start_off, MAX(off) + 60 AS end_off
FROM g GROUP BY stay_id, kind, ep;
CREATE INDEX ON sofa2_neuro.resp_support (stay_id);

-- ---------------------------------------------------------------------
-- 3) 镇静时间段（持续输注 rate > 0；镇静药 + 神经肌肉阻滞剂；不含芬太尼）
--    eICU 输注是“快照式”记录：相邻阳性记录间隔 ≤ 2 h 合并，段末 + 60 min
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sedation_episode;
CREATE TABLE sofa2_neuro.sedation_episode AS
WITH r AS (
    SELECT stay_id, off FROM sofa2_neuro.inf_c
    WHERE drugname ~* '(propofol|diprivan|midazolam|versed|dexmedetomidine|precedex|lorazepam|ativan|ketamine|pentobarbital|cisatracurium|nimbex|vecuronium|rocuronium)'
      AND drugname !~* 'epidural'
      AND COALESCE(rate, 0) > 0
),
o AS (
    SELECT r.*, CASE WHEN LAG(off) OVER (PARTITION BY stay_id ORDER BY off) >= off - 120 THEN 0 ELSE 1 END AS new_ep
    FROM r
),
g AS (SELECT o.*, SUM(new_ep) OVER (PARTITION BY stay_id ORDER BY off) AS ep FROM o)
SELECT stay_id, ep AS episode_no, MIN(off) AS sed_start, MAX(off) + 60 AS sed_end
FROM g GROUP BY stay_id, ep;
CREATE INDEX ON sofa2_neuro.sedation_episode (stay_id);

-- ---------------------------------------------------------------------
-- 4) 谵妄用药：抗精神病药医嘱（eICU 只有医嘱，没有给药记录）
--    主分析：第 1 天内处于有效期的非取消医嘱（含 PRN）；prn_only 标记供敏感性分析
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.delirium_d1;
CREATE TABLE sofa2_neuro.delirium_d1 AS
SELECT stay_id,
    1 AS delirium_drug_d1,
    CASE WHEN BOOL_AND(prn = 'Yes') THEN 1 ELSE 0 END AS delirium_prn_only
FROM sofa2_neuro.med_c
WHERE off < 1440 AND (stopoff IS NULL OR stopoff = 0 OR stopoff > 0) AND (off >= 0 OR stopoff > 0)
GROUP BY stay_id;

-- ---------------------------------------------------------------------
-- 5) GCS 观测
--    同一 offset 下：Eyes / Verbal / Motor / GCS Total；“Unable to score due to medication” = 镇静中
--    言语无法评估 = 言语 1 分且处于有创通气时段（eICU 没有 ETT 标记）-> 用运动评分（脚注 d）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs;
CREATE TABLE sofa2_neuro.gcs_obs AS
WITH pv AS (
    SELECT stay_id, off,
        MAX(CASE WHEN nm = 'Eyes'   AND val ~ '^[1-4]$' THEN val::int END) AS eyes,
        MAX(CASE WHEN nm = 'Verbal' AND val ~ '^[1-5]$' THEN val::int END) AS verbal,
        MAX(CASE WHEN nm = 'Motor'  AND val ~ '^[1-6]$' THEN val::int END) AS motor,
        MAX(CASE WHEN nm = 'GCS Total' AND val ~ '^[0-9]+$' AND val::int BETWEEN 3 AND 15 THEN val::int END) AS total,
        BOOL_OR(nm = 'GCS Total' AND val ILIKE 'Unable to score%') AS unable_med
    FROM sofa2_neuro.nc_gcs
    GROUP BY stay_id, off
),
b AS (
    SELECT pv.*,
        COALESCE(CASE WHEN eyes IS NOT NULL AND verbal IS NOT NULL AND motor IS NOT NULL
                      THEN eyes + verbal + motor END, total) AS gcs_raw,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support r
                WHERE r.stay_id = pv.stay_id AND r.kind = 'invasive'
                  AND pv.off BETWEEN r.start_off AND r.end_off) AS on_invasive
    FROM pv
),
s AS (
    SELECT b.*, se.sed_start, se.sed_end
    FROM b
    LEFT JOIN LATERAL (
        SELECT e.sed_start, e.sed_end FROM sofa2_neuro.sedation_episode e
        WHERE e.stay_id = b.stay_id AND b.off BETWEEN e.sed_start AND e.sed_end + 60
        ORDER BY e.sed_start DESC LIMIT 1
    ) se ON TRUE
    WHERE b.gcs_raw IS NOT NULL OR b.unable_med
)
SELECT stay_id, off, eyes, verbal, motor, total, gcs_raw, unable_med, on_invasive,
    (sed_start IS NOT NULL OR unable_med) AS sedated,
    COALESCE(sed_start, CASE WHEN unable_med THEN off END) AS sed_start,
    COALESCE(sed_end,   CASE WHEN unable_med THEN off END) AS sed_end,
    (verbal = 1 AND on_invasive) AS verbal_na,
    CASE
        WHEN verbal = 1 AND on_invasive AND motor IS NOT NULL THEN
            CASE WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2
                 WHEN motor = 3 THEN 3 ELSE 4 END
        WHEN gcs_raw IS NOT NULL THEN
            CASE WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
                 WHEN gcs_raw >= 6 THEN 3 ELSE 4 END
    END AS pts_official,
    CASE WHEN gcs_raw IS NULL THEN NULL
         WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
         WHEN gcs_raw >= 6 THEN 3 ELSE 4 END AS pts_raw,
    -- 运动评分计分（算法 E 用）
    CASE WHEN motor IS NULL THEN NULL WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2
         WHEN motor = 3 THEN 3 ELSE 4 END AS pts_motor
FROM s;
CREATE INDEX ON sofa2_neuro.gcs_obs (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_v;
CREATE TABLE sofa2_neuro.gcs_obs_v AS
SELECT g.stay_id, g.off, g.sedated, g.verbal_na, g.gcs_raw,
    pre.pts_official  AS pts_presed,
    post.pts_official AS pts_postsed,
    CASE WHEN NOT g.sedated THEN g.pts_official ELSE COALESCE(pre.pts_official, 0) END AS pts_a,
    g.pts_raw AS pts_b,      -- “因用药无法评分”无原始总分 -> NULL（不计入 B 的最差分）
    CASE WHEN g.sedated OR g.verbal_na THEN 0 ELSE g.pts_raw END AS pts_c,
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, post.pts_official, 0) END AS pts_d,
    -- E（修正规则）：镇静前评估未知时，用当次评估的运动评分代替“计 0 分”；运动评分也缺失才计 0
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, g.pts_motor, 0) END AS pts_e
FROM sofa2_neuro.gcs_obs g
LEFT JOIN LATERAL (
    SELECT p.pts_official FROM sofa2_neuro.gcs_obs p
    WHERE p.stay_id = g.stay_id AND NOT p.sedated AND p.pts_official IS NOT NULL AND p.off < g.sed_start
    ORDER BY p.off DESC LIMIT 1
) pre ON g.sedated
LEFT JOIN LATERAL (
    SELECT q.pts_official FROM sofa2_neuro.gcs_obs q
    WHERE q.stay_id = g.stay_id AND NOT q.sedated AND q.pts_official IS NOT NULL
      AND q.off > g.sed_end AND q.off <= g.sed_end + 4320
    ORDER BY q.off LIMIT 1
) post ON g.sedated;

-- ---------------------------------------------------------------------
-- 6) 第 1 天脑部评分
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.brain_day1;
CREATE TABLE sofa2_neuro.brain_day1 AS
WITH w AS (
    SELECT c.stay_id,
        COUNT(g.off)                                              AS n_gcs,
        COALESCE(BOOL_OR(g.sedated), FALSE)                       AS sedated_d1,
        COALESCE(BOOL_OR(g.sedated AND g.pts_presed IS NULL), FALSE) AS presed_unavailable,
        COALESCE(BOOL_OR(g.verbal_na), FALSE)                     AS intubated_gcs_d1,
        COALESCE(MAX(g.pts_a), 0) AS gcs_pts_a,
        COALESCE(MAX(g.pts_b), 0) AS gcs_pts_b,
        COALESCE(MAX(g.pts_c), 0) AS gcs_pts_c,
        COALESCE(MAX(g.pts_d), 0) AS gcs_pts_d,
        COALESCE(MAX(g.pts_e), 0) AS gcs_pts_e,
        -- 探索性分析（镇静中运动评分设上限）用的两个中间量：
        --   gcs_pts_known       ：除“镇静中且镇静前评估未知”以外的所有评估的最差分（= 官方规则 GCS 部分）
        --   motor_pts_unknown   ：“镇静中且镇静前评估未知”的评估中，运动评分计分的最高值
        --   上限为 k 时：脑部 = max(gcs_pts_known, min(motor_pts_unknown, k), 谵妄用药)
        COALESCE(MAX(g.pts_a) FILTER (WHERE NOT (g.sedated AND g.pts_presed IS NULL)), 0) AS gcs_pts_known,
        MAX(g.pts_e) FILTER (WHERE g.sedated AND g.pts_presed IS NULL) AS motor_pts_unknown
    FROM sofa2_neuro.cohort c
    LEFT JOIN sofa2_neuro.gcs_obs_v g ON g.stay_id = c.stay_id AND g.off >= 0 AND g.off < 1440
    GROUP BY c.stay_id
)
SELECT w.*,
    COALESCE(d.delirium_drug_d1, 0)  AS delirium_drug_d1,
    COALESCE(d.delirium_prn_only, 0) AS delirium_prn_only,
    GREATEST(w.gcs_pts_a, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_a,
    GREATEST(w.gcs_pts_b, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_b,
    GREATEST(w.gcs_pts_c, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_c,
    GREATEST(w.gcs_pts_d, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_d,
    GREATEST(w.gcs_pts_e, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_e
FROM w LEFT JOIN sofa2_neuro.delirium_d1 d USING (stay_id);
