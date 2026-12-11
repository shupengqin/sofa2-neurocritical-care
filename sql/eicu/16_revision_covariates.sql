-- =====================================================================
-- eICU：16_revision_covariates.sql  审稿修订用的补充变量（与 MIMIC 06 对应）
--   rev_cov：第 1 天有创通气、神经肌肉阻滞、镇静时长与药物、外科（入科来源/APACHE 诊断）、入科来源
--   brain_washout：洗脱期 0 / 60 / 120 分钟的脑部评分组成部分
-- 依赖 11–13
-- =====================================================================

DROP TABLE IF EXISTS sofa2_neuro.rev_cov;
CREATE TABLE sofa2_neuro.rev_cov AS
WITH sed AS (
    SELECT stay_id,
        MAX(CASE WHEN drugname ~* '(cisatracurium|nimbex|vecuronium|rocuronium)' THEN 1 ELSE 0 END) AS nmb_d1,
        MAX(CASE WHEN drugname ~* '(propofol|diprivan)' THEN 1 ELSE 0 END) AS propofol_d1,
        MAX(CASE WHEN drugname ~* '(midazolam|versed|lorazepam|ativan)' THEN 1 ELSE 0 END) AS benzo_d1,
        MAX(CASE WHEN drugname ~* '(dexmedetomidine|precedex)' THEN 1 ELSE 0 END) AS dex_d1
    FROM sofa2_neuro.inf_c
    WHERE off >= 0 AND off < 1440 AND COALESCE(rate, 0) > 0 AND drugname !~* 'epidural'
    GROUP BY stay_id
),
sedh AS (
    SELECT stay_id,
        SUM(LEAST(sed_end, 1440) - GREATEST(sed_start, 0)) / 60.0 AS sed_hours_d1,
        MIN(sed_start) / 60.0 AS first_sed_hours
    FROM sofa2_neuro.sedation_episode
    WHERE sed_start < 1440 AND sed_end > 0
    GROUP BY stay_id
),
vent AS (
    SELECT stay_id, 1 AS vent_d1 FROM sofa2_neuro.resp_support
    WHERE kind = 'invasive' AND start_off < 1440 AND end_off > 0 GROUP BY stay_id
)
SELECT c.stay_id,
    COALESCE(v.vent_d1, 0) AS vent_d1,
    COALESCE(s.nmb_d1, 0) AS nmb_d1,
    COALESCE(s.propofol_d1, 0) AS propofol_d1,
    COALESCE(s.benzo_d1, 0) AS benzo_d1,
    COALESCE(s.dex_d1, 0) AS dex_d1,
    COALESCE(h.sed_hours_d1, 0) AS sed_hours_d1,
    h.first_sed_hours,
    CASE WHEN p.unitadmitsource IN ('Operating Room', 'Recovery Room', 'PACU')
           OR p.apacheadmissiondx ~* 'surgery for' THEN 1 ELSE 0 END AS surgical,
    CASE WHEN p.unitadmitsource = 'Emergency Department' THEN 'ED'
         WHEN p.unitadmitsource = 'Other Hospital' THEN 'Other hospital'
         ELSE 'Other' END AS adm_source,
    NULL::int AS charlson
FROM sofa2_neuro.cohort c
JOIN public.patient p ON p.patientunitstayid = c.stay_id
LEFT JOIN vent v ON v.stay_id = c.stay_id
LEFT JOIN sed  s ON s.stay_id = c.stay_id
LEFT JOIN sedh h ON h.stay_id = c.stay_id;
CREATE INDEX ON sofa2_neuro.rev_cov (stay_id);

-- 洗脱期敏感性分析（“因用药无法评分”始终视为镇静中）
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_w;
CREATE TABLE sofa2_neuro.gcs_obs_w AS
SELECT g.stay_id, g.off, g.pts_official, g.pts_motor, w.wmin,
    COALESCE(se.sed_start, CASE WHEN g.unable_med THEN g.off END) AS sstart
FROM sofa2_neuro.gcs_obs g
CROSS JOIN (VALUES (0), (60), (120)) w(wmin)
LEFT JOIN LATERAL (
    SELECT e.sed_start FROM sofa2_neuro.sedation_episode e
    WHERE e.stay_id = g.stay_id AND g.off >= e.sed_start AND g.off <= e.sed_end + w.wmin   -- 与主分析一致：w = 60 时等同 12 中的 sed_end + 60
    ORDER BY e.sed_start DESC LIMIT 1
) se ON TRUE;
CREATE INDEX ON sofa2_neuro.gcs_obs_w (stay_id, wmin, off);

DROP TABLE IF EXISTS sofa2_neuro.brain_washout;
CREATE TABLE sofa2_neuro.brain_washout AS
WITH o AS (
    SELECT g.*,
        (SELECT p.pts_official FROM sofa2_neuro.gcs_obs_w p
         WHERE p.stay_id = g.stay_id AND p.wmin = g.wmin AND p.sstart IS NULL AND p.pts_official IS NOT NULL
           AND p.off < g.sstart
         ORDER BY p.off DESC LIMIT 1) AS pre
    FROM sofa2_neuro.gcs_obs_w g
)
SELECT c.stay_id, o.wmin,
    COALESCE(MAX(CASE WHEN o.sstart IS NULL THEN o.pts_official ELSE o.pre END)
             FILTER (WHERE NOT (o.sstart IS NOT NULL AND o.pre IS NULL)), 0) AS gcs_pts_known,
    MAX(COALESCE(o.pts_motor, 0)) FILTER (WHERE o.sstart IS NOT NULL AND o.pre IS NULL) AS motor_pts_unknown,
    COALESCE(BOOL_OR(o.sstart IS NOT NULL AND o.pre IS NULL), FALSE) AS presed_unavailable
FROM sofa2_neuro.cohort c
JOIN o ON o.stay_id = c.stay_id AND o.off >= 0 AND o.off < 1440
GROUP BY c.stay_id, o.wmin;
