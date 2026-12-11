-- =====================================================================
-- 06_revision_covariates.sql（MIMIC-IV）审稿修订用的补充变量
--   1) rev_cov：第 1 天有创通气、神经肌肉阻滞、镇静时长与药物、外科服务、入院来源、Charlson 指数
--   2) brain_washout：镇静洗脱期 0 / 60 / 120 分钟时的脑部评分组成部分（敏感性分析）
-- 依赖 01–03
-- =====================================================================

DROP TABLE IF EXISTS sofa2_neuro.rev_cov;
CREATE TABLE sofa2_neuro.rev_cov AS
WITH d1 AS (SELECT stay_id, hadm_id, icu_intime AS t0, icu_intime + INTERVAL '24 hour' AS t1 FROM sofa2_neuro.cohort),
vent AS (
    SELECT d1.stay_id, 1 AS vent_d1
    FROM d1 JOIN mimiciv_derived.ventilation v ON v.stay_id = d1.stay_id
    WHERE v.ventilation_status IN ('InvasiveVent', 'Tracheostomy') AND v.starttime < d1.t1 AND v.endtime > d1.t0
    GROUP BY d1.stay_id
),
sed AS (   -- 第 1 天内的镇静 / 肌松输注
    SELECT d1.stay_id,
        MAX(CASE WHEN r.drug_class = 'nmb' THEN 1 ELSE 0 END) AS nmb_d1,
        MAX(CASE WHEN r.itemid = 222168 THEN 1 ELSE 0 END) AS propofol_d1,
        MAX(CASE WHEN r.itemid IN (221668, 221385) THEN 1 ELSE 0 END) AS benzo_d1,
        MAX(CASE WHEN r.itemid IN (225150, 229420) THEN 1 ELSE 0 END) AS dex_d1
    FROM d1 JOIN sofa2_neuro.sedation_raw r ON r.stay_id = d1.stay_id
    WHERE r.starttime < d1.t1 AND r.endtime > d1.t0 AND r.drug_class IN ('sedative', 'nmb')
    GROUP BY d1.stay_id
),
sedh AS (  -- 第 1 天镇静小时数（镇静段与第 1 天窗口的重叠）
    SELECT d1.stay_id,
        SUM(EXTRACT(EPOCH FROM LEAST(e.sed_end, d1.t1) - GREATEST(e.sed_start, d1.t0)) / 3600.0) AS sed_hours_d1,
        MIN(EXTRACT(EPOCH FROM e.sed_start - d1.t0) / 3600.0) AS first_sed_hours
    FROM d1 JOIN sofa2_neuro.sedation_episode e ON e.stay_id = d1.stay_id
    WHERE e.sed_start < d1.t1 AND e.sed_end > d1.t0
    GROUP BY d1.stay_id
),
svc AS (   -- 入 ICU 时（或之前最近一次）的服务科室
    SELECT DISTINCT ON (d1.stay_id) d1.stay_id, s.curr_service
    FROM d1 JOIN mimiciv_hosp.services s ON s.hadm_id = d1.hadm_id AND s.transfertime <= d1.t0 + INTERVAL '6 hour'
    ORDER BY d1.stay_id, s.transfertime DESC
)
SELECT c.stay_id,
    COALESCE(v.vent_d1, 0) AS vent_d1,
    COALESCE(s.nmb_d1, 0) AS nmb_d1,
    COALESCE(s.propofol_d1, 0) AS propofol_d1,
    COALESCE(s.benzo_d1, 0) AS benzo_d1,
    COALESCE(s.dex_d1, 0) AS dex_d1,
    COALESCE(h.sed_hours_d1, 0) AS sed_hours_d1,
    h.first_sed_hours,
    CASE WHEN sv.curr_service IN ('NSURG', 'SURG', 'TRAUM', 'TSURG', 'VSURG', 'CSURG', 'ORTHO', 'PSURG', 'ENT') THEN 1 ELSE 0 END AS surgical,
    CASE WHEN a.admission_location = 'EMERGENCY ROOM' THEN 'ED'
         WHEN a.admission_location LIKE 'TRANSFER FROM HOSPITAL%' THEN 'Other hospital'
         ELSE 'Other' END AS adm_source,
    ch.charlson_comorbidity_index AS charlson
FROM sofa2_neuro.cohort c
LEFT JOIN vent v ON v.stay_id = c.stay_id
LEFT JOIN sed  s ON s.stay_id = c.stay_id
LEFT JOIN sedh h ON h.stay_id = c.stay_id
LEFT JOIN svc sv ON sv.stay_id = c.stay_id
LEFT JOIN mimiciv_hosp.admissions a ON a.hadm_id = c.hadm_id
LEFT JOIN mimiciv_derived.charlson ch ON ch.hadm_id = c.hadm_id;
CREATE INDEX ON sofa2_neuro.rev_cov (stay_id);

-- ---------------------------------------------------------------------
-- 洗脱期敏感性分析：镇静结束后 w 分钟内仍视为镇静中（主分析 w = 60）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_w;
CREATE TABLE sofa2_neuro.gcs_obs_w AS
SELECT g.stay_id, g.charttime, g.pts_official, g.pts_motor, w.wmin,
    se.sed_start AS sstart
FROM sofa2_neuro.gcs_obs g
CROSS JOIN (VALUES (0), (60), (120)) w(wmin)
LEFT JOIN LATERAL (
    SELECT s.sed_start FROM sofa2_neuro.sedation_episode s
    WHERE s.stay_id = g.stay_id AND g.charttime >= s.sed_start
      AND g.charttime <= s.sed_end + w.wmin * INTERVAL '1 minute'
    ORDER BY s.sed_start DESC LIMIT 1
) se ON TRUE;
CREATE INDEX ON sofa2_neuro.gcs_obs_w (stay_id, wmin, charttime);

DROP TABLE IF EXISTS sofa2_neuro.brain_washout;
CREATE TABLE sofa2_neuro.brain_washout AS
WITH o AS (
    SELECT g.*,
        (SELECT p.pts_official FROM sofa2_neuro.gcs_obs_w p
         WHERE p.stay_id = g.stay_id AND p.wmin = g.wmin AND p.sstart IS NULL AND p.charttime < g.sstart
         ORDER BY p.charttime DESC LIMIT 1) AS pre
    FROM sofa2_neuro.gcs_obs_w g
)
SELECT c.stay_id, o.wmin,
    COALESCE(MAX(CASE WHEN o.sstart IS NULL THEN o.pts_official ELSE o.pre END)
             FILTER (WHERE NOT (o.sstart IS NOT NULL AND o.pre IS NULL)), 0) AS gcs_pts_known,
    MAX(COALESCE(o.pts_motor, 0)) FILTER (WHERE o.sstart IS NOT NULL AND o.pre IS NULL) AS motor_pts_unknown,
    COALESCE(BOOL_OR(o.sstart IS NOT NULL AND o.pre IS NULL), FALSE) AS presed_unavailable
FROM sofa2_neuro.cohort c
JOIN o ON o.stay_id = c.stay_id AND o.charttime >= c.icu_intime AND o.charttime < c.icu_intime + INTERVAL '24 hour'
GROUP BY c.stay_id, o.wmin;
