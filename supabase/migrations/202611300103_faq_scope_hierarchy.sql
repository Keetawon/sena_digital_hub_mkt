begin;

-- FAQ scope hierarchy. A standard question is owned by exactly one level and,
-- at business level, by one business. An unanswered question is listed only on
-- the tab that owns it; other levels see it once an applicable answer exists.
-- Crawled clusters are filed once at their true level and near-duplicates are
-- folded, so editors answer LivNex, Solar and corporate-policy questions once.
-- No answer, version, decision or Auth record is rewritten.

-- 1. Question ownership -------------------------------------------------------
alter table hub.faq_questions
  add column owner_scope_id text,
  add constraint faq_questions_owner_scope_check check (
    owner_scope_id is null
    or default_level <> 'corporate'
       and owner_scope_id = btrim(owner_scope_id) and char_length(owner_scope_id) between 1 and 100);

-- Sub-business questions were approved without an owner. Backfill metadata only:
-- text, status, approval and the frozen version payloads stay as reviewed.
update hub.faq_questions q
   set default_level = 'business',
       owner_scope_id = case when q.question_key like 'solar\_%' escape '\' then 'solar'
                             when q.question_key like 'senx\_%' escape '\' then 'senx'
                             else 'ngernsod_jaidee' end
 where q.owner_scope_id is null
   and (q.question_key like 'solar\_%' escape '\' or q.question_key like 'senx\_%' escape '\'
        or q.question_key like 'ngernsod\_%' escape '\');

do $migration$
declare d text;
begin
  -- W6 wrapped the writer; the reviewed body lives in the _before_scopes function.
  d:=replace(pg_get_functiondef('hub.save_faq_question_before_scopes(text,integer,jsonb)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$declare actor uuid; prior hub.faq_questions; edited hub.faq_questions; begin$old$,
    $new$declare actor uuid; prior hub.faq_questions; edited hub.faq_questions; owner text; begin$new$);
  d:=hub.content_definition_replace(d,
    $old$'property_types','is_core','show_on_project_pages','web_sort','ai_exposure')) then$old$,
    $new$'property_types','is_core','show_on_project_pages','web_sort','ai_exposure','owner_scope_id')) then$new$);
  d:=hub.content_definition_replace(d,
    $old$if key in ('project_availability','project_installments') and edited.answer_kind<>'handoff' then$old$,
    $new$-- The owner is a scope of the question's own level. Omitting the key keeps it, null clears it,
  -- and a corporate question is always company-wide.
  owner:=case when body ? 'owner_scope_id' then nullif(btrim(coalesce(body->>'owner_scope_id','')),'') else prior.owner_scope_id end;
  if edited.default_level='corporate' and body ? 'owner_scope_id' and owner is not null then
   raise exception 'A corporate question is company-wide and has no owner' using errcode='23514'; end if;
  if edited.default_level='corporate' then owner:=null; end if;
  if owner is not null and not (case edited.default_level
    when 'business' then exists(select 1 from hub.businesses o where o.code=owner)
    when 'brand' then exists(select 1 from hub.brands o where o.public_brand_id=owner and o.deleted_at is null)
    when 'programme' then owner in ('LIVNEX','LIVNEX_GOLD','RENTNEX','RENTNEX_BENEFIT','RENTNEX_INVEST')
    when 'project_group' then exists(select 1 from staging.dw_project_groups o where o.project_group_id=owner)
    when 'project' then exists(select 1 from staging.rem_projects o where o.rem_project_id=owner)
    when 'unit_type' then exists(select 1 from hub.commercial_types o where o.id::text=owner and o.deleted_at is null)
    else false end) then
   raise exception 'Question owner must be an existing scope of its level' using errcode='23514'; end if;
  if key in ('project_availability','project_installments') and edited.answer_kind<>'handoff' then$new$);
  d:=hub.content_definition_replace(d,
    $old$insert into hub.faq_questions(question_key,topic,default_level,question_template,alt_questions,answer_kind,fact_keys,property_types,$old$,
    $new$insert into hub.faq_questions(question_key,topic,default_level,owner_scope_id,question_template,alt_questions,answer_kind,fact_keys,property_types,$new$);
  d:=hub.content_definition_replace(d,$old$values(key,edited.topic,edited.default_level,edited.question_template,$old$,
    $new$values(key,edited.topic,edited.default_level,owner,edited.question_template,$new$);
  d:=hub.content_definition_replace(d,
    $old$on conflict(question_key) do update set topic=excluded.topic,default_level=excluded.default_level,question_template=excluded.question_template,$old$,
    $new$on conflict(question_key) do update set topic=excluded.topic,default_level=excluded.default_level,owner_scope_id=excluded.owner_scope_id,question_template=excluded.question_template,$new$);
  execute d;

  -- The bank editor lists the businesses a business-level question can belong to.
  d:=replace(pg_get_functiondef('hub.faq_question_list()'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$return jsonb_build_object('items',coalesce((select jsonb_agg(to_jsonb(q) order by web_sort,question_key) from hub.faq_questions q),'[]'),$old$,
    $new$return jsonb_build_object('scope_owners',jsonb_build_object(
     'businesses',(select coalesce(jsonb_agg(jsonb_build_object('id',code,'name',label) order by case code when 'residential' then 0 when 'solar' then 1 when 'senx' then 2 when 'ngernsod_jaidee' then 3 else 9 end,code),'[]') from hub.businesses),
     'programmes',array['LIVNEX','LIVNEX_GOLD','RENTNEX','RENTNEX_BENEFIT','RENTNEX_INVEST']),
   'items',coalesce((select jsonb_agg(to_jsonb(q) order by web_sort,question_key) from hub.faq_questions q),'[]'),$new$);
  execute d;

  -- Scope ownership is part of the reviewed question record shown in history.
  d:=replace(pg_get_functiondef('hub.workspace_history_fields(text,jsonb)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,
    $old$'fact_keys','property_types','default_level','is_core','show_on_project_pages','status','revision']$old$,
    $new$'fact_keys','property_types','default_level','owner_scope_id','is_core','show_on_project_pages','status','revision']$new$);
  execute d;

  -- A question owned by another business, brand, programme or group never applies to a project.
  d:=replace(pg_get_functiondef('hub.compose_project_faq(uuid,text,text,boolean,boolean)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,
    $old$cell:=jsonb_build_object('question_key',q.question_key,'question_label',coalesce(q.question_template->>locale,q.question_template->>'th'));$old$,
    $new$continue when q.owner_scope_id is not null and not (case q.default_level
     when 'business' then hub.business_project_matches(q.owner_scope_id,p.rem_project_id)
     when 'brand' then exists(select 1 from hub.brands ob where ob.id=p.brand_id and ob.public_brand_id=q.owner_scope_id and ob.deleted_at is null)
     when 'programme' then exists(select 1 from hub.project_programmes pp where pp.project_id=p.id and upper(pp.programme_key)=q.owner_scope_id and pp.participating)
     when 'project_group' then exists(select 1 from staging.dw_projects od where od.rem_project_id=p.rem_project_id and od.source_record->>'rem_project_group_id'=q.owner_scope_id)
     else q.default_level in ('project','unit_type') end);
   cell:=jsonb_build_object('question_key',q.question_key,'question_label',coalesce(q.question_template->>locale,q.question_template->>'th'));$new$);
  -- A merged duplicate is never offered as a legacy answer candidate.
  d:=hub.content_definition_replace(d,
    $old$from staging.faq_clusters c where c.suggested_question_key=q.question_key and p.rem_project_id=any(c.project_ids)$old$,
    $new$from staging.faq_clusters c where c.suggested_question_key=q.question_key and p.rem_project_id=any(c.project_ids) and c.superseded_by is null$new$);
  execute d;

  -- Project overview tasks list unanswered project-level questions only; an unanswered
  -- corporate, brand or programme question is the task of the tab that owns it.
  d:=replace(pg_get_functiondef('hub.workspace_page(text,text,text)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,
    $old$   if item->>'state' in ('waiting_for_fact','missing','hold') then$old$,
    $new$   if item->>'state' in ('waiting_for_fact','missing','hold')
    and (item->>'state'<>'missing' or exists(select 1 from hub.faq_questions own where own.question_key=item->>'question_key' and own.default_level='project')) then$new$);
  execute d;

  d:=replace(pg_get_functiondef('hub.workspace_legacy_faq_candidates(uuid[])'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,
    $old$from staging.faq_clusters c where k.id=any(c.member_candidate_ids)),'[]')))$old$,
    $new$from staging.faq_clusters c where k.id=any(c.member_candidate_ids) and c.superseded_by is null),'[]')))$new$);
  execute d;

  -- A cluster resolved from its classified owner opens that owner's tab.
  d:=replace(pg_get_functiondef('hub.workspace_resolve(uuid,uuid,text)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$if kind='business' then$old$,
    $new$if c.scope_ref is not null then ref:=c.scope_ref;
 elsif kind='business' then$new$);
  execute d;
end $migration$;

-- 2. Cluster scope classification ---------------------------------------------
alter table staging.faq_clusters
  add column scope_ref text,
  add column macro_key text,
  add column superseded_by uuid references staging.faq_clusters(id) on delete set null,
  add column classified_at timestamptz,
  add constraint faq_clusters_scope_ref_check check (scope_ref is null or scope_ref = btrim(scope_ref) and char_length(scope_ref) between 1 and 100),
  add constraint faq_clusters_superseded_check check (superseded_by is distinct from id);

-- Deterministic rules over the normalized cluster template. Decided clusters and
-- question-bank suggestions keep their level; only the remaining suggestions move.
create function staging.faq_cluster_scope(question_template text, current_level text, project_ids text[], brand_ids text[], basis text)
returns table(scope_level text, scope_ref text, macro_key text, reason text)
language sql stable set search_path = pg_catalog, pg_temp as $$
  with patterns as (select
    '(liv\s*nex|ลิฟเน็ก|เช่าออม|กองทุนแรกเข้า|rent\s*nex|เรนท์เน็ก)'::text as programme,
    '(โครงการมีระบบ(เช่าออม|liv\s*nex|rent\s*nex)|โครงการมีโปรแกรม\s*(liv\s*nex|rent\s*nex))'::text as programme_participation,
    '(rent\s*nex[^ ]*\s+invest|เรนท์เน็ก.*อินเวสต์|rentnex_invest|อินเวสต์.*rent\s*nex)'::text as programme_invest,
    '(โอน|ยื่นกู้ผ่านก่อนครบ)'::text as programme_transfer,
    '(ระยะเวลา|กี่ปี|สัญญา)'::text as programme_term,
    '(ดอกเบี้ย)'::text as programme_interest,
    '(แรกเข้า|ใช้เงินเท่าไหร่เพื่อเข้า|เงินก้อนแรก)'::text as programme_upfront,
    '(เดือนละเท่าไหร่|เดือนละเท่าไร|จ่ายเดือนละ|ผ่อนเริ่มต้น|เริ่มต้นเดือนละ|เริ่มต้นเท่าไร|คิดค่าเช่าออม|ค่าเช่าออมเท่าไหร่)'::text as programme_payment,
    '(บูโร|แบล็คลิสต์|เครดิต|กู้ไม่ผ่าน|กู้ธนาคาร|ยื่นกู้|เงินเดือน|รายได้|คุณสมบัติ|เข้าร่วม)'::text as programme_eligibility,
    '(solar|โซลาร์|โซล่าร์)'::text as solar,
    '(ลดค่าไฟ|ประหยัดค่าไฟ|ลดภาระ|ลดค่าใช้จ่าย|คุ้ม|ประโยชน์|คาร์บอน|อายุการใช้งาน|ประกัน|ดูแลรักษา|หลังการขาย|บำรุง)'::text as solar_benefit,
    '(อายุการใช้งาน|ประกัน|ดูแลรักษา|หลังการขาย|บำรุง)'::text as solar_care,
    '(sen\s*x|เซ็น\s*เอกซ์)'::text as senx,
    '(เงินสดใจดี|ngern\s*sod)'::text as ngernsod,
    '(ประกัน|บริการหลังการขาย|ดูแล|ช่วยเหลือ|ติดต่อ|call\s*center)'::text as sub_care,
    '(ดอกเบี้ย|อัตรา|ค่าใช้จ่าย|ค่าบริการ|ราคา|ค่าธรรมเนียม|ผ่อน|คืนเงิน)'::text as sub_rates,
    '(คืออะไร|เงื่อนไข|คุณสมบัติ|เอกสาร|สมัคร|ขั้นตอน|ใช้บริการ|ยื่น)'::text as sub_terms,
    '(แบรนด์|brand)'::text as brand_word,
    '(คืออะไร|มีที่มา|มีทำเล|มีโครงการ|มีกี่โครงการ|ทั้งหมดกี่โครงการ|พัฒนาโดย|ผู้พัฒนา|เจาะกลุ่มลูกค้า|กลุ่มลูกค้า|มีข้อดี|dna)'::text as brand_topic,
    '(ติดบูโร|ติดเครดิตบูโร|บูโร|แบล็คลิสต์|เครดิตบูโร)'::text as corporate_bureau,
    '(เงินเดือน|รายได้)'::text as corporate_income,
    '(หลังการขาย|ดูแลลูกบ้าน)'::text as corporate_care,
    '(ปิดหนี้)'::text as corporate_debt,
    '(กู้ไม่ผ่าน|กู้ธนาคารไม่ผ่าน|ยื่นกู้ไม่ผ่าน|กู้ไม่ได้)'::text as corporate_rejected,
    '(เอกสาร)'::text as corporate_documents,
    '(1775|call\s*center|สำนักงานใหญ่|บริษัท\s*เสนา|(^|[^ก-ฮ])เสนา\s*(คือ|เป็น)|sena\s*group|sena\s*development|เกี่ยวกับเสนา|ใครคือเสนา)'::text as corporate_company,
    '(ราคา|ค่าส่วนกลาง|ค่าสวนกลาง|กี่ยูนิต|จำนวนยูนิต|กี่อาคาร|กี่ชั้น|กี่เฟส|ที่จอดรถ|ที่จอด|จอดรถ|ห้องว่าง|ยูนิตว่าง|ว่างอยู่|สร้างเสร็จ|พร้อมเข้าอยู่|พร้อมอยู่|แล้วเสร็จ|แถม|โปรโมชั่น|โปรโมชัน|ส่วนลด|ห้องกี่แบบ|มีกี่แบบ|แบบบ้าน|แบบห้อง|รูปแบบห้อง|พื้นที่ใช้สอย|เพดาน|ev\s*charger|กี่กิโลวัตต์|\mkw\M|\mkwh\M)'::text as commercial_fact,
    '(ตั้งอยู่|ทำเล|โลเคชั่น|ที่ตั้ง|สถานที่|ใกล้|รถไฟฟ้า|bts|mrt|lrt|สถานี|เดินทาง|สิ่งอำนวยความสะดวก|ส่วนกลาง|facility|facilities|จุดเด่น|แนวคิด|รักษาความปลอดภัย|รถรับ|shuttle|ติดต่อ|เปิดกี่โมง|เวลาทำการ|เปิดทำการ|เลี้ยงสัตว์|สัตว์เลี้ยง|ออกแบบ|สไตล์|เหมาะกับใคร|เหมาะแก่|furnished|บริการ|ทางเข้า|ลาน|สวน|ฟิตเนส|สระว่ายน้ำ|ความปลอดภัย|คาร์บอน)'::text as group_fact,
    '(ตั้งอยู่|ที่ตั้ง|ทำเล|โลเคชั่น|ที่อยู่|อยู่ใกล้|อยู่ห่าง|ห่างจาก|เดินทาง|ทางด่วน|ถนน|กี่อาคาร|กี่ชั้น|กี่ยูนิต|จำนวนยูนิต|กี่เฟส|กี่คัน|ที่จอดรถ|ที่จอด|จอดรถ|สิทธิ์จอด|ค่าส่วนกลาง|ค่าสวนกลาง|ห้องกี่แบบ|มีกี่แบบ|มีห้องกี่|แบบบ้าน|แบบห้อง|รูปแบบห้อง|ห้องรูปแบบ|แบบไหน|รูปแบบใด|รูปแบบไหน|บ้านแบบ|พื้นที่ใช้สอย|พื้นที่|ขนาด|หน้ากว้าง|เพดาน|กี่ห้องนอน|มีห้องอะไร|มีห้องนอน|ห้องพัก|bedroom|1\s*bed|2\s*bed|studio|cloud\s*space|simplex|kc[-\s]?out|type\s*[ab]\M|ราคา|เริ่มต้นเท่าไหร่|ผ่อน|ดาวน์|เงินจอง|จองเท่าไหร่|สร้างเสร็จ|พร้อมเข้าอยู่|พร้อมอยู่|แล้วเสร็จ|ห้องว่าง|ยูนิตว่าง|ว่างอยู่|รถไฟฟ้า|bts|mrt|lrt|ใกล้รถ|สถานี|รถรับ|shuttle|สถานที่|สำคัญ|ห้าง|โรงพยาบาล|โรงเรียน|มหาวิทยาลัย|ตลาด|ใกล้เคียง|ใกล้|สิ่งอำนวยความสะดวก|ส่วนกลาง|สวนส่วนกลาง|facility|facilities|ฟิตเนส|สระว่ายน้ำ|party\s*area|rooftop|sky\s*facility|ลาน|สวน|ev\s*charger|รถยนต์ไฟฟ้า|ชาร์จ|\mev\M|กี่กิโลวัตต์|กิโลวัตต์|ติดตั้งโซลาร์|ติดตั้ง\s*solar|\mkw\M|\mkwh\M|แถม|โปรโมชั่น|โปรโมชัน|ส่วนลด|ฟรี|รักษาความปลอดภัย|cctv|กล้องวงจร|จุดเด่น|แนวคิด|วัสดุ|ออกแบบ|สไตล์|furnished|เฟอร์นิเจอร์|เลี้ยงสัตว์|สัตว์เลี้ยง|สำนักงานขาย|เปิดกี่โมง|เวลาทำการ|เปิดทำการ|นัดหมาย|ติดต่อ|line\s*id|messenger|เบอร์|โทรศัพท์|ดาวน์โหลด|โบรชัวร์|ภาพ|รูป|วิดีโอ|แปลน|master\s*plan|แบนเนอร์|เหมาะกับใคร|เหมาะแก่|น่าลงทุน|คุ้ม|ปล่อยเช่า|home\s*office|ร้านค้า|โฮมออฟฟิศ|เป็นโครงการ|ประเภทใด|ลิงก์|ไฟดับ|แอป|สมาร์ต|smart|pm\s*2|ฝุ่น|เทคโนโลยี|ระบบ|บริการรถ|มีรถ|พิกัด|เป็นรูปแบบ|ประหยัดไฟ|ประหยัดพลังงาน|ลดคาร์บอน|ของแถม|ความเป็นส่วนตัว|ผ่อนตรง|ยี่ห้อ|inverter|battery|แบตเตอรี่|เช็คการผลิตไฟ|zero\s*energy|ห้องนอนชั้นล่าง|ห้องเอนกประสงค์|ชั้น\s*[0-9])'::text as project_fact),
  input as (
    select lower(btrim(coalesce(question_template,''))) as t,
           coalesce(nullif(current_level,''),'project') as prior_level,
           coalesce(basis,'heuristic') as basis),
  owner_scope as (
    select (select count(*) from hub.brands b where b.deleted_at is null and b.rem_brand_id = any(brand_ids)) as brands,
           (select min(b.public_brand_id) from hub.brands b where b.deleted_at is null and b.rem_brand_id = any(brand_ids)) as brand_id,
           -- A cluster grouped across brands still names one brand in its question.
           (select count(*) from staging.rem_brands r join hub.brands nb on nb.rem_brand_id=r.rem_brand_id and nb.deleted_at is null
              where char_length(lower(r.brand_name_rem)) >= 3
                and position(lower(r.brand_name_rem) in lower(btrim(coalesce(question_template,'')))) > 0) as named_brands,
           (select min(nb.public_brand_id) from staging.rem_brands r join hub.brands nb on nb.rem_brand_id=r.rem_brand_id and nb.deleted_at is null
              where char_length(lower(r.brand_name_rem)) >= 3
                and position(lower(r.brand_name_rem) in lower(btrim(coalesce(question_template,'')))) > 0) as named_brand_id,
           (select count(*) from staging.dw_projects d where d.rem_project_id = any(project_ids)
              and coalesce(d.source_record->>'rem_project_group_id','') <> '') as grouped,
           (select count(distinct d.source_record->>'rem_project_group_id') from staging.dw_projects d
              where d.rem_project_id = any(project_ids) and coalesce(d.source_record->>'rem_project_group_id','') <> '') as groups,
           (select min(d.source_record->>'rem_project_group_id') from staging.dw_projects d
              where d.rem_project_id = any(project_ids) and coalesce(d.source_record->>'rem_project_group_id','') <> '') as group_id),
  flags as (
    select i.t, i.prior_level, i.basis,
           i.t ~ p.programme as programme,
           i.t ~ p.programme_participation as participation,
           i.t !~ p.commercial_fact as noncommercial,
           i.t ~ p.solar as solar,
           i.t ~ p.solar_benefit as solar_benefit,
           i.t ~ p.senx as senx,
           i.t ~ p.ngernsod as ngernsod,
           i.t ~ p.brand_word as brand_word,
           i.t ~ p.brand_topic as brand_topic,
           i.t ~ (p.corporate_bureau||'|'||p.corporate_income||'|'||p.corporate_care||'|'||p.corporate_debt||'|'||p.corporate_rejected||'|'||p.corporate_documents||'|'||p.corporate_company) as corporate_word,
           i.t ~ p.group_fact as group_fact,
           i.t ~ p.project_fact as project_fact,
           p.programme_invest, p.programme_transfer, p.programme_term, p.programme_interest, p.programme_upfront,
           p.programme_payment, p.programme_eligibility, p.solar_care, p.sub_care, p.sub_rates, p.sub_terms,
           p.corporate_bureau, p.corporate_income, p.corporate_care, p.corporate_debt, p.corporate_rejected, p.corporate_documents
    from input i cross join patterns p),
  decision as (
    select case
      when f.basis = 'question_bank' then 'bank'
      when f.programme and not f.participation and f.noncommercial then
        'programme:' || (case when f.t ~ f.programme_invest then 'rentnex_invest'
                                when f.t ~ '(rent\s*nex|เรนท์เน็ก)' then 'rentnex' else 'livnex' end)
        || ':' || (case when f.t ~ f.programme_transfer then 'transfer'
                       when f.t ~ f.programme_term then 'term'
                       when f.t ~ f.programme_interest then 'interest'
                       when f.t ~ f.programme_upfront then 'upfront'
                       when f.t ~ f.programme_payment then 'payment'
                       when f.t ~ f.programme_eligibility then 'eligibility' else 'overview' end)
      when f.solar and f.solar_benefit and f.noncommercial then
        'business:solar:' || (case when f.t ~ f.solar_care then 'care' when f.t ~ '(คาร์บอน)' then 'carbon' else 'benefit' end)
      when f.senx then 'business:senx:' || (case when f.t ~ f.sub_care then 'care' when f.t ~ f.sub_rates then 'rates' when f.t ~ f.sub_terms then 'terms' else 'general' end)
      when f.ngernsod then 'business:ngernsod_jaidee:' || (case when f.t ~ f.sub_care then 'care' when f.t ~ f.sub_rates then 'rates' when f.t ~ f.sub_terms then 'terms' else 'general' end)
      when f.brand_word and f.brand_topic and (o.brands = 1 or o.named_brands = 1)
        then 'brand:' || coalesce(case when o.brands = 1 then o.brand_id end, o.named_brand_id)
      when f.corporate_word and f.noncommercial then
        'corporate:' || (case when f.t ~ f.corporate_bureau then 'credit_bureau'
                              when f.t ~ f.corporate_income then 'income'
                              when f.t ~ f.corporate_care then 'after_sales'
                              when f.t ~ f.corporate_debt then 'debt_closure'
                              when f.t ~ f.corporate_rejected then 'loan_rejected'
                              when f.t ~ f.corporate_documents then 'booking_documents' else 'company' end)
      when o.grouped = cardinality(project_ids) and o.groups = 1 and cardinality(project_ids) > 1 and f.group_fact and f.noncommercial then
        'project_group:' || o.group_id || ':' || (case
          when f.t ~ '(ตั้งอยู่|ทำเล|โลเคชั่น|ที่ตั้ง|สถานที่|ใกล้|รถไฟฟ้า|bts|mrt|lrt|สถานี|เดินทาง|ทางเข้า)' then 'location'
          when f.t ~ '(สิ่งอำนวยความสะดวก|ส่วนกลาง|facility|facilities|ลาน|สวน|ฟิตเนส|สระว่ายน้ำ|บริการ)' then 'facilities'
          when f.t ~ '(จุดเด่น|แนวคิด|ออกแบบ|สไตล์|เหมาะ)' then 'concept'
          when f.t ~ '(รักษาความปลอดภัย|ความปลอดภัย)' then 'security'
          when f.t ~ '(ติดต่อ|เปิดกี่โมง|เวลาทำการ|เปิดทำการ)' then 'contact' else 'other' end)
      when f.project_fact then 'project'
      -- A corporate suggestion that no rule recognises was promoted by volume alone.
      when f.prior_level = 'corporate' then 'project'
      else 'keep' end as verdict,
      f.prior_level
    from flags f cross join owner_scope o)
  select case split_part(verdict, ':', 1)
           when 'bank' then prior_level when 'keep' then prior_level
           when 'programme' then 'programme' when 'business' then 'business' when 'brand' then 'brand'
           when 'corporate' then 'corporate' when 'project_group' then 'project_group' else 'project' end,
         case split_part(verdict, ':', 1)
           when 'programme' then upper(split_part(verdict, ':', 2))
           when 'business' then split_part(verdict, ':', 2)
           when 'brand' then substr(verdict, 7)
           when 'corporate' then 'sena'
           when 'project_group' then split_part(verdict, ':', 2)
           else null end,
         case when split_part(verdict, ':', 1) in ('bank', 'keep', 'project') then null else verdict end,
         verdict
  from decision;
$$;

-- Idempotent. dry_run reports the plan without writing. Only undecided, unmerged
-- clusters move; the largest cluster of each macro topic stays and the other open
-- duplicates point at it, so no evidence, decision or candidate link is removed.
create function staging.faq_clusters_classify(dry_run boolean default true) returns jsonb
language plpgsql set search_path = pg_catalog, pg_temp as $$
declare result jsonb; moved integer := 0; folded integer := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('faq-clusters', 0));
  if to_regclass('pg_temp.faq_cluster_scope_plan') is not null then drop table pg_temp.faq_cluster_scope_plan; end if;
  create temporary table faq_cluster_scope_plan as
  with open_clusters as (
    select c.id, c.sort_key, c.template, c.suggested_level, c.scope_ref, c.macro_key, c.member_candidate_ids,
           s.scope_level, s.scope_ref as plan_ref, s.macro_key as plan_macro, s.reason
    from staging.faq_clusters c
    cross join lateral staging.faq_cluster_scope(c.template, c.suggested_level, c.project_ids, c.brand_ids, c.suggestion_basis) s
    where c.superseded_by is null and not exists (select 1 from hub.faq_intake_decisions d where d.cluster_id = c.id)
  ), ranked as (
    select o.*,
      first_value(o.id) over (partition by o.plan_macro order by cardinality(o.member_candidate_ids) desc, o.sort_key, o.id) as keep_id,
      row_number() over (partition by o.plan_macro order by cardinality(o.member_candidate_ids) desc, o.sort_key, o.id) as rank_in_macro
    from open_clusters o
  )
  select r.id, r.sort_key, r.template, r.suggested_level, r.scope_level, r.plan_ref, r.plan_macro, r.reason,
         case when r.plan_macro is not null and r.rank_in_macro > 1 then r.keep_id end as supersede_into,
         cardinality(r.member_candidate_ids) as member_count
  from ranked r;

  select jsonb_build_object(
    'dry_run', dry_run,
    'clusters', (select count(*) from staging.faq_clusters),
    'considered', (select count(*) from faq_cluster_scope_plan),
    'before', (select coalesce(jsonb_object_agg(x.level, x.n order by x.level), '{}'::jsonb)
      from (select suggested_level as level, count(*) as n from staging.faq_clusters where superseded_by is null group by 1) x),
    'after', (select coalesce(jsonb_object_agg(x.level, x.n order by x.level), '{}'::jsonb)
      from (select coalesce(p.scope_level, c.suggested_level) as level, count(*) as n
            from staging.faq_clusters c left join faq_cluster_scope_plan p on p.id = c.id
            where c.superseded_by is null and p.supersede_into is null group by 1) x),
    'moved', (select coalesce(jsonb_object_agg(x.move, x.n order by x.move), '{}'::jsonb)
      from (select suggested_level || '>' || scope_level as move, count(*) as n from faq_cluster_scope_plan
            where scope_level is distinct from suggested_level group by 1) x),
    'reasons', (select coalesce(jsonb_object_agg(x.reason, x.n order by x.reason), '{}'::jsonb)
      from (select coalesce(plan_macro, reason) as reason, count(*) as n from faq_cluster_scope_plan group by 1) x),
    'macro_groups', (select count(distinct plan_macro) from faq_cluster_scope_plan where plan_macro is not null),
    'superseded_now', (select count(*) from faq_cluster_scope_plan p join staging.faq_clusters c on c.id = p.id
                       where p.supersede_into is not null and c.superseded_by is null),
    'superseded_total', (select count(*) from faq_cluster_scope_plan where supersede_into is not null),
    'rows', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'sort_key', sort_key, 'template', template,
               'from', suggested_level, 'to', scope_level, 'scope_ref', plan_ref, 'macro_key', plan_macro, 'reason', reason,
               'superseded_by', supersede_into, 'member_count', member_count) order by sort_key), '[]')
      from faq_cluster_scope_plan where scope_level is distinct from suggested_level or plan_macro is not null)
  ) into result;

  if dry_run then return result; end if;
  update staging.faq_clusters c
     set suggested_level = p.scope_level, scope_ref = p.plan_ref, macro_key = p.plan_macro, classified_at = clock_timestamp()
    from faq_cluster_scope_plan p
   where p.id = c.id and (c.suggested_level, c.scope_ref, c.macro_key) is distinct from (p.scope_level, p.plan_ref, p.plan_macro);
  get diagnostics moved = row_count;
  update staging.faq_clusters c
     set superseded_by = p.supersede_into, classified_at = clock_timestamp()
    from faq_cluster_scope_plan p
   where p.id = c.id and p.supersede_into is not null and c.superseded_by is distinct from p.supersede_into;
  get diagnostics folded = row_count;
  return result || jsonb_build_object('updated_rows', moved, 'superseded_rows', folded);
