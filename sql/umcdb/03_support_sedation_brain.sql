-- =====================================================================
-- AmsterdamUMCdb：03_support_sedation_brain.sql
-- 呼吸支持时间段、镇静时间段、谵妄用药、GCS 与 SOFA-2 脑部评分（A–E，与 MIMIC / eICU 同定义）
-- 依赖 01_cohort.sql；时间单位：分钟（相对本次入科），第 1 天 = [0, 1440)
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) 呼吸支持时间段
--    有创：护理流程“Beademen”（9328，有起止时间）；另以呼吸机模式记录作补充证据
--          （非 NIV 模式；间隔 ≤ 8 h 合并，段末 + 60 min，同 eICU）
--    无创/高流量：流程“Beademen non-invasief”（10740）、“CPAP”（9671）；呼吸机模式含“NIV”
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.resp_support;
CREATE TABLE sofa2_neuro.resp_support AS
WITH proc AS (
    SELECT p.admissionid AS stay_id,
        CASE WHEN p.itemid = 9328 THEN 'invasive' ELSE 'noninvasive' END AS kind,
        (p.start - c.admittedat) / 60000.0 AS start_off, (p.stop - c.admittedat) / 60000.0 AS end_off
    FROM public.processitems p JOIN sofa2_neuro.cohort c ON c.stay_id = p.admissionid
    WHERE p.itemid IN (9328, 10740, 9671) AND p.stop > p.start
),
ev AS (
    SELECT l.admissionid AS stay_id, (l.measuredat - c.admittedat) / 60000.0 AS off,
        CASE WHEN l.value ~* 'NIV' THEN 'noninvasive' ELSE 'invasive' END AS kind
    FROM public.listitems l JOIN sofa2_neuro.cohort c ON c.stay_id = l.admissionid
    WHERE l.itemid IN (12290, 6685, 9534)        -- Ventilatie Mode (Set)、Type Beademing Evita 4 / Evita 1
      AND l.value IS NOT NULL AND l.value !~* '^(stand.?by|uit|off)'
),
o AS (
    SELECT ev.*, CASE WHEN LAG(off) OVER (PARTITION BY stay_id, kind ORDER BY off) >= off - 480 THEN 0 ELSE 1 END AS new_ep
    FROM ev
),
g AS (SELECT o.*, SUM(new_ep) OVER (PARTITION BY stay_id, kind ORDER BY off) AS ep FROM o)
SELECT stay_id, kind, start_off, end_off, 'process' AS src FROM proc
UNION ALL
SELECT stay_id, kind, MIN(off), MAX(off) + 60, 'vent mode' FROM g GROUP BY stay_id, kind, ep;
CREATE INDEX ON sofa2_neuro.resp_support (stay_id);

-- ---------------------------------------------------------------------
-- 2) 持续输注的镇静药 / 神经肌肉阻滞剂（drugitems，有起止时间，同 MIMIC inputevents）
--    镇静药：丙泊酚、咪达唑仑、劳拉西泮、（艾司）氯胺酮、硫喷妥钠、戊巴比妥、右美托咪定（研究药）、
--            可乐定持续输注（α2 激动剂，与右美托咪定同样按镇静药处理）
--    神经肌肉阻滞剂：罗库溴铵、维库溴铵、（顺）阿曲库铵
--    阿片类（芬太尼、吗啡、舒芬太尼、瑞芬太尼）不算镇静（同 MIMIC / eICU）
--    重叠或间隔 ≤ 1 h 的输注合并为一段（同 MIMIC）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sedation_raw;
CREATE TABLE sofa2_neuro.sedation_raw AS
SELECT d.admissionid AS stay_id, d.itemid, d.item,
    (d.start - c.admittedat) / 60000.0 AS start_off, (d.stop - c.admittedat) / 60000.0 AS end_off,
    CASE WHEN d.itemid IN (6960, 9007, 9013) OR d.item ~* 'cisatrac' THEN 'nmb'
         WHEN d.itemid IN (6964, 14649) THEN 'alpha2'
         WHEN d.itemid IN (7480) THEN 'propofol'
         WHEN d.itemid IN (7194, 7165, 14648) THEN 'benzo'
         ELSE 'other' END AS drug_class
