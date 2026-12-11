-- =====================================================================
-- eICU-CRD 外部验证：11_cohort.sql  神经重症队列（本地库 eicu，原始表在 public）
-- 输出：sofa2_neuro.cohort, sofa2_neuro.flowchart（库 eicu 内）
--
-- 与 MIMIC 的对应：
--   eICU 没有可靠的“出院主诊断”ICD 排序，用 APACHE 入科诊断（patient.apacheadmissiondx）
--   作为主诊断的替代，这是 eICU 研究的常规做法（写进方法学）
--   AIS  'CVA, cerebrovascular accident/stroke'（eICU 不区分缺血/出血，见下方说明）
--   ICH  'Hemorrhage/hematoma, intracranial'（含手术）
--   SAH  'Subarachnoid hemorrhage/...'（动脉瘤、AVM，含手术）
--   TBI  'Head ... trauma'（单纯头部及合并伤）
--   硬膜下血肿 'Hematoma, subdural'（含手术）无法区分创伤/非创伤，主分析不纳入，
--   用 in_sens_sdh 标记做敏感性分析
--   CVA 中如果 diagnosis 表同时出现脑出血/蛛网膜下腔出血字样，改归 ICH / SAH
--
-- 时间：eICU 全部用相对入科的分钟偏移（offset），第 1 天 = 0–1440 分钟
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS sofa2_neuro;

DROP TABLE IF EXISTS sofa2_neuro.cohort;
CREATE TABLE sofa2_neuro.cohort AS
WITH p AS (
    SELECT p.*,
        CASE WHEN p.age = '> 89' THEN 90
             WHEN p.age ~ '^[0-9]+$' THEN p.age::int END AS age_num,
        CASE
            WHEN p.apacheadmissiondx = 'CVA, cerebrovascular accident/stroke' THEN 'AIS'
            WHEN p.apacheadmissiondx ~* '^Hemorrhage/hematoma.?.?intracranial' THEN 'ICH'
            WHEN p.apacheadmissiondx ~* '^Subarachnoid hemorrhage' THEN 'SAH'
            WHEN p.apacheadmissiondx ~* '^Head.*trauma' THEN 'TBI'
            WHEN p.apacheadmissiondx ~* '^Hematoma,? subdural' THEN 'SDH'
        END AS dx_apache,
        ROW_NUMBER() OVER (PARTITION BY p.uniquepid
                           ORDER BY p.hospitaldischargeyear, p.patienthealthsystemstayid,
                                    p.unitvisitnumber) AS rn_patient
    FROM public.patient p
),
cva_reclass AS (   -- CVA 中 diagnosis 表提示出血的，改归 ICH / SAH
    SELECT d.patientunitstayid,
        BOOL_OR(d.diagnosisstring ~* 'subarachnoid') AS has_sah,
        BOOL_OR(d.diagnosisstring ~* 'intracerebral hemorrhage|hemorrhagic stroke|intracranial hemorrhage') AS has_ich
    FROM public.diagnosis d
    JOIN p ON p.patientunitstayid = d.patientunitstayid AND p.dx_apache = 'AIS'
    GROUP BY d.patientunitstayid
)
SELECT
    p.patientunitstayid AS stay_id,
    p.patienthealthsystemstayid, p.uniquepid, p.hospitalid,
    p.age_num AS age, p.gender, p.ethnicity AS race, p.unittype,
    p.admissionweight, p.unitdischargeoffset,
    p.unitdischargeoffset / 1440.0 AS los_icu,
    p.apacheadmissiondx,
    CASE WHEN p.dx_apache = 'AIS' AND r.has_sah THEN 'SAH'
         WHEN p.dx_apache = 'AIS' AND r.has_ich THEN 'ICH'
         ELSE p.dx_apache END AS neuro_dx,
    (p.dx_apache IN ('AIS', 'ICH', 'SAH', 'TBI')) AS in_primary,
    (p.dx_apache = 'SDH') AS in_sens_sdh,
    CASE WHEN p.hospitaldischargestatus = 'Expired' THEN 1
         WHEN p.hospitaldischargestatus = 'Alive' THEN 0 END AS hospital_expire_flag,
    CASE WHEN p.unitdischargestatus = 'Expired' THEN 1
         WHEN p.unitdischargestatus = 'Alive' THEN 0 END AS icu_expire_flag,
    p.hospitaldischargelocation AS discharge_location
FROM p
LEFT JOIN cva_reclass r ON r.patientunitstayid = p.patientunitstayid
WHERE p.dx_apache IS NOT NULL
  AND p.age_num >= 18
  AND p.rn_patient = 1                 -- 每名患者首次住院的首次 ICU
  AND p.unitvisitnumber = 1
  AND p.unitdischargeoffset >= 1440    -- ICU ≥ 24 h
  AND p.hospitaldischargestatus IN ('Alive', 'Expired');   -- 结局已知

CREATE INDEX ON sofa2_neuro.cohort (stay_id);

-- 流程图
DROP TABLE IF EXISTS sofa2_neuro.flowchart;
CREATE TABLE sofa2_neuro.flowchart AS
WITH p AS (
    SELECT p.*,
        CASE WHEN p.age = '> 89' THEN 90 WHEN p.age ~ '^[0-9]+$' THEN p.age::int END AS age_num,
        (p.apacheadmissiondx = 'CVA, cerebrovascular accident/stroke'
         OR p.apacheadmissiondx ~* '^Hemorrhage/hematoma.?.?intracranial'
         OR p.apacheadmissiondx ~* '^Subarachnoid hemorrhage'
         OR p.apacheadmissiondx ~* '^Head.*trauma') AS neuro,
        ROW_NUMBER() OVER (PARTITION BY p.uniquepid
                           ORDER BY p.hospitaldischargeyear, p.patienthealthsystemstayid,
                                    p.unitvisitnumber) AS rn_patient
    FROM public.patient p
)
SELECT 1 AS step, 'All ICU stays' AS label, COUNT(*) AS n FROM p
UNION ALL SELECT 2, 'APACHE admission dx = AIS/ICH/SAH/TBI', COUNT(*) FROM p WHERE neuro
UNION ALL SELECT 3, '+ age >= 18', COUNT(*) FROM p WHERE neuro AND age_num >= 18
UNION ALL SELECT 4, '+ first hospital & first ICU stay', COUNT(*) FROM p
          WHERE neuro AND age_num >= 18 AND rn_patient = 1 AND unitvisitnumber = 1
UNION ALL SELECT 5, '+ ICU LOS >= 24 h', COUNT(*) FROM p
          WHERE neuro AND age_num >= 18 AND rn_patient = 1 AND unitvisitnumber = 1 AND unitdischargeoffset >= 1440
UNION ALL SELECT 6, '+ known hospital outcome (final primary cohort)', COUNT(*) FROM p
          WHERE neuro AND age_num >= 18 AND rn_patient = 1 AND unitvisitnumber = 1 AND unitdischargeoffset >= 1440
            AND hospitaldischargestatus IN ('Alive', 'Expired')
ORDER BY step;
