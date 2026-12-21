-- =====================================================================
-- 04_checks.sql  核对与描述（只读，主分析队列 in_primary）
-- =====================================================================
\echo '== 1. 流程图 =='
SELECT * FROM sofa2_neuro.flowchart;

\echo '== 2. 诊断分布与院内死亡率 =='
SELECT neuro_dx, COUNT(*) AS n, ROUND(100.0 * AVG(hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.cohort WHERE in_primary GROUP BY 1 ORDER BY 2 DESC;

\echo '== 3. 第 1 天镇静/插管/谵妄用药 =='
SELECT COUNT(*) AS n,
       COUNT(*) FILTER (WHERE n_gcs = 0)          AS no_gcs,
       COUNT(*) FILTER (WHERE sedated_d1)         AS sedated,
       COUNT(*) FILTER (WHERE presed_unavailable) AS presed_gcs_unavailable,
       COUNT(*) FILTER (WHERE intubated_gcs_d1)   AS intubated,
       SUM(delirium_drug_d1)                      AS delirium_drug
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary;

\echo '== 4. 四种算法：各分值人数与院内死亡率 =='
SELECT v.algo, v.score, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.brain_day1 b
JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('A', b.brain_sofa2_a), ('B', b.brain_sofa2_b),
                           ('C', b.brain_sofa2_c), ('D', b.brain_sofa2_d)) v(algo, score)
WHERE c.in_primary
GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== 5. 算法 A 的 0 分组：按“有无镇静前 GCS”拆开 =='
SELECT COALESCE(presed_unavailable, FALSE) AS presed_unavailable,
       COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary AND b.brain_sofa2_a = 0
GROUP BY 1;

\echo '== 6. A 与 B / C / D 的重新分级交叉表（A 行 x D 列） =='
SELECT brain_sofa2_a AS a,
       COUNT(*) FILTER (WHERE brain_sofa2_d = 0) AS d0,
       COUNT(*) FILTER (WHERE brain_sofa2_d = 1) AS d1,
       COUNT(*) FILTER (WHERE brain_sofa2_d = 2) AS d2,
       COUNT(*) FILTER (WHERE brain_sofa2_d = 3) AS d3,
       COUNT(*) FILTER (WHERE brain_sofa2_d = 4) AS d4
FROM sofa2_neuro.brain_day1 b JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary GROUP BY 1 ORDER BY 1;

\echo '== 7. 各器官 SOFA-2 得分分布（主队列） =='
SELECT organ, score, COUNT(*) AS n
FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('resp', s.resp_sofa2), ('cv', s.cv_sofa2), ('liver', s.liver_sofa2),
                           ('kidney', s.kidney_sofa2), ('hemostasis', s.hemostasis_sofa2)) v(organ, score)
WHERE c.in_primary
GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== 8. 呼吸评分数据来源 =='
SELECT resp_source, COUNT(*) FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
WHERE c.in_primary GROUP BY 1;

\echo '== 9. 院内死亡的 AUROC（Mann-Whitney，含并列秩；仅作快速核对，正式分析请在 R/Python 中做 DeLong） =='
WITH d AS (
    SELECT c.hospital_expire_flag AS y, v.score_name, v.score
    FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
    CROSS JOIN LATERAL (VALUES
        ('SOFA-2 total A (official)', s.sofa2_total_a), ('SOFA-2 total B (raw GCS)', s.sofa2_total_b),
        ('SOFA-2 total C (assume normal)', s.sofa2_total_c), ('SOFA-2 total D (post-sedation)', s.sofa2_total_d),
        ('SOFA-2 total A, single-min MAP', s.sofa2_total_a_singlemap),
        ('SOFA-2 total A, UO for all', s.sofa2_total_a_alluo),
        ('SOFA-2 non-brain', s.sofa2_nonbrain), ('SOFA-1 total (mimic-code)', s.sofa1_total),
        ('Brain A', s.brain_sofa2_a), ('Brain B', s.brain_sofa2_b), ('Brain C', s.brain_sofa2_c), ('Brain D', s.brain_sofa2_d)
    ) v(score_name, score)
    WHERE c.in_primary AND v.score IS NOT NULL
),
r AS (
    SELECT y, score_name,
        RANK() OVER (PARTITION BY score_name ORDER BY score)
          + (COUNT(*) OVER (PARTITION BY score_name, score) - 1) / 2.0 AS rk
    FROM d
)
SELECT score_name,
    ROUND(((SUM(rk) FILTER (WHERE y = 1)) - COUNT(*) FILTER (WHERE y = 1) * (COUNT(*) FILTER (WHERE y = 1) + 1) / 2.0)
          / (COUNT(*) FILTER (WHERE y = 1) * COUNT(*) FILTER (WHERE y = 0))::numeric, 3) AS auroc
FROM r GROUP BY score_name ORDER BY auroc DESC;

\echo '== 10. 心血管评分：持续低血压（主）对比 单次最低 MAP（敏感性），各分值人数与院内死亡率 =='
SELECT v.def, v.score, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('sustained', s.cv_sofa2), ('single_min', s.cv_sofa2_singlemin)) v(def, score)
WHERE c.in_primary
GROUP BY 1, 2 ORDER BY 1, 2;

\echo '== 11. 肾脏评分：尿量限可靠收集者（主）对比 所有患者用尿量（敏感性），按是否插尿管 =='
SELECT v.def, s.uo_reliable, v.score, COUNT(*) AS n, ROUND(100.0 * AVG(c.hospital_expire_flag), 1) AS mort_pct
FROM sofa2_neuro.sofa2_day1 s JOIN sofa2_neuro.cohort c USING (stay_id)
CROSS JOIN LATERAL (VALUES ('reliable_only', s.kidney_sofa2), ('all_uo', s.kidney_sofa2_alluo)) v(def, score)
WHERE c.in_primary
GROUP BY 1, 2, 3 ORDER BY 1, 2, 3;
