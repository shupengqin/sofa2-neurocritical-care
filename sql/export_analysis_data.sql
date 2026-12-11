-- =====================================================================
-- 导出两库分析数据集（个体水平数据：只存本地，受 PhysioNet 数据使用协议约束，不得外传）
-- 用法（在 F:\claude\sofa2_neuro 目录下）：
--   psql ... -d mimiciv31 -v db=mimic -f sql\export_analysis_data.sql
--   psql ... -d eicu      -v db=eicu  -f sql\export_analysis_data.sql
-- =====================================================================
\if :{?db}
\else
  \echo '请用 -v db=mimic 或 -v db=eicu 指定数据库'
  \quit
\endif

\set ON_ERROR_STOP 1

SELECT (:'db' = 'mimic') AS is_mimic \gset

\if :is_mimic
\copy (SELECT 'MIMIC-IV' AS source, c.stay_id, NULL::int AS hospitalid, c.age, c.gender, c.race, c.neuro_dx, c.in_primary, c.is_stepdown, NULL::boolean AS hosp_infusion, c.hospital_expire_flag, c.death_28d, c.death_90d, c.los_icu, b.sedated_d1, b.presed_unavailable, b.intubated_gcs_d1, b.delirium_drug_d1, b.n_gcs, b.gcs_pts_known, b.motor_pts_unknown, s.brain_sofa2_a, s.brain_sofa2_b, s.brain_sofa2_c, s.brain_sofa2_d, s.brain_sofa2_e, s.resp_sofa2, s.cv_sofa2, s.cv_sofa2_singlemin, s.liver_sofa2, s.kidney_sofa2, s.kidney_sofa2_alluo, s.hemostasis_sofa2, s.uo_reliable, s.resp_source, s.miss_bilirubin, s.miss_platelets, s.miss_creatinine, s.sofa2_nonbrain, s.sofa2_total_a, s.sofa2_total_b, s.sofa2_total_c, s.sofa2_total_d, s.sofa2_total_e, s.sofa2_total_a_singlemap, s.sofa2_total_a_alluo, s.sofa1_total, s.cns_sofa1, sp.sapsii, o.oasis, NULL::numeric AS apachescore, s.resp_sofa1 AS s1_resp, s.cv_sofa1 AS s1_cv, s.liver_sofa1 AS s1_liver, s.kidney_sofa1 AS s1_renal, s.coag_sofa1 AS s1_coag, rc.vent_d1, rc.nmb_d1, rc.propofol_d1, rc.benzo_d1, rc.dex_d1, rc.sed_hours_d1, rc.first_sed_hours, rc.surgical, rc.adm_source, rc.charlson FROM sofa2_neuro.cohort c JOIN sofa2_neuro.sofa2_day1 s USING (stay_id) JOIN sofa2_neuro.brain_day1 b USING (stay_id) LEFT JOIN sofa2_neuro.rev_cov rc ON rc.stay_id = c.stay_id LEFT JOIN mimiciv_derived.sapsii sp ON sp.stay_id = c.stay_id LEFT JOIN mimiciv_derived.oasis o ON o.stay_id = c.stay_id) TO 'data/mimic_analysis.csv' WITH (FORMAT csv, HEADER true)
\copy (SELECT step, label, n FROM sofa2_neuro.flowchart ORDER BY step) TO 'data/mimic_flowchart.csv' WITH (FORMAT csv, HEADER true)
\copy (SELECT * FROM sofa2_neuro.brain_washout ORDER BY stay_id, wmin) TO 'data/mimic_washout.csv' WITH (FORMAT csv, HEADER true)
\else
\copy (SELECT 'eICU-CRD' AS source, c.stay_id, c.hospitalid, c.age, c.gender, c.race, c.neuro_dx, c.in_primary, NULL::boolean AS is_stepdown, c.hosp_infusion, c.hospital_expire_flag, NULL::int AS death_28d, NULL::int AS death_90d, c.los_icu, b.sedated_d1, b.presed_unavailable, b.intubated_gcs_d1, b.delirium_drug_d1, b.n_gcs, b.gcs_pts_known, b.motor_pts_unknown, s.brain_sofa2_a, s.brain_sofa2_b, s.brain_sofa2_c, s.brain_sofa2_d, s.brain_sofa2_e, s.resp_sofa2, s.cv_sofa2, s.cv_sofa2_singlemin, s.liver_sofa2, s.kidney_sofa2, s.kidney_sofa2_alluo, s.hemostasis_sofa2, s.uo_reliable, s.resp_source, s.miss_bilirubin, s.miss_platelets, s.miss_creatinine, s.sofa2_nonbrain, s.sofa2_total_a, s.sofa2_total_b, s.sofa2_total_c, s.sofa2_total_d, s.sofa2_total_e, s.sofa2_total_a_singlemap, s.sofa2_total_a_alluo, s1.sofa1_total, s1.cns_sofa1, NULL::int AS sapsii, NULL::int AS oasis, ap.apachescore, s1.resp_sofa1 AS s1_resp, s1.cv_sofa1 AS s1_cv, s1.liver_sofa1 AS s1_liver, s1.renal_sofa1 AS s1_renal, s1.coag_sofa1 AS s1_coag, rc.vent_d1, rc.nmb_d1, rc.propofol_d1, rc.benzo_d1, rc.dex_d1, rc.sed_hours_d1, rc.first_sed_hours, rc.surgical, rc.adm_source, rc.charlson FROM sofa2_neuro.cohort c JOIN sofa2_neuro.sofa2_day1 s USING (stay_id) JOIN sofa2_neuro.brain_day1 b USING (stay_id) LEFT JOIN sofa2_neuro.rev_cov rc ON rc.stay_id = c.stay_id LEFT JOIN sofa2_neuro.sofa1_day1 s1 ON s1.stay_id = c.stay_id LEFT JOIN (SELECT patientunitstayid, MAX(apachescore) AS apachescore FROM public.apachepatientresult WHERE apacheversion = 'IV' AND apachescore >= 0 GROUP BY 1) ap ON ap.patientunitstayid = c.stay_id WHERE c.in_primary OR c.in_sens_sdh) TO 'data/eicu_analysis.csv' WITH (FORMAT csv, HEADER true)
\copy (SELECT step, label, n, NULL::int AS hospitals FROM sofa2_neuro.flowchart UNION ALL SELECT 7, '+ hospital charts infusions (primary eICU cohort)', COUNT(*), COUNT(DISTINCT hospitalid) FROM sofa2_neuro.cohort WHERE in_primary AND hosp_infusion UNION ALL SELECT 8, 'hospitals in step 6', NULL, COUNT(DISTINCT hospitalid) FROM sofa2_neuro.cohort WHERE in_primary ORDER BY 1) TO 'data/eicu_flowchart.csv' WITH (FORMAT csv, HEADER true)
\copy (SELECT * FROM sofa2_neuro.brain_washout ORDER BY stay_id, wmin) TO 'data/eicu_washout.csv' WITH (FORMAT csv, HEADER true)
\endif