FROM public.drugitems d JOIN sofa2_neuro.cohort c ON c.stay_id = d.admissionid
WHERE d.iscontinuous = 1
  AND (d.itemid IN (7480, 7194, 7165, 9018, 7479, 8190, 9004, 14649, 14648, 6964, 6960, 9007, 9013)
       OR d.item ~* 'cisatrac')
  AND (COALESCE(d.rate, 0) > 0 OR COALESCE(d.dose, 0) > 0)
  AND d.stop > d.start;
CREATE INDEX ON sofa2_neuro.sedation_raw (stay_id);

DROP TABLE IF EXISTS sofa2_neuro.sedation_episode;
CREATE TABLE sofa2_neuro.sedation_episode AS
WITH o AS (
    SELECT s.*, MAX(end_off) OVER (PARTITION BY stay_id ORDER BY start_off, end_off
                                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_end
    FROM sofa2_neuro.sedation_raw s
),
g AS (
    SELECT o.*, SUM(CASE WHEN prev_max_end IS NULL OR start_off > prev_max_end + 60 THEN 1 ELSE 0 END)
                OVER (PARTITION BY stay_id ORDER BY start_off, end_off) AS episode_no
    FROM o
)
SELECT stay_id, episode_no, MIN(start_off) AS sed_start, MAX(end_off) AS sed_end
FROM g GROUP BY stay_id, episode_no;
CREATE INDEX ON sofa2_neuro.sedation_episode (stay_id);

-- ---------------------------------------------------------------------
-- 3) 谵妄用药：抗精神病药实际给药记录（同 MIMIC eMAR）
--    氟哌啶醇、喹硫平、奥氮平、利培酮、哌泊哌隆、左美丙嗪、氯氮平
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.delirium_drug;
CREATE TABLE sofa2_neuro.delirium_drug AS
SELECT d.admissionid AS stay_id, (d.start - c.admittedat) / 60000.0 AS off, d.item AS drug
FROM public.drugitems d JOIN sofa2_neuro.cohort c ON c.stay_id = d.admissionid
WHERE d.itemid IN (7097, 16360, 13012, 12630, 6904, 9118, 12992);
CREATE INDEX ON sofa2_neuro.delirium_drug (stay_id);

DROP TABLE IF EXISTS sofa2_neuro.delirium_d1;
CREATE TABLE sofa2_neuro.delirium_d1 AS
SELECT stay_id, 1 AS delirium_drug_d1 FROM sofa2_neuro.delirium_drug
WHERE off >= 0 AND off < 1440 GROUP BY stay_id;

-- ---------------------------------------------------------------------
-- 4) GCS 观测
--    床旁 EMV（6732/6734/6735）及麻醉/恢复室/中级病房表单（A_、RA_、MCA_）按文字映射为分值；
--    同一时间点三项齐全才计（同 MIMIC）
--    言语“Geïntubeerd” = 言语无法评估 -> 用运动评分（脚注 d）；B 中按言语 1 分计（同 MIMIC “No Response-ETT”）
--    补充来源：NICE 登记的入科 24 h 最差 EMV（19635–19640），只用于第 1 天床旁没有任何 GCS 的患者，
--    时间记为 720 分钟（同 eICU 的 APACHE GCS 补充）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.gcs_raw_rows;
CREATE TABLE sofa2_neuro.gcs_raw_rows AS
SELECT l.admissionid AS stay_id, (l.measuredat - c.admittedat) / 60000.0 AS off,
    CASE WHEN l.itemid IN (6732, 13077, 14470, 16628, 19635, 19638) THEN 'E'
         WHEN l.itemid IN (6734, 13072, 14476, 16634, 19636, 19639) THEN 'M'
         ELSE 'V' END AS comp,
    (l.itemid IN (19635, 19636, 19637, 19638, 19639, 19640)) AS nice,
    CASE
        WHEN l.itemid IN (6732, 13077, 14470, 16628, 19635, 19638) THEN
            CASE WHEN l.value ~* '^(Spontane reactie|Spontaan)' THEN 4
                 WHEN l.value ~* '^(Reactie op verbale prikkel|Op aanspreken)' THEN 3
                 WHEN l.value ~* '^(Reactie op pijnprikkel|Op pijn)' THEN 2
                 WHEN l.value ~* '^(Geen reactie|Niet)' THEN 1 END
        WHEN l.itemid IN (6734, 13072, 14476, 16634, 19636, 19639) THEN
            CASE WHEN l.value ~* '^(Volgt verbale commando|Voert opdrachten uit)' THEN 6
                 WHEN l.value ~* '^(Localiseert pijn|Localiseren pijn)' THEN 5
                 WHEN l.value ~* '^(Spastische reactie|Terugtrekken bij pijn)' THEN 4
                 WHEN l.value ~* '^(Decortatie reflex|Abnormaal buigen)' THEN 3
                 WHEN l.value ~* '^(Strekken)' THEN 2
                 WHEN l.value ~* '^(Geen reactie)' THEN 1 END
        ELSE
            CASE WHEN l.value ~* '^(Helder en adequaat|Geori)' THEN 5
                 WHEN l.value ~* '^(Verwarde conversatie|Verwarde taal)' THEN 4
                 WHEN l.value ~* '^(Onduidelijke woorden|Onjuiste woorden)' THEN 3
                 WHEN l.value ~* '^(Onbegrijpelijke geluiden|Onverstaanbare woorden)' THEN 2
                 WHEN l.value ~* '^(Geen reactie|Geen geluid)' THEN 1
                 WHEN l.value ~* '^Ge.ntubeerd' THEN 0 END      -- 0 = 插管，言语无法评估
    END AS score
