-- FAQ scope hierarchy: one owning level per standard question, crawled clusters
-- filed once at their true level with duplicates folded. Everything rolls back.
begin;
select set_config('app.actor_id','00000000-0000-0000-0000-000000000001',true);
select set_config('app.change_reason','Synthetic FAQ scope hierarchy regression',true);
create function pg_temp.fsh_keys(page jsonb) returns text[] language sql as $$
 select coalesce(array(select x->>'question_key' from jsonb_array_elements(page->'items') x order by x->>'question_key'),'{}') $$;
create function pg_temp.fsh_labels(page jsonb) returns text[] language sql as $$
 select coalesce(array(select x#>>'{label,th}' from jsonb_array_elements(page->'unmatched_clusters') x order by x#>>'{label,th}'),'{}') $$;
grant execute on function pg_temp.fsh_keys(jsonb),pg_temp.fsh_labels(jsonb) to hub_app;

insert into staging.rem_brands(rem_brand_id,brand_name_rem,source_fingerprint)
 values ('FSH-A','Synthetic hierarchy brand A','fsh-a'),('FSH-B','Synthetic hierarchy brand B','fsh-b');
insert into hub.brands(public_brand_id,rem_brand_id,public_name)
 values ('fsh_a','FSH-A','{"th":"Synthetic brand A"}'),('fsh_b','FSH-B','{"th":"Synthetic brand B"}');
insert into staging.rem_projects(rem_project_id,project_name_rem,rem_brand_id,source_fingerprint)
 values ('FSH-P1','Synthetic phase one','FSH-A','fsh-p1'),('FSH-P2','Synthetic phase two','FSH-A','fsh-p2'),('FSH-P3','Synthetic other','FSH-B','fsh-p3');
select hub.create_project_from_rem(rem_project_id) from staging.rem_projects where rem_project_id in ('FSH-P1','FSH-P2','FSH-P3');
update hub.projects set brand_id=(select id from hub.brands where public_brand_id='fsh_a') where rem_project_id in ('FSH-P1','FSH-P2');
update hub.projects set brand_id=(select id from hub.brands where public_brand_id='fsh_b') where rem_project_id='FSH-P3';
select set_config('test.fsh_p1',public_project_id,true) from hub.projects where rem_project_id='FSH-P1';
select set_config('test.fsh_p3',public_project_id,true) from hub.projects where rem_project_id='FSH-P3';
insert into staging.intake_batches(manifest_sha256,manifest,datasets) values (repeat('f1',32),'{}','{}');
insert into staging.dw_project_groups(project_group_id,source_record,manifest_sha256) values ('FSH-G','{}',repeat('f1',32));
insert into staging.dw_projects(rem_project_id,source_record,source_snapshot_at,source_fingerprint,provenance) values
 ('FSH-P1','{"project_id":"FSH-P1","rem_project_group_id":"FSH-G"}',now(),repeat('f1',32),'{}'),
 ('FSH-P2','{"project_id":"FSH-P2","rem_project_group_id":"FSH-G"}',now(),repeat('f1',32),'{}');

-- Standard questions, one per level and one per sub-business.
select hub.save_faq_question(q.key,0,jsonb_build_object('topic','design','default_level',q.level,'owner_scope_id',q.owner,
  'question_template',jsonb_build_object('th',q.template),'answer_kind','text','show_on_project_pages',q.key='fsh_corp_bureau'))
from (values ('fsh_corp_bureau','corporate',null,'ติดบูโรกู้ได้ไหม'),
 ('solar_fsh_benefit','business','solar','โซลาร์ช่วยประหยัดค่าไฟได้อย่างไร'),
 ('senx_fsh_rate','business','senx','SenX คิดดอกเบี้ยเท่าไร'),
 ('ngernsod_fsh_doc','business','ngernsod_jaidee','เงินสดใจดี ใช้เอกสารอะไรบ้าง'),
 ('fsh_location','project',null,'{project} ตั้งอยู่ที่ไหน'),
 ('fsh_group_entrance','project_group',null,'{project} ใช้ทางเข้าร่วมกันที่ไหน')) q(key,level,owner,template);
-- Only core or answered questions enter the project composition that feeds overview tasks.
update hub.faq_questions set is_core=true where question_key='fsh_location';
select set_config('app.actor_id','00000000-0000-0000-0000-000000000002',true);
select hub.approve_faq_question(q.key,1,'approved') from (values ('fsh_corp_bureau'),('solar_fsh_benefit'),('senx_fsh_rate'),
 ('ngernsod_fsh_doc'),('fsh_location'),('fsh_group_entrance')) q(key);
select set_config('app.actor_id','00000000-0000-0000-0000-000000000001',true);

do $$ begin
  assert (select default_level='business' and owner_scope_id='solar' from hub.faq_questions where question_key='solar_fsh_benefit');
  assert (select owner_scope_id is null from hub.faq_questions where question_key='fsh_corp_bureau');
  begin
   perform hub.save_faq_question('fsh_bad_corp',0,'{"topic":"design","default_level":"corporate","owner_scope_id":"solar","question_template":{"th":"x"},"answer_kind":"text"}');
   raise exception 'A corporate question accepted an owner';
  exception when check_violation then null; end;
  begin
   perform hub.save_faq_question('fsh_bad_owner',0,'{"topic":"design","default_level":"business","owner_scope_id":"nope","question_template":{"th":"x"},"answer_kind":"text"}');
   raise exception 'An unknown owner was accepted';
  exception when check_violation then null; end;
  -- Omitting the owner keeps it; an explicit null clears it.
  perform hub.save_faq_question('fsh_owner_roundtrip',0,'{"topic":"design","default_level":"business","owner_scope_id":"senx","question_template":{"th":"Synthetic owner"},"answer_kind":"text"}');
  perform hub.save_faq_question('fsh_owner_roundtrip',1,'{"topic":"design","default_level":"business","question_template":{"th":"Synthetic owner"},"answer_kind":"text"}');
  assert (select owner_scope_id='senx' from hub.faq_questions where question_key='fsh_owner_roundtrip'),'Omitted owner was cleared';
  perform hub.save_faq_question('fsh_owner_roundtrip',2,'{"topic":"design","default_level":"business","owner_scope_id":null,"question_template":{"th":"Synthetic owner"},"answer_kind":"text"}');
  assert (select owner_scope_id is null from hub.faq_questions where question_key='fsh_owner_roundtrip'),'Explicit null did not clear the owner';
  assert jsonb_array_length(hub.faq_question_list()->'scope_owners'->'businesses')=4,'Scope owners missing from the bank editor list';
  assert exists(select 1 from jsonb_array_elements(hub.faq_question_list()->'scope_owners'->'businesses') b where b->>'id'='solar');
  assert not has_function_privilege('hub_app','staging.faq_clusters_classify(boolean)','execute');
  assert not has_function_privilege('hub_app','staging.faq_cluster_scope(text,text,text[],text[],text)','execute');
  assert not has_function_privilege('agency','staging.faq_clusters_classify(boolean)','execute');
  -- A question owned by another business never enters a residential composition.
  assert not exists(select 1 from hub.projects p,jsonb_array_elements(hub.compose_project_faq(p.id,'th',null,false,false)->'cells') x
   where p.rem_project_id in ('FSH-P1','FSH-P3') and x->>'question_key' in ('solar_fsh_benefit','senx_fsh_rate','ngernsod_fsh_doc'));
end $$;

set local role hub_app;
do $$ declare page jsonb;tasks jsonb;begin
  -- The residential group tab owns no sub-business, corporate or project question.
  page:=hub.workspace_faq('project_group','FSH-G',null,'',null,100,'th');
  assert pg_temp.fsh_keys(page)=array['fsh_group_entrance'],'Unexpected group questions: '||pg_temp.fsh_keys(page)::text;
  -- Brands inherit nothing they do not own while nothing is answered above them.
  assert pg_temp.fsh_keys(hub.workspace_faq('brand','fsh_a',null,'',null,100,'th'))='{}'::text[];
  assert pg_temp.fsh_keys(hub.workspace_faq('brand','fsh_b',null,'',null,100,'th'))='{}'::text[];
  -- A project lists its own project-level question, never a sub-business or an unanswered ancestor question.
  page:=hub.workspace_faq('project',current_setting('test.fsh_p1'),null,'',null,100,'th');
  assert pg_temp.fsh_keys(page)=array['fsh_location'],'Unexpected project questions: '||pg_temp.fsh_keys(page)::text;
  -- Each sub-business tab lists only its own questions.
  assert pg_temp.fsh_keys(hub.workspace_faq('business','solar',null,'',null,100,'th'))=array['solar_fsh_benefit'];
  assert pg_temp.fsh_keys(hub.workspace_faq('business','senx',null,'',null,100,'th'))=array['senx_fsh_rate'];
  assert pg_temp.fsh_keys(hub.workspace_faq('business','ngernsod_jaidee',null,'',null,100,'th'))=array['ngernsod_fsh_doc'];
  assert pg_temp.fsh_keys(hub.workspace_faq('business','residential',null,'',null,100,'th'))='{}'::text[];
  -- Corporate lists only corporate questions; programmes own nothing yet.
  assert pg_temp.fsh_keys(hub.workspace_faq('corporate','sena',null,'',null,100,'th'))=array['fsh_corp_bureau'];
  assert pg_temp.fsh_keys(hub.workspace_faq('programme','LIVNEX',null,'',null,100,'th'))='{}'::text[];
  -- An explicitly selected deep link still resolves on any tab.
  page:=hub.workspace_faq('project_group','FSH-G',null,'','q:solar_fsh_benefit',1,'th');
  assert page#>>'{items,0,question_key}'='solar_fsh_benefit' and (page#>>'{items,0,own_level}')::boolean;
  -- The project overview does not turn an unanswered ancestor question into a project task.
  tasks:=hub.workspace_page('project',current_setting('test.fsh_p1'))#>'{overview,tasks}';
  assert not exists(select 1 from jsonb_array_elements(tasks) t where t->>'code' in ('fsh_corp_bureau','solar_fsh_benefit','fsh_group_entrance'));
  assert exists(select 1 from jsonb_array_elements(tasks) t where t->>'code'='fsh_location');
end $$;
reset role;

-- Answering at the owning level is the only place the answer is written; descendants inherit it.
select hub.save_faq(null,0,jsonb_build_object('question_key','fsh_corp_bureau','scope_type','corporate','scope_id','sena',
 'question','{"th":"ติดบูโรกู้ได้ไหม"}'::jsonb,'short_answer','{"th":"SENA ประเมินเครดิตเป็นรายกรณี"}'::jsonb,'answer_kind','text'));
select hub.save_faq(null,0,jsonb_build_object('question_key','solar_fsh_benefit','scope_type','business','scope_id','solar',
 'question','{"th":"โซลาร์ช่วยประหยัดค่าไฟได้อย่างไร"}'::jsonb,'short_answer','{"th":"แผงโซลาร์ลดค่าไฟของบ้านได้ทุกเดือน"}'::jsonb,'answer_kind','text'));

set local role hub_app;
do $$ declare page jsonb;item text;scope text;
begin
  foreach item in array array['project_group|FSH-G','brand|fsh_a','project|'||current_setting('test.fsh_p1'),'corporate|sena'] loop
   scope:=split_part(item,'|',1);
   page:=hub.workspace_faq(scope,split_part(item,'|',2),null,'',null,100,'th');
   assert pg_temp.fsh_keys(page)@>array['fsh_corp_bureau'],item;
   assert (select (x->>'own_level')::boolean from jsonb_array_elements(page->'items') x where x->>'question_key'='fsh_corp_bureau')=(scope='corporate'),item;
   -- On a project tab the composed cell also applies the publication lint, which may hold the inherited text.
   assert (select x->>'display_state' from jsonb_array_elements(page->'items') x where x->>'question_key'='fsh_corp_bureau')=
     case when scope='corporate' then 'own' when scope='project' then 'hold' else 'inherited' end,item;
   assert (select x#>>'{effective_answer,source,scope_type}' from jsonb_array_elements(page->'items') x where x->>'question_key'='fsh_corp_bureau')='corporate',item;
   assert (select x#>>'{effective_answer,short_answer,th}' from jsonb_array_elements(page->'items') x where x->>'question_key'='fsh_corp_bureau')='SENA ประเมินเครดิตเป็นรายกรณี',item;
  end loop;
  page:=hub.workspace_faq('brand','fsh_a',null,'','q:fsh_corp_bureau',1,'th');
  assert page#>>'{items,0,effective_answer,source,scope_type}'='corporate';
  -- An answered sub-business question still never reaches residential scopes or another sub-business.
  foreach item in array array['project_group|FSH-G','brand|fsh_a','project|'||current_setting('test.fsh_p1'),'business|residential','business|senx','corporate|sena'] loop
   page:=hub.workspace_faq(split_part(item,'|',1),split_part(item,'|',2),null,'',null,100,'th');
   assert not pg_temp.fsh_keys(page)&&array['solar_fsh_benefit','ngernsod_fsh_doc'],item;
   assert not (item<>'business|senx' and pg_temp.fsh_keys(page)&&array['senx_fsh_rate']),item;
  end loop;
  page:=hub.workspace_faq('business','solar',null,'',null,100,'th');
  assert (select (x->>'own_level')::boolean and x->>'display_state'='own' from jsonb_array_elements(page->'items') x where x->>'question_key'='solar_fsh_benefit'),(page#>'{items}')::text;
end $$;
reset role;
select hub.save_faq(null,0,jsonb_build_object('question_key','fsh_corp_bureau','scope_type','project','scope_id','FSH-P1',
 'question','{"th":"ติดบูโรกู้ได้ไหม"}'::jsonb,'short_answer','{"th":"Synthetic phase one ประเมินเป็นรายกรณี"}'::jsonb,'answer_kind','text','applies_to_project_ids','{FSH-P1}'));
set local role hub_app;
do $$ declare page jsonb;begin
  page:=hub.workspace_faq('project',current_setting('test.fsh_p1'),null,'','q:fsh_corp_bureau',1,'th');
  -- The project override wins; the synthetic text is held by the existing name lint.
  assert page#>>'{items,0,display_state}' in ('own','hold') and page#>>'{items,0,effective_answer,source,scope_type}'='project'
   and page#>>'{items,0,own_answer,id}' is not null and (page#>>'{items,0,own_level}')::boolean,(page#>'{items}')::text;
  page:=hub.workspace_faq('project',current_setting('test.fsh_p3'),null,'','q:fsh_corp_bureau',1,'th');
  assert page#>>'{items,0,display_state}' in ('inherited','hold') and page#>>'{items,0,effective_answer,source,scope_type}'='corporate'
   and page#>>'{items,0,own_answer}' is null,(page#>'{items}')::text;
  page:=hub.workspace_faq('project',current_setting('test.fsh_p3'),null,'',null,100,'th');
  assert not ((select (x->>'own_level')::boolean from jsonb_array_elements(page->'items') x where x->>'question_key'='fsh_corp_bureau')),(page#>'{items}')::text;
end $$;
reset role;

-- Crawled clusters at the level the old volume heuristic gave them.
insert into staging.knowledge_batches(manifest_sha256,manifest) values(repeat('f2',32),'{}');
insert into staging.knowledge_candidates(batch_sha256,source_key,kind,project_ids,topic,source_ref,evidence)
 select repeat('f2',32),'fsh-'||n,'faq',case when n in (2,6,8,9) then array['FSH-P1'] when n=7 then array['FSH-P1','FSH-P2'] when n=10 then array['FSH-P2']
  when n=5 then array['FSH-P1','FSH-P2','FSH-P3'] else '{}'::text[] end,'design','synthetic',jsonb_build_object('question','Synthetic candidate '||n)
 from generate_series(1,11) n;
insert into staging.faq_clusters(cluster_key,generation_sha256,algorithm,sort_key,template,member_candidate_ids,variants,answer_groups,
 project_ids,suggested_level,suggested_kind,suggestion_basis)
 select lpad(md5('fsh-'||c.n),64,'0'),repeat('f2',32),'synthetic',c.n,c.template,array[k.id],
  jsonb_build_array(jsonb_build_object('candidate_id',k.id,'question',c.template,'alt_questions',jsonb_build_array(),'source_url',null,
   'source_ref','synthetic','source_kind','public_website','project_ids',c.projects::text[],'programme_ids',jsonb_build_array(),'holds',jsonb_build_array())),
  '[]'::jsonb,c.projects::text[],c.level::text,'text','heuristic'
 from (values (1,'livnex คืออะไร','{}','corporate'),(2,'+ livnex คืออะไร','{FSH-P1}','project'),
  (3,'โปรแกรม เช่าออม livnex คืออะไร','{FSH-P1}','brand'),(4,'ติดบูโรกู้ได้ไหม','{}','corporate'),
  (5,'โครงการตั้งอยู่ที่ไหน','{FSH-P1,FSH-P2,FSH-P3}','corporate'),(6,'ค่าส่วนกลางเท่าไหร่','{FSH-P1}','brand'),
  (7,'โครงการ มีส่วนกลางอะไรบ้าง','{FSH-P1,FSH-P2}','corporate'),(8,'บ้านที่มี solar ช่วยลดค่าไฟได้ประมาณกี่บาทต่อเดือน','{FSH-P1}','corporate'),
  (9,'โครงการติดตั้งโซลาร์ ให้ขนาดกี่กิโลวัตต์','{FSH-P1}','project'),(10,'สัญญาเช่าออม livnex มีระยะเวลากี่ปี','{FSH-P2}','project'),
  (11,'2 แบรนด์ synthetic hierarchy brand a คืออะไร','{}','corporate')) c(n,template,projects,level)
 join staging.knowledge_candidates k on k.source_key='fsh-'||c.n::text;

do $$ declare report jsonb;canonical uuid;begin
  report:=staging.faq_clusters_classify(true);
  assert report->>'dry_run'='true' and (report->>'superseded_now')::integer=2 and (report->>'macro_groups')::integer=6,report::text;
  assert report->'moved' ? 'corporate>programme' and report->'moved' ? 'brand>project' and report->'moved' ? 'corporate>project_group' and report->'moved' ? 'corporate>business'
   and report->'moved' ? 'corporate>brand',report->'moved'::text;
  assert (select suggested_level from staging.faq_clusters where sort_key=1)='corporate','Dry run wrote to clusters';
  report:=staging.faq_clusters_classify(false);
  assert (report->>'updated_rows')::integer=10 and (report->>'superseded_rows')::integer=2,report::text;
  assert report->'after'->>'programme'='2' and report->'after'->>'business'='1' and report->'after'->>'project_group'='1' and report->'after'->>'corporate'='1' and report->'after'->>'project'='3' and report->'after'->>'brand'='1',report->'after'::text;
  -- Idempotent: a second pass changes nothing.
  report:=staging.faq_clusters_classify(false);
  assert (report->>'updated_rows')::integer=0 and (report->>'superseded_rows')::integer=0 and (report->>'superseded_now')::integer=0,report::text;
  assert (select suggested_level from staging.faq_clusters where sort_key=1)='programme' and (select scope_ref from staging.faq_clusters where sort_key=1)='LIVNEX';
  assert (select macro_key from staging.faq_clusters where sort_key=10)='programme:livnex:term';
  assert (select scope_ref from staging.faq_clusters where sort_key=7)='FSH-G' and (select suggested_level from staging.faq_clusters where sort_key=7)='project_group';
  assert (select scope_ref from staging.faq_clusters where sort_key=8)='solar';
  assert (select bool_and(suggested_level='project' and scope_ref is null and macro_key is null) from staging.faq_clusters where sort_key in (5,6,9));
  assert (select suggested_level='corporate' and scope_ref='sena' and macro_key='corporate:credit_bureau' from staging.faq_clusters where sort_key=4);
  -- A brand question is filed once under the brand it names, even without brand links.
  assert (select suggested_level='brand' and scope_ref='fsh_a' from staging.faq_clusters where sort_key=11);
  select id into canonical from staging.faq_clusters where sort_key=1;
  assert (select bool_and(superseded_by=canonical) from staging.faq_clusters where sort_key in (2,3)),'Duplicates were not folded into the canonical cluster';
  assert (select superseded_by is null from staging.faq_clusters where sort_key=1);
  -- Evidence lineage: every member and decision still points at an existing cluster.
  assert (select count(*)=11 from staging.faq_clusters c cross join lateral unnest(c.member_candidate_ids) m join staging.knowledge_candidates k on k.id=m where c.algorithm='synthetic');
  assert not exists(select 1 from hub.faq_intake_decisions d left join staging.faq_clusters c on c.id=d.cluster_id where c.id is null);
  perform set_config('test.fsh_canonical',(select id::text from staging.faq_clusters where sort_key=1),true);
  perform set_config('test.fsh_duplicate',(select id::text from staging.faq_clusters where sort_key=2),true);
  perform set_config('test.fsh_solar',(select id::text from staging.faq_clusters where sort_key=8),true);
  perform set_config('test.fsh_group',(select id::text from staging.faq_clusters where sort_key=7),true);
end $$;

set local role hub_app;
do $$ declare page jsonb;canonical uuid:=current_setting('test.fsh_canonical')::uuid;dup uuid:=current_setting('test.fsh_duplicate')::uuid;detail jsonb;begin
  -- Macro questions are offered once, at their owner, never duplicated per project.
  assert pg_temp.fsh_labels(hub.workspace_faq('programme','LIVNEX',null,'',null,100,'th'))=array['livnex คืออะไร','สัญญาเช่าออม livnex มีระยะเวลากี่ปี'];
  assert pg_temp.fsh_labels(hub.workspace_faq('programme','LIVNEX_GOLD',null,'',null,100,'th'))=array['livnex คืออะไร','สัญญาเช่าออม livnex มีระยะเวลากี่ปี'];
  assert pg_temp.fsh_labels(hub.workspace_faq('programme','RENTNEX',null,'',null,100,'th'))='{}'::text[];
  assert pg_temp.fsh_labels(hub.workspace_faq('corporate','sena',null,'',null,100,'th'))=array['ติดบูโรกู้ได้ไหม'];
  page:=hub.workspace_faq('project',current_setting('test.fsh_p1'),null,'',null,100,'th');
  assert not pg_temp.fsh_labels(page)&&array['+ livnex คืออะไร','โปรแกรม เช่าออม livnex คืออะไร','บ้านที่มี solar ช่วยลดค่าไฟได้ประมาณกี่บาทต่อเดือน'],'Macro clusters leaked back onto a project tab: '||pg_temp.fsh_labels(page)::text;
  assert pg_temp.fsh_labels(page) @> array['โครงการติดตั้งโซลาร์ ให้ขนาดกี่กิโลวัตต์','ค่าส่วนกลางเท่าไหร่','โครงการตั้งอยู่ที่ไหน'],'A project-specific question left the project tab';
  assert pg_temp.fsh_labels(hub.workspace_faq('brand','fsh_a',null,'',null,100,'th'))='{}'::text[];
  assert pg_temp.fsh_labels(hub.workspace_faq('project_group','FSH-G',null,'',null,100,'th'))=array['โครงการ มีส่วนกลางอะไรบ้าง'];
  assert pg_temp.fsh_labels(hub.workspace_faq('business','solar',null,'',null,100,'th'))=array['บ้านที่มี solar ช่วยลดค่าไฟได้ประมาณกี่บาทต่อเดือน'];
  assert pg_temp.fsh_labels(hub.workspace_faq('business','senx',null,'',null,100,'th'))='{}'::text[];
  assert pg_temp.fsh_labels(hub.workspace_faq('business','residential',null,'',null,100,'th'))='{}'::text[];
  -- The intake list hides merged duplicates; the detail explains where they went and blocks decisions on them.
  assert not exists(select 1 from jsonb_array_elements(hub.faq_intake_clusters('{}',0,100)->'items') i where i->>'template' in ('+ livnex คืออะไร','โปรแกรม เช่าออม livnex คืออะไร'));
  assert exists(select 1 from jsonb_array_elements(hub.faq_intake_clusters('{}',0,100)->'items') i where i->>'template'='livnex คืออะไร' and i->>'scope_ref'='LIVNEX');
  detail:=hub.faq_intake_cluster(dup);
  assert (detail->>'superseded_by')::uuid=canonical and (detail->>'superseded_by_sort_key')::integer=1 and detail->>'superseded_by_template'='livnex คืออะไร';
  begin perform hub.decide_faq_cluster(dup,1,'reject','{"note":"late duplicate"}'); raise exception 'A merged duplicate accepted a decision';
  exception when check_violation then null; end;
  -- A classified cluster resolves to its owner tab.
  page:=hub.workspace_resolve(null,canonical,null);assert page->>'level'='programme' and page->>'id'='LIVNEX';
  assert hub.workspace_resolve(null,current_setting('test.fsh_solar')::uuid,null)->>'id'='solar';
  page:=hub.workspace_resolve(null,current_setting('test.fsh_group')::uuid,null);
  assert page->>'level'='project_group' and page->>'id'='FSH-G';
end $$;
reset role;
rollback;
