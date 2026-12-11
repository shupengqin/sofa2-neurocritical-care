-- =====================================================================
-- 03_brain_score.sql  SOFA-2 脑部评分（入 ICU 第 1 天 = icu_intime 至 +24 h）
-- 依据：Moreno et al. JAMA Netw Open 2025;8(10):e2545040, Table 3 及脚注
--   0 = GCS 15；1 = GCS 13-14 或需要药物治疗谵妄（短期或长期）；
--   2 = GCS 9-12；3 = GCS 6-8；4 = GCS 3-5
--   脚注 c：镇静患者用镇静前最后一次 GCS；若未知，计 0 分
--   脚注 d：GCS 三项无法全部评估时（如插管），用运动评分：
--           遵嘱(6)=0，定位(5)=1，回缩(4)=2，屈曲(3)=3，伸直/无反应(2/1)=4
--   脚注 b：第 1 天缺失值计 0 分
--
-- 四种算法（论文核心比较）：
--   A  官方规则（主分析）：镇静中 -> 镇静前最后一次评估；未知 -> 0 分；插管 -> 运动评分
--   B  原始记录：按记录的 GCS 总分（插管言语 = 1）计分，不考虑镇静
--   C  假定正常：镇静中或插管时视为 GCS 15（mimic-code SOFA-1 的做法）
--   D  同 A，但镇静前评估未知时，改用镇静停止后 72 h 内首次未镇静评估
--      （用到了第 1 天之后的信息，只做敏感性分析）
--   E  修正规则：同 A，但镇静前评估未知时，用当次评估的运动评分计分（不用第 1 天以后的信息）
-- 输出：sofa2_neuro.gcs_obs, sofa2_neuro.gcs_obs_v, sofa2_neuro.brain_day1
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) 逐次 GCS 测量（三项在同一 charttime 齐全）及每次测量的计分
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs;
CREATE TABLE sofa2_neuro.gcs_obs AS
WITH ce AS (
    SELECT ce.stay_id, ce.charttime,
        MAX(CASE WHEN ce.itemid = 220739 THEN ce.valuenum END) AS eyes,
        MAX(CASE WHEN ce.itemid = 223900 THEN ce.valuenum END) AS verbal,
        MAX(CASE WHEN ce.itemid = 223901 THEN ce.valuenum END) AS motor,
        MAX(CASE WHEN ce.itemid = 223900 AND ce.value = 'No Response-ETT' THEN 1 ELSE 0 END) AS verbal_ett
    FROM mimiciv_icu.chartevents ce
    JOIN sofa2_neuro.cohort c ON c.stay_id = ce.stay_id
    WHERE ce.itemid IN (220739, 223900, 223901)
      AND ce.valuenum IS NOT NULL
    GROUP BY ce.stay_id, ce.charttime
),
base AS (
    SELECT ce.*, (eyes + verbal + motor)::int AS gcs_raw
    FROM ce
    WHERE eyes IS NOT NULL AND verbal IS NOT NULL AND motor IS NOT NULL
),
sed AS (   -- 测量时是否处于镇静段（含镇静结束后 1 h 洗脱期）
    SELECT b.*, se.sed_start, se.sed_end
    FROM base b
    LEFT JOIN LATERAL (
        SELECT s.sed_start, s.sed_end
        FROM sofa2_neuro.sedation_episode s
        WHERE s.stay_id = b.stay_id
          AND b.charttime >= s.sed_start
          AND b.charttime <= s.sed_end + INTERVAL '1 hour'
        ORDER BY s.sed_start DESC
        LIMIT 1
    ) se ON TRUE
)
SELECT stay_id, charttime, eyes, verbal, motor, verbal_ett, gcs_raw,
    (sed_start IS NOT NULL) AS sedated, sed_start, sed_end,
    -- 未镇静时按官方规则的计分：插管 -> 运动评分（脚注 d），否则 -> GCS 总分
    CASE
        WHEN verbal_ett = 1 THEN
            CASE WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2
                 WHEN motor = 3 THEN 3 ELSE 4 END
        ELSE
            CASE WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
                 WHEN gcs_raw >= 6 THEN 3 ELSE 4 END
    END AS pts_official,
    -- 原始总分计分（B）
    CASE WHEN gcs_raw >= 15 THEN 0 WHEN gcs_raw >= 13 THEN 1 WHEN gcs_raw >= 9 THEN 2
         WHEN gcs_raw >= 6 THEN 3 ELSE 4 END AS pts_raw,
    -- 运动评分计分（算法 E 用）
    CASE WHEN motor IS NULL THEN NULL WHEN motor >= 6 THEN 0 WHEN motor = 5 THEN 1 WHEN motor = 4 THEN 2
         WHEN motor = 3 THEN 3 ELSE 4 END AS pts_motor