FROM public.listitems l JOIN sofa2_neuro.cohort c ON c.stay_id = l.admissionid
WHERE l.itemid IN (6732, 6734, 6735, 13077, 13072, 13066, 14470, 14476, 14482, 16628, 16634, 16640,
                   19635, 19636, 19637, 19638, 19639, 19640)
  AND l.measuredat - c.admittedat BETWEEN -6 * 3600000::bigint AND 96 * 3600000::bigint;

DROP TABLE IF EXISTS sofa2_neuro.gcs_obs;
CREATE TABLE sofa2_neuro.gcs_obs AS
WITH pv AS (
    SELECT stay_id, off, nice,
        MIN(score) FILTER (WHERE comp = 'E') AS eyes,
        MIN(score) FILTER (WHERE comp = 'M') AS motor,
        MIN(score) FILTER (WHERE comp = 'V') AS verbal_code
    FROM sofa2_neuro.gcs_raw_rows WHERE score IS NOT NULL
    GROUP BY stay_id, off, nice
),
bed AS (SELECT * FROM pv WHERE NOT nice),
nice AS (   -- NICE 入科 24 h 最差值：只给第 1 天床旁无 GCS 的患者，时间记 720 min
    SELECT stay_id, 720.0 AS off, FALSE AS nice2,
        MIN(eyes) AS eyes, MIN(motor) AS motor, MIN(verbal_code) AS verbal_code
    FROM pv
    WHERE nice AND NOT EXISTS (SELECT 1 FROM bed b WHERE b.stay_id = pv.stay_id AND b.off >= 0 AND b.off < 1440
                               AND b.eyes IS NOT NULL AND b.motor IS NOT NULL AND b.verbal_code IS NOT NULL)
    GROUP BY stay_id
),
allv AS (
    SELECT stay_id, off, eyes, motor, verbal_code, FALSE AS from_nice FROM bed
    UNION ALL SELECT stay_id, off, eyes, motor, verbal_code, TRUE FROM nice
),
b AS (
    SELECT allv.*, (verbal_code = 0) AS verbal_na,
        eyes + GREATEST(verbal_code, 1) + motor AS gcs_raw       -- 插管言语按 1 分（B）
    FROM allv
    WHERE eyes IS NOT NULL AND motor IS NOT NULL AND verbal_code IS NOT NULL
),
s AS (
    SELECT b.*, se.sed_start, se.sed_end
    FROM b
    LEFT JOIN LATERAL (
        SELECT e.sed_start, e.sed_end FROM sofa2_neuro.sedation_episode e
        WHERE e.stay_id = b.stay_id AND b.off >= e.sed_start AND b.off <= e.sed_end + 60
        ORDER BY e.sed_start DESC LIMIT 1
    ) se ON TRUE
)
SELECT stay_id, off, eyes, motor, verbal_code, verbal_na, gcs_raw, from_nice,
    (sed_start IS NOT NULL) AS sedated, sed_start, sed_end,
    EXISTS (SELECT 1 FROM sofa2_neuro.resp_support r WHERE r.stay_id = s.stay_id AND r.kind = 'invasive'
            AND s.off BETWEEN r.start_off AND r.end_off) AS on_invasive,
    CASE WHEN verbal_na THEN
            CASE WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2 WHEN motor = 3 THEN 3 ELSE 4 END
         ELSE
            CASE WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
                 WHEN gcs_raw >= 6 THEN 3 ELSE 4 END
    END AS pts_official,
    CASE WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
         WHEN gcs_raw >= 6 THEN 3 ELSE 4 END AS pts_raw,
    CASE WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2 WHEN motor = 3 THEN 3 ELSE 4 END AS pts_motor
