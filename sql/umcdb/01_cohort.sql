-- =====================================================================
-- AmsterdamUMCdb：01_cohort.sql  神经重症队列（本地库 umcdb，原始表在 public）
-- 输出：sofa2_neuro.cohort, sofa2_neuro.flowchart, sofa2_neuro.dx_raw
--
-- 诊断来源（AmsterdamUMCdb 没有 ICD）：
--   1) NICE APACHE IV 入科诊断（itemid 18671，“组 - 诊断”合一，2010 年后普遍记录）
--   2) 无 APACHE IV 诊断，或 APACHE IV 只是笼统类别（Neurologic medical/surgery, other；Coma；
--      Trauma medical/surgery, other）时，用本院分级诊断（D_ 系列条目）的末级诊断；
--      笼统创伤类别下的本院“脑出血/蛛网膜下腔出血”视为创伤性，归 TBI
--      （本院“Neurochirurgisch Trauma”含脊柱外伤，所以 APACHE IV 有具体诊断时以 APACHE IV 为准）
--   每个系统取每次入科最后一次更新的记录（= 最终入科诊断）；不用 SEC_（次要诊断）条目
--   与 eICU 一致：AIS / ICH / SAH / TBI 进主分析；硬膜下血肿（无法区分创伤与否）只进敏感性分析；
--   硬膜外血肿不纳入（eICU 的 APACHE 分类同样不纳入）
--   本院分级诊断没有缺血性卒中条目，所以 AIS 只能来自 APACHE IV
--
-- 时间：原始数据为相对首次入 ICU 的毫秒数；本库分析中统一换算为相对本次入科的分钟（off）
-- 结局：AmsterdamUMCdb 没有出院时间，主要结局用 28 天死亡（死亡日期来自与人口登记的链接），
--       ICU 死亡（出科去向 = Overleden）作敏感性分析
-- 年龄、体重只有分组：年龄取组中值（80+ 记 85）用于校正模型，体重取组中值
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS sofa2_neuro;

DROP TABLE IF EXISTS sofa2_neuro.dx_raw;
CREATE TABLE sofa2_neuro.dx_raw AS
WITH a4 AS (
    SELECT DISTINCT ON (admissionid) admissionid, value
    FROM public.listitems WHERE itemid = 18671
    ORDER BY admissionid, updatedat DESC, measuredat DESC
),
dsys AS (
    SELECT DISTINCT ON (admissionid) admissionid, item, value
    FROM public.listitems
    WHERE item LIKE 'D\_%' AND itemid <> 13110 AND item NOT LIKE 'D\_Subgroep%'
    ORDER BY admissionid, updatedat DESC, measuredat DESC
),
x AS (
    SELECT COALESCE(a4.admissionid, d.admissionid) AS admissionid,
        a4.value AS apache4_dx, d.item AS d_item, d.value AS d_value,
        CASE
            WHEN a4.value = 'Non-operative neurologic - CVA, cerebrovascular accident/stroke' THEN 'AIS'
            WHEN a4.value ~ '^(Non|Post)-operative neurologic - Hemorrhage/hematoma.?.?intracranial' THEN 'ICH'
            WHEN a4.value ~ '^(Non|Post)-operative neurologic - Subarachnoid hemorrhage' THEN 'SAH'
            WHEN a4.value ~ '^(Non|Post)-operative trauma - Head' THEN 'TBI'
            WHEN a4.value ~ '^(Non|Post)-operative neurologic - Hematoma, subdural' THEN 'SDH'
        END AS dx_a4,
        CASE
            WHEN d.value = 'Intracerebraal haematoom' THEN 'ICH'
            WHEN d.value ~ '^(Aneurysma chir\. bij S|Aneurysma Coiling bij SAB|S\.A\.B\.|Vaatspasme protocol)' THEN 'SAH'
            WHEN d.value IN ('Neurochirurgisch Trauma', 'Hoofdtrauma (niet operatief)', 'Hoofdtrauma (operatief)') THEN 'TBI'
            WHEN d.value LIKE 'Subduraal haematoom%' THEN 'SDH'
        END AS dx_d
    FROM a4 FULL JOIN dsys d ON d.admissionid = a4.admissionid
)
, y AS (
    SELECT x.*,
        (apache4_dx ~ ' - (Neurologic medical, other|Neurologic surgery, other|Coma/change in level of consciousness)') AS a4_nonspec_neuro,
        (apache4_dx ~ ' - Trauma (medical|surgery), other') AS a4_nonspec_trauma
    FROM x
)
SELECT y.admissionid, y.apache4_dx, y.d_item, y.d_value, y.dx_a4, y.dx_d,
    CASE WHEN dx_a4 IS NOT NULL THEN dx_a4
         WHEN apache4_dx IS NULL THEN dx_d
         -- APACHE IV 只给了笼统的神经类别：用本院诊断细化
         WHEN a4_nonspec_neuro THEN dx_d
         -- APACHE IV 为笼统的创伤类别：本院诊断中的脑出血/蛛网膜下腔出血视为创伤性 -> TBI
         WHEN a4_nonspec_trauma AND dx_d IN ('ICH', 'SAH', 'TBI') THEN 'TBI'
         WHEN a4_nonspec_trauma AND dx_d = 'SDH' THEN 'SDH'
    END AS dx,
    CASE WHEN dx_a4 IS NOT NULL THEN 'APACHE IV'
         WHEN apache4_dx IS NULL THEN 'local'
         ELSE 'APACHE IV + local' END AS dx_source
