-- =====================================================================
-- eICU：15_sofa1.sql  第 1 天 SOFA-1（作对照，仿照 mimic-code first_day_sofa 的做法）
-- 依赖 11–13 生成的中间表（lab_c、fio2_rc、flow_rc、ra_rc、resp_support、vaso_q、vital_hr、uo_rows、gcs_obs）
-- SOFA-1 阈值（Vincent 1996）：
--   呼吸 PaO2/FiO2：<400 1；<300 2；<200 且有创通气 3；<100 且有创通气 4（无 PaO2 计 0，不用 SpO2）
--   凝血 血小板：<150 1；<100 2；<50 3；<20 4
--   肝   胆红素：1.2–1.9 1；2.0–5.9 2；6.0–11.9 3；≥12 4
--   心血管：MAP <70 1；多巴胺 ≤5 或任何多巴酚丁胺 2；多巴胺 >5 或 去甲/肾上腺素 ≤0.1 3；
--           多巴胺 >15 或 去甲/肾上腺素 >0.1 4（MAP 用单次最低有效读数，同 mimic-code）
--   肾   肌酐：1.2–1.9 1；2.0–3.4 2；3.5–4.9 或 日尿量 <500 mL 3；≥5 或 日尿量 <200 mL 4
--   中枢 GCS：13–14 1；10–12 2；6–9 3；<6 4；镇静中或插管时视为 15（同 mimic-code）
-- =====================================================================

DROP TABLE IF EXISTS sofa2_neuro.sofa1_day1;
CREATE TABLE sofa2_neuro.sofa1_day1 AS
WITH pf AS (
    SELECT p.stay_id, p.v / COALESCE(
            (SELECT CASE WHEN f.v > 1 THEN f.v / 100 ELSE f.v END FROM sofa2_neuro.lab_c f
             WHERE f.stay_id = p.stay_id AND f.labname = 'FiO2' AND f.v BETWEEN 0.21 AND 100
               AND f.off BETWEEN p.off - 60 AND p.off + 60 ORDER BY ABS(f.off - p.off) LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.fio2_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC LIMIT 1),
            (SELECT r.fio2 FROM sofa2_neuro.flow_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off ORDER BY r.off DESC LIMIT 1),
            (SELECT 0.21 FROM sofa2_neuro.ra_rc r WHERE r.stay_id = p.stay_id
               AND r.off BETWEEN p.off - 240 AND p.off LIMIT 1)) AS pf,
        EXISTS (SELECT 1 FROM sofa2_neuro.resp_support s WHERE s.stay_id = p.stay_id AND s.kind = 'invasive'
                AND p.off BETWEEN s.start_off AND s.end_off) AS vent
    FROM sofa2_neuro.lab_c p
    WHERE p.labname = 'paO2' AND p.off >= 0 AND p.off < 1440 AND p.v > 0
),
resp AS (
    SELECT stay_id, MAX(CASE WHEN pf < 100 AND vent THEN 4 WHEN pf < 200 AND vent THEN 3
                             WHEN pf < 300 THEN 2 WHEN pf < 400 THEN 1 ELSE 0 END) AS resp
    FROM pf WHERE pf IS NOT NULL GROUP BY stay_id
),
lab AS (
    SELECT stay_id,
        MAX(v) FILTER (WHERE labname = 'total bilirubin'  AND off >= 0) AS bili,
        MIN(v) FILTER (WHERE labname = 'platelets x 1000' AND off >= 0) AS plt,
        MAX(v) FILTER (WHERE labname = 'creatinine'       AND off >= 0) AS cr
    FROM sofa2_neuro.lab_c GROUP BY stay_id
),
vaso AS (
    SELECT stay_id,
        MAX(dose) FILTER (WHERE drug = 'ne')   AS ne,
        MAX(dose) FILTER (WHERE drug = 'epi')  AS epi,
        MAX(dose) FILTER (WHERE drug = 'dopa') AS dopa,
        BOOL_OR(drug = 'dobu')                 AS dobu,
        BOOL_OR(drug IN ('ne', 'epi') AND dose_unknown) AS ne_epi_unknown,
        BOOL_OR(drug = 'dopa' AND dose_unknown) AS dopa_unknown
    FROM sofa2_neuro.vaso_q WHERE off >= 0 AND off < 1440 GROUP BY stay_id
),
map AS (SELECT stay_id, MIN(map_min) AS map_min FROM sofa2_neuro.vital_hr GROUP BY stay_id),
uo AS (SELECT stay_id, SUM(ml) AS uo_24h FROM sofa2_neuro.uo_rows WHERE off >= 0 AND off < 1440 GROUP BY stay_id),
gcs AS (
    SELECT stay_id,
        MIN(CASE WHEN sedated OR verbal_na THEN 15 ELSE gcs_raw END) AS gcs_min
    FROM sofa2_neuro.gcs_obs WHERE off >= 0 AND off < 1440 AND (gcs_raw IS NOT NULL OR sedated)
    GROUP BY stay_id
)
SELECT c.stay_id,
    COALESCE(r.resp, 0) AS resp_sofa1,
    CASE WHEN l.plt IS NULL THEN 0 WHEN l.plt < 20 THEN 4 WHEN l.plt < 50 THEN 3
         WHEN l.plt < 100 THEN 2 WHEN l.plt < 150 THEN 1 ELSE 0 END AS coag_sofa1,
    CASE WHEN l.bili IS NULL THEN 0 WHEN l.bili >= 12 THEN 4 WHEN l.bili >= 6 THEN 3
         WHEN l.bili >= 2 THEN 2 WHEN l.bili >= 1.2 THEN 1 ELSE 0 END AS liver_sofa1,
    CASE WHEN v.ne > 0.1 OR v.epi > 0.1 OR v.dopa > 15 THEN 4
         WHEN v.ne > 0 OR v.epi > 0 OR v.ne_epi_unknown OR v.dopa > 5 THEN 3
         WHEN v.dopa > 0 OR v.dopa_unknown OR v.dobu THEN 2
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
UPDATE sofa2_neuro.sofa1_day1
SET sofa1_total = resp_sofa1 + coag_sofa1 + liver_sofa1 + cv_sofa1 + renal_sofa1 + cns_sofa1;