FROM sed;

CREATE INDEX ON sofa2_neuro.gcs_obs (stay_id, charttime);

-- ---------------------------------------------------------------------
-- 2) 四种算法下每次测量的得分
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.gcs_obs_v;
CREATE TABLE sofa2_neuro.gcs_obs_v AS
SELECT g.stay_id, g.charttime, g.sedated, g.verbal_ett, g.gcs_raw, g.motor,
    pre.pts_official  AS pts_presed,
    post.pts_official AS pts_postsed,
    CASE WHEN NOT g.sedated THEN g.pts_official ELSE COALESCE(pre.pts_official, 0) END AS pts_a,
    g.pts_raw AS pts_b,
    CASE WHEN g.sedated OR g.verbal_ett = 1 THEN 0
         ELSE g.pts_raw END AS pts_c,
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, post.pts_official, 0) END AS pts_d,
    -- E（修正规则）：镇静前评估未知时，用当次评估的运动评分代替“计 0 分”；运动评分也缺失才计 0
    CASE WHEN NOT g.sedated THEN g.pts_official
         ELSE COALESCE(pre.pts_official, g.pts_motor, 0) END AS pts_e
FROM sofa2_neuro.gcs_obs g
LEFT JOIN LATERAL (   -- 本次镇静开始前最后一次未镇静评估
    SELECT p.pts_official
    FROM sofa2_neuro.gcs_obs p
    WHERE p.stay_id = g.stay_id AND NOT p.sedated AND p.charttime < g.sed_start
    ORDER BY p.charttime DESC
    LIMIT 1
) pre ON g.sedated
LEFT JOIN LATERAL (   -- 本次镇静停止后 72 h 内首次未镇静评估
    SELECT q.pts_official
    FROM sofa2_neuro.gcs_obs q
    WHERE q.stay_id = g.stay_id AND NOT q.sedated
      AND q.charttime > g.sed_end
      AND q.charttime <= g.sed_end + INTERVAL '72 hour'
    ORDER BY q.charttime
    LIMIT 1
) post ON g.sedated;

-- ---------------------------------------------------------------------
-- 3) 第 1 天汇总：取最差（最高）分，再与谵妄用药取大
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.brain_day1;
CREATE TABLE sofa2_neuro.brain_day1 AS
WITH w AS (
    SELECT c.stay_id,
        COUNT(g.charttime)                                        AS n_gcs,
        COALESCE(BOOL_OR(g.sedated), FALSE)                       AS sedated_d1,
        COALESCE(BOOL_OR(g.sedated AND g.pts_presed IS NULL), FALSE) AS presed_unavailable,
        COALESCE(BOOL_OR(g.verbal_ett = 1), FALSE)                AS intubated_gcs_d1,
        MIN(g.gcs_raw)                                            AS gcs_raw_min,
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
    LEFT JOIN sofa2_neuro.gcs_obs_v g
           ON g.stay_id = c.stay_id
          AND g.charttime >= c.icu_intime
          AND g.charttime <  c.icu_intime + INTERVAL '24 hour'
    GROUP BY c.stay_id
),
dd AS (
    SELECT c.stay_id,
           1 AS delirium_drug_d1,
           MAX(CASE WHEN d.long_acting THEN 1 ELSE 0 END) AS delirium_drug_long_acting
    FROM sofa2_neuro.cohort c
    JOIN sofa2_neuro.delirium_drug d
      ON d.stay_id = c.stay_id
     AND d.charttime >= c.icu_intime
     AND d.charttime <  c.icu_intime + INTERVAL '24 hour'
    GROUP BY c.stay_id
)
SELECT w.*,
    COALESCE(dd.delirium_drug_d1, 0)          AS delirium_drug_d1,
    COALESCE(dd.delirium_drug_long_acting, 0) AS delirium_drug_long_acting,
    GREATEST(w.gcs_pts_a, COALESCE(dd.delirium_drug_d1, 0)) AS brain_sofa2_a,
    GREATEST(w.gcs_pts_b, COALESCE(dd.delirium_drug_d1, 0)) AS brain_sofa2_b,
    GREATEST(w.gcs_pts_c, COALESCE(dd.delirium_drug_d1, 0)) AS brain_sofa2_c,
    GREATEST(w.gcs_pts_d, COALESCE(dd.delirium_drug_d1, 0)) AS brain_sofa2_d,
    GREATEST(w.gcs_pts_e, COALESCE(dd.delirium_drug_d1, 0)) AS brain_sofa2_e,
    f.cns AS cns_sofa1_mimiccode      -- mimic-code first_day_sofa 的 SOFA-1 中枢评分
FROM w
LEFT JOIN dd USING (stay_id)
LEFT JOIN mimiciv_derived.first_day_sofa f ON f.stay_id = w.stay_id;
