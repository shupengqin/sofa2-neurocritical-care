-- =====================================================================
-- AmsterdamUMCdb：05_revision_covariates.sql  补充变量（与 MIMIC 06 / eICU 16 对应）
--   rev_cov：第 1 天有创通气、神经肌肉阻滞、镇静时长与药物、外科、入科来源
--   brain_washout：洗脱期 0 / 60 / 120 分钟的脑部评分组成部分
-- 依赖 01–04
-- =====================================================================
DROP TABLE IF EXISTS sofa2_neuro.rev_cov;
CREATE TABLE sofa2_neuro.rev_cov AS
WITH sed AS (
    SELECT stay_id,
        MAX(CASE WHEN drug_class = 'nmb' THEN 1 ELSE 0 END) AS nmb_d1,
        MAX(CASE WHEN drug_class = 'propofol' THEN 1 ELSE 0 END) AS propofol_d1,
        MAX(CASE WHEN drug_class = 'benzo' THEN 1 ELSE 0 END) AS benzo_d1,
        MAX(CASE WHEN drug_class = 'alpha2' THEN 1 ELSE 0 END) AS dex_d1     -- α2 激动剂（可乐定 / 右美托咪定）
    FROM sofa2_neuro.sedation_raw WHERE start_off < 1440 AND end_off > 0 GROUP BY stay_id
),
sedh AS (
    SELECT stay_id,
        SUM(LEAST(sed_end, 1440) - GREATEST(sed_start, 0)) / 60.0 AS sed_hours_d1,
        MIN(sed_start) / 60.0 AS first_sed_hours
    FROM sofa2_neuro.sedation_episode WHERE sed_start < 1440 AND sed_end > 0 GROUP BY stay_id
),
vent AS (
    SELECT stay_id, 1 AS vent_d1 FROM sofa2_neuro.resp_support
    WHERE kind = 'invasive' AND start_off < 1440 AND end_off > 0 GROUP BY stay_id
),
optype AS (
    SELECT DISTINCT ON (admissionid) admissionid, value
    FROM public.listitems WHERE itemid = 16995 ORDER BY admissionid, updatedat DESC
)
SELECT c.stay_id,
    COALESCE(v.vent_d1, 0) AS vent_d1,
    COALESCE(s.nmb_d1, 0) AS nmb_d1,
    COALESCE(s.propofol_d1, 0) AS propofol_d1,
    COALESCE(s.benzo_d1, 0) AS benzo_d1,
    COALESCE(s.dex_d1, 0) AS dex_d1,
    COALESCE(h.sed_hours_d1, 0) AS sed_hours_d1,
    h.first_sed_hours,
    CASE WHEN c.apache4_dx ~ '^Post-operative' OR o.value IN ('Spoed chirurgie', 'Geplande chirurgie')
           OR (c.d_value ~* '(operatief\)|chir\.|Coiling)' AND c.d_value !~* 'niet operatief') THEN 1 ELSE 0 END AS surgical,
    CASE WHEN c.origin ~ '^Eerste Hulp' THEN 'ED'
         WHEN c.origin ~ 'ander ziekenhuis' THEN 'Other hospital'
         ELSE 'Other' END AS adm_source,
    NULL::int AS charlson
FROM sofa2_neuro.cohort c
LEFT JOIN vent v ON v.stay_id = c.stay_id
LEFT JOIN sed  s ON s.stay_id = c.stay_id
LEFT JOIN sedh h ON h.stay_id = c.stay_id
LEFT JOIN optype o ON o.admissionid = c.stay_id;
CREATE INDEX ON sofa2_neuro.rev_cov (stay_id);

-- 洗脱期敏感性分析
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_w;
CREATE TABLE sofa2_neuro.gcs_obs_w AS
SELECT g.stay_id, g.off, g.pts_official, g.pts_motor, w.wmin, se.sed_start AS sstart
FROM sofa2_neuro.gcs_obs g
CROSS JOIN (VALUES (0), (60), (120)) w(wmin)
LEFT JOIN LATERAL (
    SELECT e.sed_start FROM sofa2_neuro.sedation_episode e
    WHERE e.stay_id = g.stay_id AND g.off >= e.sed_start AND g.off <= e.sed_end + w.wmin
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