FROM s;
CREATE INDEX ON sofa2_neuro.gcs_obs (stay_id, off);

DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_v;
CREATE TABLE sofa2_neuro.gcs_obs_v AS
SELECT g.stay_id, g.off, g.sedated, g.verbal_na, g.gcs_raw, g.motor,
    pre.pts_official  AS pts_presed,
    post.pts_official AS pts_postsed,
    CASE WHEN NOT g.sedated THEN g.pts_official ELSE COALESCE(pre.pts_official, 0) END AS pts_a,
    g.pts_raw AS pts_b,
    CASE WHEN g.sedated OR g.verbal_na THEN 0 ELSE g.pts_raw END AS pts_c,
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, post.pts_official, 0) END AS pts_d,
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, g.pts_motor, 0) END AS pts_e
FROM sofa2_neuro.gcs_obs g
LEFT JOIN LATERAL (
    SELECT p.pts_official FROM sofa2_neuro.gcs_obs p
    WHERE p.stay_id = g.stay_id AND NOT p.sedated AND p.off < g.sed_start
    ORDER BY p.off DESC LIMIT 1
) pre ON g.sedated
LEFT JOIN LATERAL (
    SELECT q.pts_official FROM sofa2_neuro.gcs_obs q
    WHERE q.stay_id = g.stay_id AND NOT q.sedated AND q.off > g.sed_end AND q.off <= g.sed_end + 4320
    ORDER BY q.off LIMIT 1
) post ON g.sedated;

-- ---------------------------------------------------------------------
-- 5) 第 1 天脑部评分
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
        COALESCE(MAX(g.pts_a) FILTER (WHERE NOT (g.sedated AND g.pts_presed IS NULL)), 0) AS gcs_pts_known,
        MAX(g.pts_e) FILTER (WHERE g.sedated AND g.pts_presed IS NULL) AS motor_pts_unknown
    FROM sofa2_neuro.cohort c
    LEFT JOIN sofa2_neuro.gcs_obs_v g ON g.stay_id = c.stay_id AND g.off >= 0 AND g.off < 1440
    GROUP BY c.stay_id
)
SELECT w.*,
    COALESCE(d.delirium_drug_d1, 0) AS delirium_drug_d1,
    GREATEST(w.gcs_pts_a, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_a,
    GREATEST(w.gcs_pts_b, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_b,
    GREATEST(w.gcs_pts_c, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_c,
    GREATEST(w.gcs_pts_d, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_d,
    GREATEST(w.gcs_pts_e, COALESCE(d.delirium_drug_d1, 0)) AS brain_sofa2_e
FROM w LEFT JOIN sofa2_neuro.delirium_d1 d USING (stay_id);

-- ---------------------------------------------------------------------
-- 6) 镇静深度（AmsterdamUMCdb 特有，MIMIC / eICU 无对应分析）：第 1 天最深的 RASS / Ramsay
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sed_depth_d1;
CREATE TABLE sofa2_neuro.sed_depth_d1 AS
SELECT c.stay_id,
    MIN(CASE WHEN l.itemid = 14444 THEN substring(l.value FROM '^\s*([-+]?[0-9])')::int END) AS rass_min_d1,
    MAX(CASE WHEN l.itemid = 9232  THEN substring(l.value FROM '^\s*([0-9])')::int END) AS ramsay_max_d1
FROM sofa2_neuro.cohort c
LEFT JOIN public.listitems l ON l.admissionid = c.stay_id AND l.itemid IN (14444, 9232)
     AND l.measuredat - c.admittedat >= 0 AND l.measuredat - c.admittedat < 86400000
GROUP BY c.stay_id;