FROM y;
CREATE INDEX ON sofa2_neuro.dx_raw (admissionid);

DROP TABLE IF EXISTS sofa2_neuro.cohort;
CREATE TABLE sofa2_neuro.cohort AS
SELECT
    a.admissionid AS stay_id, a.patientid, a.admissioncount, a.location, a.urgency, a.origin,
    a.admissionyeargroup, a.specialty, a.agegroup, a.weightgroup,
    CASE a.agegroup WHEN '18-39' THEN 30 WHEN '40-49' THEN 45 WHEN '50-59' THEN 55
                    WHEN '60-69' THEN 65 WHEN '70-79' THEN 75 WHEN '80+' THEN 85 END AS age,
    CASE a.gender WHEN 'Man' THEN 'M' WHEN 'Vrouw' THEN 'F' END AS gender,
    NULL::text AS race,
    (a.dischargedat - a.admittedat) / 86400000.0 AS los_icu,
    (a.location = 'MC') AS is_stepdown,           -- medium care（降级病房），与 MIMIC 一致只在敏感性分析中剔除
    d.dx AS neuro_dx, d.dx_source, d.apache4_dx, d.d_value,
    (d.dx IN ('AIS', 'ICH', 'SAH', 'TBI')) AS in_primary,
    (d.dx = 'SDH') AS in_sens_sdh,
    CASE WHEN a.dateofdeath IS NOT NULL AND a.dateofdeath - a.admittedat <= 28::bigint * 86400000 THEN 1 ELSE 0 END AS death_28d,
    CASE WHEN a.dateofdeath IS NOT NULL AND a.dateofdeath - a.admittedat <= 90::bigint * 86400000 THEN 1 ELSE 0 END AS death_90d,
    CASE WHEN a.destination = 'Overleden' THEN 1 ELSE 0 END AS icu_expire_flag,
    a.admittedat, a.dischargedat, a.dateofdeath, a.destination
FROM public.admissions a
JOIN sofa2_neuro.dx_raw d ON d.admissionid = a.admissionid
WHERE d.dx IS NOT NULL
  AND a.admissioncount = 1                          -- 每名患者首次入 ICU（数据库只收成人）
  AND a.dischargedat - a.admittedat >= 86400000;    -- ICU ≥ 24 h
CREATE INDEX ON sofa2_neuro.cohort (stay_id);

DROP TABLE IF EXISTS sofa2_neuro.flowchart;
CREATE TABLE sofa2_neuro.flowchart AS
WITH b AS (
    SELECT a.*, d.dx, (d.admissionid IS NOT NULL) AS has_dx
    FROM public.admissions a LEFT JOIN sofa2_neuro.dx_raw d ON d.admissionid = a.admissionid
)
SELECT 1 AS step, 'All ICU/MCU admissions' AS label, COUNT(*) AS n FROM b
UNION ALL SELECT 2, 'Admission diagnosis recorded', COUNT(*) FROM b WHERE has_dx
UNION ALL SELECT 3, 'Admission dx = AIS/ICH/SAH/TBI', COUNT(*) FROM b WHERE dx IN ('AIS', 'ICH', 'SAH', 'TBI')
UNION ALL SELECT 4, '+ first ICU admission of the patient', COUNT(*) FROM b
          WHERE dx IN ('AIS', 'ICH', 'SAH', 'TBI') AND admissioncount = 1
UNION ALL SELECT 5, '+ ICU LOS >= 24 h (final primary cohort)', COUNT(*) FROM b
          WHERE dx IN ('AIS', 'ICH', 'SAH', 'TBI') AND admissioncount = 1 AND dischargedat - admittedat >= 86400000
ORDER BY step;