end $$;

do $migration$
declare report jsonb;
begin
  report := staging.faq_clusters_classify(false);
  raise notice 'FAQ cluster scope classification: updated %, superseded %, macro groups %',
    report->>'updated_rows', report->>'superseded_rows', report->>'macro_groups';
end $migration$;

do $migration$
declare d text;
begin
  -- Every regeneration classifies its new clusters before operators see them.
  d:=replace(pg_get_functiondef('staging.replace_faq_clusters(text,text,jsonb)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$get diagnostics inserted=row_count;$old$,
    $new$get diagnostics inserted=row_count;
 perform staging.faq_clusters_classify(false);$new$);
  execute d;

  d:=replace(pg_get_functiondef('hub.faq_intake_clusters(jsonb,integer,integer)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$select c.*,hub.faq_intake_state(c.id) s from hub.content_cluster_rows() c$old$,
    $new$select c.*,hub.faq_intake_state(c.id) s from hub.content_cluster_rows() c where c.superseded_by is null$new$);
  d:=hub.content_definition_replace(d,$old$'suggested_level',p.suggested_level,'suggested_kind',p.suggested_kind,'suggestion_basis',p.suggestion_basis,'status',p.s)$old$,
    $new$'suggested_level',p.suggested_level,'scope_ref',p.scope_ref,'suggested_kind',p.suggested_kind,'suggestion_basis',p.suggestion_basis,'status',p.s)$new$);
  execute d;

  d:=replace(pg_get_functiondef('hub.faq_intake_cluster(uuid)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$'status',hub.faq_intake_state(c.id),$old$,
    $new$'status',hub.faq_intake_state(c.id),'scope_ref',c.scope_ref,'macro_key',c.macro_key,
   'superseded_by',c.superseded_by,'superseded_by_sort_key',(select k.sort_key from staging.faq_clusters k where k.id=c.superseded_by),
   'superseded_by_template',(select k.template from staging.faq_clusters k where k.id=c.superseded_by),$new$);
  execute d;

  d:=replace(pg_get_functiondef('hub.decide_faq_cluster(uuid,integer,text,jsonb)'::regprocedure),chr(13),'');
  d:=hub.content_definition_replace(d,$old$if c.revision is distinct from expected then raise exception 'Cluster changed' using errcode='40001'; end if;$old$,
    $new$if c.revision is distinct from expected then raise exception 'Cluster changed' using errcode='40001'; end if;
  if c.superseded_by is not null then raise exception 'This cluster is merged into another cluster; decide the remaining cluster' using errcode='23514'; end if;$new$);
  execute d;
end $migration$;

-- 3. Workspace FAQ: list a question on a tab only when that level owns it ---------
CREATE OR REPLACE FUNCTION hub.workspace_faq(kind text, ref text, phase text DEFAULT NULL::text, query text DEFAULT ''::text, after_key text DEFAULT NULL::text, page_size integer DEFAULT 50, locale text DEFAULT 'th'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
declare p hub.projects;scope_kind text:=kind;scope_ref text:=ref;composed jsonb:='{}';cell jsonb;resolved jsonb;q hub.faq_questions;
  own hub.faqs;f hub.faqs;v hub.faq_versions;source jsonb;target jsonb;facts jsonb;clusters jsonb;item jsonb;items jsonb:='[]';unmatched jsonb:='[]';
  display_state text;state text;key text;selected_key text:=case when after_key like 'q:%' then substr(after_key,3) end;rows_count integer:=0;form text;scope_ids uuid[];ancestor record;ancestor_rank integer;matches integer;faq_scope jsonb;source_view boolean:=false;
  question_row record;question_answers hub.faqs[];cluster_groups jsonb;can_edit_scope boolean;
  scope_rem_ids text[];unit_public_id text;programme_ref text;scope_owner text;
begin
  faq_scope:=hub.workspace_faq_scope_access(kind,ref,case when kind in ('project','unit_type') then phase end);
  if page_size is null or page_size not between 1 and 100 or length(coalesce(query,''))>200 or locale is null or locale not in ('th','en')
  or length(coalesce(after_key,''))>120 or after_key like 'u:%' and after_key !~ '^u:[0-9]{10}:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  or selected_key is not null and (selected_key !~ '^[a-z][a-z0-9_]{1,100}$' or coalesce(query,'')<>'')
  then raise exception 'Invalid FAQ query' using errcode='23514';end if;
  scope_ref:=faq_scope->>'scope_id';
  select array_agg((x->>'id')::uuid),array_agg(x->>'rem_project_id') into scope_ids,scope_rem_ids
  from jsonb_array_elements(faq_scope->'projects') x;
  if kind in ('project','unit_type') then
   select project.* into p from hub.projects project where project.id=(faq_scope#>>'{selected,id}')::uuid;
   source_view:=p.id is not null and hub.content_scope_allowed('project',p.public_project_id,'view');
   if source_view then
    if kind='unit_type' then
     select c.public_commercial_type_id into unit_public_id from hub.commercial_types c where c.id::text=ref;
    end if;
    composed:=hub.compose_project_faq(p.id,locale,unit_public_id,false,false);
    form:=hub.faq_project_form(p.id);
   end if;
  end if;
  can_edit_scope:=hub.workspace_faq_scope_allowed(kind,ref,'edit');
  -- LIVNEX_GOLD shares LivNex terms and RENTNEX_BENEFIT shares RentNex terms.
  programme_ref:=case scope_kind when 'programme' then case ref when 'LIVNEX_GOLD' then 'LIVNEX' when 'RENTNEX_BENEFIT' then 'RENTNEX' else ref end end;
  -- The validated owner id (business code, brand id, group id ...), kept apart from
  -- the cluster column of the same name.
  scope_owner:=faq_scope->>'scope_id';

  -- Scope evidence before looking up the latest decision. Both the question bank
  -- and the separate unmatched cursor use this same snapshot of active clusters.
  -- A cluster filed under an owner (programme, business, brand, group) is offered
  -- on that owner's tab only; merged duplicates are never offered.
  with eligible as materialized (
   select c.id,c.sort_key,c.template,c.holds,c.suggested_level,c.suggested_question_key,
    hub.faq_intake_state(c.id) as intake
   from hub.content_cluster_rows() c
   where c.suggested_level=scope_kind and (selected_key is null or c.suggested_question_key=selected_key)
    and c.superseded_by is null
    and case scope_kind
     when 'corporate' then coalesce(c.scope_ref,'sena')='sena'
     when 'business' then c.scope_ref=scope_owner or c.scope_ref is null and hub.business_cluster_matches(ref,c.project_ids,c.brand_ids)
     when 'brand' then exists (select 1 from hub.brands b where b.public_brand_id=ref and b.rem_brand_id=any(c.brand_ids))
     when 'programme' then c.scope_ref=programme_ref or c.scope_ref is null and c.project_ids && scope_rem_ids
     when 'project_group' then c.project_ids && scope_rem_ids
     else p.rem_project_id=any(c.project_ids) end
  ), active as materialized (
   select e.*,b.question_key as approved_key,coalesce(e.suggested_question_key,e.intake->>'question_key') as display_key,
    'u:'||lpad(e.sort_key::text,10,'0')||':'||e.id::text as cursor
   from eligible e left join hub.faq_questions b on b.question_key=e.suggested_question_key and b.status='approved'
   where e.intake->>'state' in ('open','held','question_proposed')
  ), grouped as (
   select a.approved_key,jsonb_agg(jsonb_build_object(
    'id',a.id,'state',a.intake->>'state','holds',a.holds,'question_key',a.approved_key,'suggested_level',a.suggested_level,
    'target',hub.workspace_target(kind,ref,'faq',jsonb_build_object('phase',p.rem_project_id,
       'question_key',a.approved_key,'item',a.id,'section','intake'))) order by a.sort_key,a.id) as entries
   from active a where a.approved_key is not null group by a.approved_key
  ), unmatched_page as (
   select a.* from active a where selected_key is null and a.approved_key is null
    and (coalesce(query,'')='' or position(lower(query) in lower(a.template||' '||coalesce(a.suggested_question_key,'')))>0)
    and (after_key is null or after_key not like 'u:%' or a.cursor>after_key)
   order by a.sort_key,a.id limit page_size+1
  )
  select coalesce((select jsonb_object_agg(g.approved_key,g.entries) from grouped g),'{}'),
   coalesce((select jsonb_agg(jsonb_build_object('id',u.id,'cursor',u.cursor,'label',jsonb_build_object('th',u.template),
    'question_key',u.display_key,'state',u.intake->>'state','holds',u.holds,
    'target',hub.workspace_target(kind,ref,'faq',jsonb_build_object('phase',p.rem_project_id,'question_key',u.display_key,
       'item',u.id,'section','intake'))) order by u.cursor) from unmatched_page u),'[]')
  into cluster_groups,unmatched;

  -- Scope hierarchy: the tab lists the questions its own level owns (an explicitly
  -- selected question, an answer saved on this scope, or a standard question whose
  -- default level and owner are this scope). A question owned by an ancestor level
  -- appears only when an applicable answer already exists, so an unanswered
  -- corporate or sub-business question is never dumped onto another tab.
  for question_row in
   with visible as materialized (
    select a as answer from hub.content_faq_rows() a where a.state<>'WITHDRAWN'
     and (selected_key is null or a.question_key=selected_key)
   ), answers as (
    select (answer).question_key,array_agg(answer order by (answer).id) as all_answers,
     array_agg(answer order by (answer).id) filter (where ((answer).scope_type=scope_kind
      or scope_kind='project_group' and (answer).scope_type='rem_project_group') and (answer).scope_id=scope_ref) as local_answers
    from visible group by (answer).question_key
   ), bank_rows as (
    select bank as question,a.all_answers,a.local_answers,c.value as cell,i.value as rendered,
     case when bank.is_core and c.value->>'faq_id' is null and a.local_answers is null then 0
      when bank.is_core then 1 else 2 end as priority,
     (selected_key is not null or a.local_answers is not null
      or bank.default_level=scope_kind and (bank.owner_scope_id is null or bank.owner_scope_id=scope_owner)) as own_level
    from hub.faq_questions bank left join answers a using (question_key)
    left join jsonb_array_elements(composed->'cells') c on c.value->>'question_key'=bank.question_key
    left join jsonb_array_elements(composed->'items') i on i.value->>'question_key'=bank.question_key
    where bank.status='approved' and (selected_key is null or bank.question_key=selected_key)
     and (selected_key is not null or a.local_answers is not null
      or bank.default_level=scope_kind and (bank.owner_scope_id is null or bank.owner_scope_id=scope_owner)
      or hub.faq_scope_rank(bank.default_level)<hub.faq_scope_rank(scope_kind))
     and not (kind='business' and not exists(select 1 from hub.brand_business where business_code=ref)
      and selected_key is null and bank.default_level='project'
      and position('{project}' in coalesce(bank.question_template->>'th',''))>0 and a.local_answers is null)
   )
   select * from bank_rows order by priority,(question).web_sort,(question).question_key
  loop
   q:=question_row.question;
   key:=question_row.priority::text||':'||lpad((q.web_sort+100000)::text,7,'0')||':'||q.question_key;
   if selected_key is null and after_key is not null and key<=after_key then continue;end if;
   own:=question_row.local_answers[1];question_answers:=question_row.all_answers;
   f:=null;v:=null;cell:=question_row.cell;resolved:=question_row.rendered;source:=null;target:=null;facts:='[]';
   if kind in ('project','unit_type') and cell->>'faq_id' is not null then
    select x.* into f from unnest(question_answers) x where x.id=(cell->>'faq_id')::uuid;
   elsif own.id is not null then f:=own;
   elsif kind<>'project' or not source_view then
    -- Text-only FAQ selection does not compose source facts. A selected phase
    -- never promotes its project override onto a brand or programme page.
    ancestor_rank:=0;matches:=0;
    for ancestor in select x.*,hub.faq_scope_rank(case when x.scope_type='rem_project_group' then 'project_group' else x.scope_type end) priority
     from unnest(question_answers) x join lateral(select * from hub.faq_versions z where z.faq_id=x.id and z.state<>'WITHDRAWN' order by version_no desc limit 1) av on true
     where x.question_key=q.question_key and x.state<>'WITHDRAWN' and hub.workspace_faq_visible(x.id) and
     (x.scope_type='corporate' and kind<>'corporate' and (kind not in ('project','unit_type') or q.show_on_project_pages)
      or x.scope_type='business' and kind in ('brand','programme','project_group','project','unit_type')
       and exists(select 1 from hub.projects bp where bp.id=any(scope_ids) and hub.business_project_matches(x.scope_id,bp.rem_project_id))
      or x.scope_type='brand' and kind in ('programme','project_group')
       and exists(select 1 from hub.projects member join hub.brands b on b.id=member.brand_id
        where member.id=any(scope_ids) and b.public_brand_id=x.scope_id
         and member.rem_project_id=any(case when av.applicability_rule<>'{}'
          then hub.faq_rule_projects(av.applicability_rule,x.scope_type,x.scope_id) else av.applies_to_project_ids end))
      or x.scope_type='brand' and kind in ('project','unit_type') and p.id is not null and exists(select 1 from hub.brands b where b.id=p.brand_id and b.public_brand_id=x.scope_id)
      or x.scope_type='programme' and (kind='project_group' or kind in ('project','unit_type') and p.id is not null)
      or x.scope_type in ('project_group','rem_project_group') and kind in ('project','unit_type') and exists(select 1 from staging.dw_projects d where d.rem_project_id=p.rem_project_id and d.source_record->>'rem_project_group_id'=x.scope_id)
      or x.scope_type='project' and kind='unit_type' and x.scope_id=p.rem_project_id)
     and (x.scope_type='corporate' and cardinality(av.applies_to_project_ids)=0 and av.applicability_rule='{}'
      or exists(select 1 from hub.projects ap where ap.id=any(scope_ids) and ap.rem_project_id=any(case when av.applicability_rule<>'{}'
        then hub.faq_rule_projects(av.applicability_rule,x.scope_type,x.scope_id) else av.applies_to_project_ids end)))
     order by priority desc,x.id loop
     if ancestor_rank=0 then ancestor_rank:=ancestor.priority;select x.* into f from unnest(question_answers) x where x.id=ancestor.id;end if;
     if ancestor.priority=ancestor_rank then matches:=matches+1;end if;
    end loop;
    if matches>1 then f:=null;cell:=jsonb_build_object('state','hold','reason','same_level_conflict');end if;
   end if;
   if kind not in ('project','unit_type') and coalesce(cell->>'reason','')<>'same_level_conflict' then cell:=null;resolved:=null;end if;
   if (cell->>'reason'='same_level_conflict') or cardinality(question_row.local_answers)>1 then
    f:=null;own:=null;resolved:=null;cell:=jsonb_build_object('state','hold','reason','same_level_conflict');end if;
   if f.id is not null and not hub.workspace_faq_visible(f.id) then f:=null;resolved:=null;cell:=null;end if;
   -- Not owned by this level and nothing to inherit: the owning tab lists it.
   if not question_row.own_level and f.id is null and coalesce(cell->>'reason','')<>'same_level_conflict' then continue;end if;
   if f.id is not null then
    select fv.* into v from hub.faq_versions fv where fv.faq_id=f.id and fv.state<>'WITHDRAWN' order by fv.version_no desc limit 1;
    target:=hub.workspace_faq_target(f.id);
    source:=jsonb_build_object('scope_type',f.scope_type,'scope_id',f.scope_id,'name',hub.workspace_faq_scope_access(target->>'level',target->>'id')->'name','target',target)||hub.workspace_faq_impact(f.id);
   end if;
   if source_view then
    select coalesce(jsonb_agg(slot||jsonb_build_object('target',hub.workspace_field_target('project',p.public_project_id,k,
     jsonb_build_object('phase',p.rem_project_id,'unit_type',coalesce(slot->>'public_commercial_type_id',unit_public_id),
      'item',(select price.id from hub.project_prices price where price.public_price_id=slot->>'public_price_id' and price.project_id=p.id)))) order by k),'[]') into facts
    from (select distinct unnest(q.fact_keys||coalesce(v.fact_keys,'{}')) k) keys cross join lateral
     (select hub.faq_fact_slot(p.id,k,locale,unit_public_id,false) slot) value;
   end if;
   clusters:=coalesce(cluster_groups->q.question_key,'[]');
   state:=coalesce(cell->>'state',case when v.id is not null then lower(v.state) else 'missing' end);
   display_state:=case when state='not_applicable' then 'not_applicable' when state='waiting_for_fact' then 'waiting_for_fact'
    when state='hold' then 'hold' when v.answer_kind='handoff' then 'handoff' when own.id is not null then 'own'
    when f.id is not null then 'inherited' when jsonb_array_length(clusters)>0 then 'legacy_suggestion' else 'missing' end;
   if source_view and cardinality(q.property_types)>0 and (form is null or not form=any(q.property_types)) then
    display_state:=case when form is null then 'hold' else 'not_applicable' end;
   end if;
   if coalesce(query,'')<>'' and position(lower(query) in lower(q.question_key||' '||coalesce(q.question_template->>locale,'')||' '||coalesce(q.question_template->>'th','')||' '||
    coalesce(v.short_answer->>locale,'')||' '||coalesce(v.short_answer->>'th','')))=0 then continue;end if;
   item:=jsonb_build_object('cursor',key,'question_key',q.question_key,'label',q.question_template,'is_core',q.is_core,'answer_kind',coalesce(v.answer_kind,q.answer_kind),
    'display_state',display_state,'content_state',v.state,'own_level',question_row.own_level,'own_answer',case when own.id is not null then jsonb_build_object('id',own.id,'revision',own.revision,'version_id',own.draft_version_id,'state',own.state) end,
    'effective_answer',case when v.id is not null then jsonb_build_object('id',f.id,'revision',f.revision,'version_id',v.id,'ai_exposure',v.ai_exposure,'question',v.question,'short_answer',v.short_answer,'detail',v.detail,
     'rendered',resolved,'source',source,'author',hub.workspace_actor(v.created_by),'approver',hub.workspace_actor(v.approved_by)) end,
    'facts',facts,'legacy_clusters',clusters,'applicability',jsonb_build_object('state',case when display_state='not_applicable' then 'not_applicable' when display_state='hold' then 'unknown' else 'applicable' end,'reason',cell->'reason'),
    'targets',jsonb_strip_nulls(jsonb_build_object('create_override',case when can_edit_scope and own.id is null and display_state not in ('not_applicable','hold') then hub.workspace_target(kind,ref,'faq',jsonb_build_object('phase',p.rem_project_id,'question_key',q.question_key,'section','new')) end,
     'edit_source',case when f.id is not null and hub.workspace_faq_scope_allowed(target->>'level',target->>'id','edit') then target end)));
   items:=items||jsonb_build_array(item);rows_count:=rows_count+1;exit when rows_count>page_size;
  end loop;
  return jsonb_build_object('page_scope',jsonb_build_object('type',scope_kind,'id',scope_ref),'selected_phase',case when kind in ('project','unit_type') then p.rem_project_id end,
   'items',case when rows_count>page_size then items-(rows_count-1) else items end,
   'next_cursor',case when rows_count>page_size then items->(page_size-1)->>'cursor' end,
   'unmatched_clusters',case when jsonb_array_length(unmatched)>page_size then unmatched-(jsonb_array_length(unmatched)-1) else unmatched end,
   'unmatched_next_cursor',case when jsonb_array_length(unmatched)>page_size then unmatched->(page_size-1)->>'cursor' end);
end $function$;

revoke all on function staging.faq_cluster_scope(text,text,text[],text[],text), staging.faq_clusters_classify(boolean)
 from public, hub_app, viewer, editor, publisher, admin, online_staff, agency, service_consumer;

commit;
