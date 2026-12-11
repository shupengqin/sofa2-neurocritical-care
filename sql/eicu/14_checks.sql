-- =====================================================================
-- eICU：14_checks.sql  核对与描述（只读）
-- 主分析：in_primary AND hosp_infusion（只纳入记录输注药的医院）
-- =====================================================================
\echo '== 1. 流程图 =='
SELECT * FROM sofa2_neuro.flowchart;
SELECT 7 AS step, '+ hospital charts infusions (primary eICU cohort)' AS label, COUNT(*) AS n
FROM sofa2_neuro.cohort WHERE in_primary AND hosp_infusion;

\echo '== 2. 诊断分布与院内死亡率（主分析） =='
SELECT neuro_dx, COUNT(*) AS n, ROUND(100.0 * AVG(hospital_expire_flag), 1) AS mort_pct,
       COUNT(DISTINCT hospitalid) AS hospitals
FROM sofa2_neuro.cohort WHERE in_primary AND hosp_infusion GROUP BY 1 ORDER BY 2 DESC;

\echo '== 3. 第 1 天镇静/插管/谵妄用药 =='
SELECT COUNT(*) AS n,
       COUNT(*) FILTER (WHERE n_gcs = 0)          AS no_gcs,
       COUNT(*) FILTER (WHERE sedated_d1)         AS sedated,
       COUNT(*) FILTER (WHERE presed_unavailable) AS presed_gcs_unavailable,
       COUNT(*) FILTER (WHERE intubated_gcs_d1)   AS intubated,
       SUM(delirium_drug_d1)                      AS delirium_drug
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary AND c.hosp_infusion;

\echo '== 4. 四种脑部算法：各分值人数与院内死亡率 =='
SELECT v.algo, v.score, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('A', b.brain_sofa2_a), ('B', b.brain_sofa2_b),
                           ('C', b.brain_sofa2_c), ('D', b.brain_sofa2_d)) v(algo, score)
WHERE c.in_primary AND c.hosp_infusion
GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== 5. 算法 A 的 0 分组：按“有无镇静前 GCS”拆开 =='
SELECT b.presed_unavailable, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary AND c.hosp_infusion AND b.brain_sofa2_a = 0
GROUP BY 1;

\echo '== 6. 各器官得分分布 =='
SELECT organ, score, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('resp', s.resp_sofa2), ('cv', s.cv_sofa2), ('liver', s.liver_sofa2),
                           ('kidney', s.kidney_sofa2), ('hemostasis', s.hemostasis_sofa2)) v(organ, score)
WHERE c.in_primary AND c.hosp_infusion
GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== 7. 数据来源与缺失 =='
SELECT s.resp_source, COUNT(*) FILTER (WHERE s.uo_reliable) AS uo_reliable,
       COUNT(*) FILTER (WHERE s.miss_creatinine) AS miss_cr, COUNT(*) FILTER (WHERE s.miss_platelets) AS miss_plt,
       COUNT(*) FILTER (WHERE s.miss_bilirubin) AS miss_bili, COUNT(*) FILTER (WHERE s.dose_unknown_d1) AS vaso_dose_unknown,
       COUNT(*) AS n
FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary AND c.hosp_infusion GROUP BY 1;

\echo '== 8. 院内死亡 AUROC（主分析队列 / 全部医院）；对照：APACHE IV 评分 =='
WITH base AS (
    SELECT c.hospital_expire_flag AS y, c.hosp_infusion, v.score_name, v.score
    FROM sofa2_neuro.sofa2_day1 s
    JOIN sofa2_neuro.cohort c USING (stay_id)
    LEFT JOIN (SELECT patientunitstayid, MAX(apachescore) AS apachescore
               FROM public.apachepatientresult WHERE apacheversion = 'IV' AND apachescore >= 0
               GROUP BY 1) ap ON ap.patientunitstayid = c.stay_id
    CROSS JOIN LATERAL (VALUES
        ('SOFA-2 total A (official)', s.sofa2_total_a), ('SOFA-2 total B (raw GCS)', s.sofa2_total_b),
        ('SOFA-2 total C (assume normal)', s.sofa2_total_c), ('SOFA-2 total D (post-sedation)', s.sofa2_total_d),
        ('SOFA-2 total A, single-min MAP', s.sofa2_total_a_singlemap),
        ('SOFA-2 total A, UO for all', s.sofa2_total_a_alluo),
        ('SOFA-2 non-brain', s.sofa2_nonbrain),
        ('Brain A', s.brain_sofa2_a), ('Brain B', s.brain_sofa2_b), ('Brain C', s.brain_sofa2_c), ('Brain D', s.brain_sofa2_d),
        ('APACHE IV score', ap.apachescore)
    ) v(score_name, score)
    WHERE c.in_primary AND v.score IS NOT NULL
),
d AS (
    SELECT 'primary (infusion hospitals)' AS cohort, y, score_name, score FROM base WHERE hosp_infusion
    UNION ALL
    SELECT 'all hospitals', y, score_name, score FROM base
),
r AS (
    SELECT cohort, y, score_name,
        RANK() OVER (PARTITION BY cohort, score_name ORDER BY score)
          + (COUNT(*) OVER (PARTITION BY cohort, score_name, score) - 1) / 2.0 AS rk
    FROM d
)
SELECT cohort, score_name, COUNT(*) AS n,
    ROUND(((SUM(rk) FILTER (WHERE y = 1)) - COUNT(*) FILTER (WHERE y = 1) * (COUNT(*) FILTER (WHERE y = 1) + 1) / 2.0)
          / (COUNT(*) FILTER (WHERE y = 1) * COUNT(*) FILTER (WHERE y = 0))::numeric, 3) AS auroc
FROM r GROUP BY cohort, score_name ORDER BY cohort DESC, auroc DESC;
