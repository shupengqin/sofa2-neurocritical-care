-- =====================================================================
-- 01_cohort.sql  神经重症队列（MIMIC-IV v3.1，PostgreSQL）
-- 依赖：mimiciv_hosp, mimiciv_icu, mimiciv_derived（mimic-code concepts）
-- 输出：sofa2_neuro.neuro_dx, sofa2_neuro.cohort, sofa2_neuro.flowchart
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS sofa2_neuro;

-- ---------------------------------------------------------------------
-- 1) 神经诊断：每次住院每个诊断类别取最小 seq_num
--    AIS  缺血性卒中        ICD-10 I63      ICD-9 433.x1 / 434.x1
--    ICH  非创伤性脑出血    ICD-10 I61      ICD-9 431
--    SAH  非创伤性蛛网膜下腔出血 ICD-10 I60  ICD-9 430
--    TBI  颅脑外伤          ICD-10 S06      ICD-9 800-801, 803-804, 850-854
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.neuro_dx;
CREATE TABLE sofa2_neuro.neuro_dx AS
WITH d AS (
    SELECT hadm_id, seq_num, icd_version, icd_code,
        CASE
            WHEN icd_version = 10 AND icd_code LIKE 'I63%' THEN 'AIS'
            WHEN icd_version = 10 AND icd_code LIKE 'I61%' THEN 'ICH'
            WHEN icd_version = 10 AND icd_code LIKE 'I60%' THEN 'SAH'
            WHEN icd_version = 10 AND icd_code LIKE 'S06%' THEN 'TBI'
            WHEN icd_version = 9  AND icd_code ~ '^43[34][0-9]1$' THEN 'AIS'
            WHEN icd_version = 9  AND icd_code LIKE '431%' THEN 'ICH'
            WHEN icd_version = 9  AND icd_code LIKE '430%' THEN 'SAH'
            WHEN icd_version = 9  AND icd_code ~ '^(80[0134]|85[0-4])' THEN 'TBI'
        END AS neuro_dx
    FROM mimiciv_hosp.diagnoses_icd
)
SELECT hadm_id, neuro_dx, MIN(seq_num) AS min_seq
FROM d
WHERE neuro_dx IS NOT NULL
GROUP BY hadm_id, neuro_dx;

CREATE INDEX ON sofa2_neuro.neuro_dx (hadm_id);

-- ---------------------------------------------------------------------
-- 2) 队列
--    主分析：主诊断（seq_num = 1）为神经诊断
--    敏感性分析：dx_seq <= 3 的患者（列 in_sens_seq3）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.cohort;
CREATE TABLE sofa2_neuro.cohort AS
WITH best_dx AS (   -- 每次住院取排序最靠前的神经诊断
    SELECT DISTINCT ON (hadm_id) hadm_id, neuro_dx, min_seq AS dx_seq
    FROM sofa2_neuro.neuro_dx
    ORDER BY hadm_id, min_seq,
             CASE neuro_dx WHEN 'TBI' THEN 1 WHEN 'ICH' THEN 2 WHEN 'SAH' THEN 3 ELSE 4 END
)
SELECT
    i.subject_id, i.hadm_id, i.stay_id,
    i.admission_age AS age, i.gender, i.race,
    i.admittime, i.dischtime, i.icu_intime, i.icu_outtime,
    i.los_icu, i.los_hospital,
    s.first_careunit,
    -- Neuro Intermediate / Neuro Stepdown 是降级病房，留作敏感性分析剔除
    (s.first_careunit IN ('Neuro Intermediate', 'Neuro Stepdown')) AS is_stepdown,
    b.neuro_dx, b.dx_seq,
    (b.dx_seq = 1) AS in_primary,
    (b.dx_seq <= 3) AS in_sens_seq3,
    -- 结局
    i.hospital_expire_flag,
    i.dod,
    CASE WHEN i.dod IS NOT NULL
          AND i.dod <= (i.icu_intime::date + INTERVAL '90 day') THEN 1 ELSE 0 END AS death_90d,
    CASE WHEN i.dod IS NOT NULL
          AND i.dod <= (i.icu_intime::date + INTERVAL '28 day') THEN 1 ELSE 0 END AS death_28d,
    a.discharge_location
FROM mimiciv_derived.icustay_detail i
JOIN mimiciv_icu.icustays s   ON s.stay_id = i.stay_id
JOIN mimiciv_hosp.admissions a ON a.hadm_id = i.hadm_id
JOIN best_dx b                ON b.hadm_id = i.hadm_id
WHERE i.admission_age >= 18
  AND i.first_hosp_stay
  AND i.first_icu_stay
  AND i.los_icu >= 1           -- ICU 住院 >= 24 h，保证有完整的第 1 天
  AND b.dx_seq <= 3;

CREATE INDEX ON sofa2_neuro.cohort (stay_id);

-- ---------------------------------------------------------------------
-- 3) 流程图计数（论文 Figure 1）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.flowchart;
CREATE TABLE sofa2_neuro.flowchart AS
WITH base AS (
    SELECT i.*, b.min_seq
    FROM mimiciv_derived.icustay_detail i
    LEFT JOIN (SELECT hadm_id, MIN(min_seq) AS min_seq
               FROM sofa2_neuro.neuro_dx GROUP BY hadm_id) b
           ON b.hadm_id = i.hadm_id
)
SELECT 1 AS step, 'All ICU stays' AS label, COUNT(*) AS n FROM base
UNION ALL SELECT 2, 'Primary neuro diagnosis (seq_num = 1)', COUNT(*) FROM base WHERE min_seq = 1
UNION ALL SELECT 3, '+ age >= 18', COUNT(*) FROM base WHERE min_seq = 1 AND admission_age >= 18
UNION ALL SELECT 4, '+ first hospital & first ICU stay', COUNT(*) FROM base
          WHERE min_seq = 1 AND admission_age >= 18 AND first_hosp_stay AND first_icu_stay
UNION ALL SELECT 5, '+ ICU LOS >= 24 h (final primary cohort)', COUNT(*) FROM base
          WHERE min_seq = 1 AND admission_age >= 18 AND first_hosp_stay AND first_icu_stay AND los_icu >= 1
ORDER BY step;
