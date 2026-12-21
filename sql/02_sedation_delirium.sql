-- =====================================================================
-- 02_sedation_delirium.sql  镇静时间段 + 谵妄治疗用药
-- 输出：sofa2_neuro.sedation_episode, sofa2_neuro.delirium_drug
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1) 持续镇静：inputevents 中 Continuous Med
--    镇静药：丙泊酚、咪达唑仑、右美托咪定、劳拉西泮、氯胺酮、戊巴比妥
--    神经肌肉阻滞剂：顺阿曲库铵、罗库溴铵、维库溴铵
--    芬太尼单独标记（opioid），主分析不算镇静，可在敏感性分析中纳入
--    预设：右美托咪定算“镇静”，不算“谵妄治疗药”（写进方法学）
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.sedation_raw;
CREATE TABLE sofa2_neuro.sedation_raw AS
SELECT ie.stay_id, ie.itemid, ie.starttime, ie.endtime,
    CASE
        WHEN ie.itemid IN (222168, 221668, 225150, 229420, 221385, 221712, 225156) THEN 'sedative'
        WHEN ie.itemid IN (221555, 229233, 222062) THEN 'nmb'
        WHEN ie.itemid IN (221744, 225942) THEN 'opioid'
    END AS drug_class
FROM mimiciv_icu.inputevents ie
JOIN sofa2_neuro.cohort c ON c.stay_id = ie.stay_id
WHERE ie.itemid IN (222168, 221668, 225150, 229420, 221385, 221712, 225156,
                    221555, 229233, 222062, 221744, 225942)
  AND ie.ordercategorydescription = 'Continuous Med'
  AND ie.rate > 0
  AND ie.endtime > ie.starttime;

-- 合并重叠/相邻（间隔 <= 1 h）的输注为镇静“发作段”（sedative + nmb）
DROP TABLE IF EXISTS sofa2_neuro.sedation_episode;
CREATE TABLE sofa2_neuro.sedation_episode AS
WITH s AS (
    SELECT stay_id, starttime, endtime
    FROM sofa2_neuro.sedation_raw
    WHERE drug_class IN ('sedative', 'nmb')
),
o AS (
    SELECT s.*,
        MAX(endtime) OVER (PARTITION BY stay_id ORDER BY starttime, endtime
                           ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS prev_max_end
    FROM s
),
g AS (
    SELECT o.*,
        SUM(CASE WHEN prev_max_end IS NULL
                   OR starttime > prev_max_end + INTERVAL '1 hour' THEN 1 ELSE 0 END)
            OVER (PARTITION BY stay_id ORDER BY starttime, endtime) AS episode_no
    FROM o
)
SELECT stay_id, episode_no,
       MIN(starttime) AS sed_start,
       MAX(endtime)   AS sed_end
FROM g
GROUP BY stay_id, episode_no;

CREATE INDEX ON sofa2_neuro.sedation_episode (stay_id);

-- ---------------------------------------------------------------------
-- 2) 谵妄治疗用药（SOFA-2 脑部：需要药物治疗谵妄 -> 至少 1 分）
--    抗精神病药：氟哌啶醇、喹硫平、奥氮平、利培酮、齐拉西酮、阿立哌唑
--    官方脚注 e：短期或长期用药都计 1 分，所以长效/缓释剂型也纳入（long_acting 标记，供敏感性分析）
--    来源：hosp.emar（实际给药记录）+ icu.inputevents 氟哌啶醇 221824
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.delirium_drug;
CREATE TABLE sofa2_neuro.delirium_drug AS
SELECT c.stay_id, e.charttime, e.medication AS drug, 'emar' AS source,
       (e.medication ~* '(decanoate|pamoate|long acting|lauroxil|extended.release)') AS long_acting
FROM mimiciv_hosp.emar e
JOIN sofa2_neuro.cohort c ON c.hadm_id = e.hadm_id
WHERE e.medication ~* '(haloperidol|haldol|quetiapine|seroquel|olanzapine|zyprexa|risperidone|ziprasidone|aripiprazole)'
  AND e.event_txt IN ('Administered', 'Delayed Administered', 'Partial Administered',
                      'Administered in Other Location')
  AND e.charttime IS NOT NULL
UNION ALL
SELECT ie.stay_id, ie.starttime, 'Haloperidol (inputevents)', 'inputevents', FALSE
FROM mimiciv_icu.inputevents ie
JOIN sofa2_neuro.cohort c ON c.stay_id = ie.stay_id
WHERE ie.itemid = 221824;

CREATE INDEX ON sofa2_neuro.delirium_drug (stay_id);

-- ---------------------------------------------------------------------
-- 3) 敏感性分析用标记：慢性精神疾病（可能是长期抗精神病药，而非治疗谵妄）
--    ICD-10 F20-F29, F30-F31；ICD-9 295-298
-- ---------------------------------------------------------------------
DROP TABLE IF EXISTS sofa2_neuro.psych_flag;
CREATE TABLE sofa2_neuro.psych_flag AS
SELECT c.stay_id,
    MAX(CASE WHEN (d.icd_version = 10 AND d.icd_code ~ '^F(2[0-9]|3[01])')
               OR (d.icd_version = 9  AND d.icd_code ~ '^29[5-8]') THEN 1 ELSE 0 END) AS chronic_psych,
    -- 入 ICU 前同次住院已用抗精神病药
    MAX(CASE WHEN dd.charttime < c.icu_intime THEN 1 ELSE 0 END) AS antipsychotic_pre_icu
FROM sofa2_neuro.cohort c
LEFT JOIN mimiciv_hosp.diagnoses_icd d ON d.hadm_id = c.hadm_id
LEFT JOIN sofa2_neuro.delirium_drug dd ON dd.stay_id = c.stay_id
GROUP BY c.stay_id;
