-- =====================================================================
-- AmsterdamUMCdb v1.0.2：原始表建表（本地库 umcdb，只需运行一次）
-- 由 sql/umcdb/00_load_raw.ps1 调用：先运行本文件建表，再用 psql \copy 逐表导入，最后建索引
--   （路径含中文时服务器端 COPY 会报编码错误，所以用客户端 \copy）
-- 原始 CSV 为 WIN1252 编码；时间为相对本次入 ICU 的毫秒数
-- numericitems（76 GB）不整表导入：01_cohort.sql 之后由 filter_numeric.py 按队列和时间窗筛选再导入
-- =====================================================================
\set ON_ERROR_STOP 1

DROP TABLE IF EXISTS public.admissions;
CREATE TABLE public.admissions (
    patientid int, admissionid int, admissioncount int, location text, urgency int, origin text,
    admittedat bigint, admissionyeargroup text, dischargedat bigint, lengthofstay int, destination text,
    gender text, agegroup text, dateofdeath bigint, weightgroup text, weightsource text,
    heightgroup text, heightsource text, specialty text);

DROP TABLE IF EXISTS public.listitems;
CREATE TABLE public.listitems (
    admissionid int, itemid int, item text, valueid int, value text, measuredat bigint,
    registeredat bigint, registeredby text, updatedat bigint, updatedby text, islabresult int);

DROP TABLE IF EXISTS public.drugitems;
CREATE TABLE public.drugitems (
    admissionid int, orderid int, ordercategoryid int, ordercategory text, itemid int, item text,
    isadditive int, isconditional int, rate numeric, rateunit text, rateunitid int, ratetimeunitid int,
    doserateperkg int, dose numeric, doseunit text, doserateunit text, doseunitid int, doserateunitid int,
    administered numeric, administeredunit text, administeredunitid int, action text,
    start bigint, stop bigint, duration bigint, solutionitemid int, solutionitem text,
    solutionadministered numeric, solutionadministeredunit text, fluidin numeric, iscontinuous int);

DROP TABLE IF EXISTS public.processitems;
CREATE TABLE public.processitems (admissionid int, itemid int, item text, start bigint, stop bigint, duration bigint);

DROP TABLE IF EXISTS public.procedureorderitems;
CREATE TABLE public.procedureorderitems (
    admissionid int, orderid int, ordercategoryid int, ordercategoryname text, itemid int, item text,
    registeredat bigint, registeredby text);

-- 筛选后的 numericitems（由 filter_numeric.py 生成的 CSV 导入）
DROP TABLE IF EXISTS public.numericitems;
CREATE TABLE public.numericitems (
    admissionid int, itemid int, item text, tag text, value numeric, unitid int, unit text, comment text,
    measuredat bigint, registeredat bigint, registeredby text, updatedat bigint, updatedby text,
    islabresult int, fluidout numeric);
