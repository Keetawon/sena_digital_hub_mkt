-- Roll back all synthetic data, decisions and caller grants as one fixture.
begin;
select set_config('app.actor_id','00000000-0000-0000-0000-000000000001',true);
select set_config('app.change_reason','Synthetic workspace scope and timing regression',true);

insert into staging.rem_brands(rem_brand_id,brand_name_rem,source_fingerprint)
values ('UX101-B','Synthetic workspace brand','ux101-b');
insert into hub.brands(public_brand_id,rem_brand_id,public_name)
values ('ux101_brand','UX101-B','{"th":"Synthetic brand"}');
insert into staging.rem_projects(rem_project_id,project_name_rem,rem_brand_id,source_fingerprint)
values ('UX101-P','Synthetic member','UX101-B','ux101-p'),('UX101-O','Other project',null,'ux101-o');
select hub.create_project_from_rem(rem_project_id) from staging.rem_projects where rem_project_id in ('UX101-P','UX101-O');
update hub.projects set brand_id=(select id from hub.brands where public_brand_id='ux101_brand') where rem_project_id='UX101-P';
select set_config('test.ux101_project',public_project_id,true) from hub.projects where rem_project_id='UX101-P';
insert into staging.intake_batches(manifest_sha256,manifest,datasets) values (repeat('a1',32),'{}','{}');
insert into staging.dw_project_groups(project_group_id,source_record,manifest_sha256) values ('UX101-G','{}',repeat('a1',32));
insert into staging.dw_projects(rem_project_id,source_record,source_snapshot_at,source_fingerprint,provenance)
values ('UX101-P','{"project_id":"UX101-P","rem_project_group_id":"UX101-G"}',now(),repeat('a1',32),'{}');
insert into hub.project_programmes(project_id,programme_key,participating,as_of,state)
select id,'livnex',true,current_date,'approved' from hub.projects where rem_project_id='UX101-P';
with created as (
 insert into hub.commercial_types(project_id,public_name,product_form)
 select id,'{"th":"Synthetic unit"}','condominium' from hub.projects where rem_project_id='UX101-P' returning id
) select set_config('test.ux101_unit',id::text,true) from created;

insert into hub.faq_questions(question_key,topic,default_level,question_template,answer_kind,is_core,show_on_project_pages,web_sort,status)
select 'ux101_q_'||lpad(n::text,2,'0'),'design','project',jsonb_build_object('th','{project} synthetic question '||n),
 'text',n<=40,true,n,'approved' from generate_series(1,64) n;
-- Corporate clusters suggest corporate-level questions: a tab lists only the level it owns.
insert into hub.faq_questions(question_key,topic,default_level,question_template,answer_kind,is_core,show_on_project_pages,web_sort,status)
select 'ux101_c_'||lpad(n::text,2,'0'),'design','corporate',jsonb_build_object('th','Synthetic corporate question '||n),
 'text',true,false,n,'approved' from generate_series(1,64) n;
select hub.save_faq(null,0,jsonb_build_object('question_key','ux101_q_'||lpad(n::text,2,'0'),
 'scope_type',case when n%2=0 then 'corporate' else 'project' end,'scope_id',case when n%2=0 then 'sena' else 'UX101-P' end,
 'question',jsonb_build_object('th','Synthetic question '||n),'short_answer',jsonb_build_object('th','Synthetic answer '||n),
 'answer_kind','text','applies_to_project_ids',array['UX101-P']))
from generate_series(1,8) n;
select hub.save_faq(null,0,jsonb_build_object('question_key',q,'scope_type',kind,'scope_id',ref,
 'question','{"th":"Synthetic inherited question"}'::jsonb,'short_answer','{"th":"Member-scoped answer"}'::jsonb,
 'answer_kind','text','applies_to_project_ids',array['UX101-P']))
from (values ('ux101_q_09','brand','ux101_brand'),('ux101_q_10','programme','LIVNEX')) sources(q,kind,ref);

-- Exercise nonempty parent queues, including records saved with the legacy
-- group type. Synthetic review states are rolled back before timing the FAQ page.
savepoint parent_tasks;
select hub.save_faq(null,0,jsonb_build_object('question_key','ux101_q_11','scope_type','project_group','scope_id','UX101-G',
 'question','{"th":"Group question"}'::jsonb,'short_answer','{"th":"Group answer"}'::jsonb,'answer_kind','text',
 'applies_to_project_ids',array['UX101-P']));
update hub.faqs set scope_type='rem_project_group' where scope_type='project_group' and scope_id='UX101-G';
update hub.faq_versions set state='IN_REVIEW' where faq_id in (
 select id from hub.faqs where question_key in ('ux101_q_09','ux101_q_10','ux101_q_11'));
select hub.save_content_section('project_group','UX101-G','section.group_overview',0,'{"body":{"th":"Synthetic group narrative"}}');
update hub.content_sections set scope_type='rem_project_group' where scope_type='project_group' and scope_id='UX101-G';
select set_config('test.ux101_group_section',id::text,true) from hub.content_sections
 where scope_type='rem_project_group' and scope_id='UX101-G' and section_key='section.group_overview';
set local role hub_app;
do $$ declare section_id uuid:=current_setting('test.ux101_group_section')::uuid; saved jsonb;t jsonb;begin
 assert hub.section_visible(section_id) and exists(select 1 from hub.content_sections where id=section_id);
 assert exists(select 1 from hub.content_section_versions v where v.section_id=current_setting('test.ux101_group_section')::uuid);
 assert not has_function_privilege('hub_app','hub.section_scope_kind(text,text)','execute');
 saved:=hub.save_content_section('project_group','UX101-G','section.group_overview',1,'{"body":{"th":"Revised group narrative"}}');
 assert saved->>'id'=section_id::text and (saved->>'revision')::integer=2;
 assert (select count(*)=1 from hub.content_sections where scope_type in ('project_group','rem_project_group')
  and scope_id='UX101-G' and section_key='section.group_overview');
 begin
  perform hub.save_content_section('rem_project_group','UX101-G','section.group_overview',0,'{"body":{"th":"Stale group narrative"}}');
  raise exception 'Stale alias created a duplicate section';
 exception when serialization_failure then null;end;
 select item into t from jsonb_array_elements(hub.content_translation_list('knowledge','UX101-G')) item
   where item->>'owner_key'=section_id::text and item->>'field_key'='section.group_overview';
 assert t is not null, 'Visible group section translation missing';
 perform hub.review_content_translation((t->>'id')::uuid,(t->>'revision')::integer,(t->>'th_version')::integer,'Revised group narrative');
 saved:=hub.content_workflow_read('section',jsonb_build_object('id',section_id));
 assert saved->>'source_tab'='knowledge';
 saved:=hub.content_workflow_submit('section',jsonb_build_object('id',section_id),saved->>'expected_hash');
 assert saved->>'state'='IN_REVIEW';
end $$;
reset role;
savepoint hidden_legacy_section;
insert into hub.account_content_scope(account_id,tab,level,project_ids)
values ('00000000-0000-0000-0000-000000000003','knowledge','view',array['UX101-O']);
set local role hub_app;
select set_config('app.actor_id','00000000-0000-0000-0000-000000000003',true);
do $$ declare legacy_id uuid:=current_setting('test.ux101_group_section')::uuid;begin
 assert not hub.section_visible(legacy_id);
 assert not exists(select 1 from hub.content_sections where id=legacy_id);
 assert not exists(select 1 from hub.content_section_versions where section_id=legacy_id);
 assert not exists(select 1 from jsonb_array_elements(hub.content_translation_list('knowledge','UX101-G')) t
  where t->>'owner_key'=legacy_id::text);
end $$;
rollback to hidden_legacy_section;
with uploaded as (
 insert into hub.assets(original_filename,mime_type,public_url,media_category,metadata_state,rights_status)
 values ('ux101-logo.png','image/png','/demo-assets/ux101-logo.png','promotion_ad','confirmed','approved') returning id
)
insert into hub.brand_assets(brand_id,asset_id,asset_role,effective_to)
select b.id,a.id,'logo_primary',now()+interval '3 days' from hub.brands b cross join uploaded a where b.public_brand_id='ux101_brand';
insert into hub.public_promotions(promotion_tier,code,project_id,owning_brand_id,owning_project_group_id,
 benefit_type,starts_at,ends_at,created_by,updated_by)
select tier,'UX101-'||upper(tier),
 case when tier='project' then (select id from hub.projects where rem_project_id='UX101-P') end,
 case when tier='brand' then (select id from hub.brands where public_brand_id='ux101_brand') end,
 case when tier='project_group' then 'UX101-G' end,'other',now(),now()+interval '3 days',
 current_setting('app.actor_id')::uuid,current_setting('app.actor_id')::uuid
from unnest(array['brand','project_group','project']) tier;
set local role hub_app;
do $$ declare target record;page jsonb;begin
 for target in select * from (values ('brand','ux101_brand','ux101_q_09'),('programme','LIVNEX','ux101_q_10'),
  ('project_group','UX101-G','ux101_q_11')) targets(kind,ref,question_key) loop
  page:=hub.workspace_page(target.kind,target.ref,'UX101-P');
  assert exists(select 1 from jsonb_array_elements(page#>'{overview,tasks}') t
   where t->>'code'=target.question_key and t->>'state'='IN_REVIEW' and t#>>'{target,id}'=target.ref),target.kind;
  if target.kind in ('brand','project_group') then
   assert page#>>'{overview,promotions,draft}'='1' and page#>>'{overview,promotions,invalid_price_count}'='0',target.kind;
  end if;
  if target.kind='brand' then
   assert exists(select 1 from jsonb_array_elements(page#>'{overview,tasks}') t
    where t->>'code'='asset.effective_to' and t#>>'{target,id}'=target.ref and t#>>'{target,tab}'='media');
  elsif target.kind='project_group' then
   assert exists(select 1 from jsonb_array_elements(page#>'{overview,tasks}') t
    where t->>'code'='section.group_overview' and t#>>'{target,id}'=target.ref);
   assert hub.workspace_faq(target.kind,target.ref,null,'','q:ux101_q_11',1,'th')#>>'{items,0,display_state}'='own';
  end if;
 end loop;
end $$;
rollback to parent_tasks;

insert into staging.knowledge_batches(manifest_sha256,manifest) values(repeat('01',32),'{}');
insert into staging.knowledge_candidates(batch_sha256,source_key,kind,project_ids,topic,source_ref,evidence)
select repeat('01',32),'ux101-'||n,'faq',
 case when n%3=0 then array['UX101-O'] when n%3=1 then array['UX101-P'] else array['UX101-P','UX101-O'] end,
 'design','Synthetic workspace query',jsonb_build_object('question','Synthetic candidate '||n,'answer','Synthetic evidence')
from generate_series(1,426) n;
insert into staging.faq_clusters(cluster_key,generation_sha256,algorithm,sort_key,template,member_candidate_ids,
 variants,answer_groups,project_ids,suggested_question_key,suggested_level,suggested_kind,suggestion_basis)
select encode(sha256(convert_to(c.source_key,'UTF8')),'hex'),c.batch_sha256,'ux101',n,'Synthetic cluster '||n,array[c.id],
 jsonb_build_array(c.evidence),'[]',c.project_ids,
 case when n%11<>0 then (case when n%2=0 then 'ux101_c_' else 'ux101_q_' end)||lpad((1+n%64)::text,2,'0') end,
 case when n%2=0 then 'corporate' else 'project' end,'text','heuristic'
from generate_series(1,426) n join staging.knowledge_candidates c on c.source_key='ux101-'||n and c.batch_sha256=repeat('01',32);
insert into hub.faq_intake_decisions(cluster_id,cluster_revision,decision,candidate_ids,hold_code,note,decided_by)
select id,1,case when sort_key%3=1 then 'held' else 'rejected' end,member_candidate_ids,
 case when sort_key%3=1 then 'other' end,'Synthetic decision',current_setting('app.actor_id')::uuid
from staging.faq_clusters where algorithm='ux101' and sort_key%9 in (1,2);

-- Use the small relational fixture for per-row scoped predicate coverage.
savepoint scoped_actor;
select set_config('test.ux101_outside_faq',hub.save_faq(null,0,jsonb_build_object(
 'question_key','ux101_q_12','scope_type','project','scope_id','UX101-O','applies_to_project_ids',array['UX101-O'],
 'question','{"th":"Other project question"}'::jsonb,'short_answer','{"th":"Other project answer"}'::jsonb,
 'answer_kind','text'))->>'id',true);
insert into hub.account_content_scope(account_id,tab,level,project_ids)
values ('00000000-0000-0000-0000-000000000003','knowledge','view',array['UX101-P']);
select set_config('app.actor_id','00000000-0000-0000-0000-000000000003',true);
do $$ declare classified record;allowed_id uuid;outside_id uuid:=current_setting('test.ux101_outside_faq')::uuid;begin
 assert not exists(select 1 from hub.content_cluster_rows() where project_ids @> array['UX101-O']);
 assert exists(select 1 from hub.content_cluster_rows() where project_ids=array['UX101-P']);
 select count(*) filter(where source_key='ux101-1') as allowed,
  count(*) filter(where source_key in ('ux101-2','ux101-3')) as forbidden into classified from hub.content_candidate_rows();
 assert classified.allowed=1 and classified.forbidden=0;
 select id into allowed_id from hub.content_faq_rows() where scope_type='project' and scope_id='UX101-P' limit 1;
 assert hub.workspace_faq_allowed(allowed_id) and hub.workspace_faq_target(allowed_id)->>'id'=current_setting('test.ux101_project');
 assert not hub.workspace_faq_allowed(outside_id);
 begin
  perform hub.workspace_faq_target(outside_id);raise exception 'Out-of-scope FAQ target was visible';
 exception when insufficient_privilege then null;end;
end $$;
set local role hub_app;
do $$ declare page jsonb;begin
 page:=hub.workspace_faq('project',current_setting('test.ux101_project'),null,'','q:ux101_q_02',1,'th');
 assert exists(select 1 from jsonb_array_elements(page#>'{items,0,legacy_clusters}') c where c->>'state'='held');
end $$;
rollback to scoped_actor;

insert into staging.knowledge_candidates(batch_sha256,source_key,kind,project_ids,topic,source_ref,evidence)
select repeat('01',32),'ux101-'||n,'faq',array['UX101-O'],'design','Synthetic workspace query',
 jsonb_build_object('question','Synthetic candidate '||n,'answer','Synthetic evidence')
from generate_series(427,20000) n;
analyze staging.knowledge_candidates;
analyze staging.faq_clusters;
analyze hub.faq_intake_decisions;

do $$ declare helper text;begin
 assert (select count(*)=20000 from staging.knowledge_candidates where batch_sha256=repeat('01',32));
 assert (select count(*)=426 from staging.faq_clusters where algorithm='ux101');
 assert to_regclass('staging.faq_clusters_level_qkey_sort_idx') is not null;
 assert to_regclass('hub.faq_intake_decisions_cluster_latest_idx') is not null;
 foreach helper in array array['hub.content_cluster_rows()','hub.content_candidate_rows()','hub.content_faq_rows()'] loop
  assert not has_function_privilege('hub_app',helper,'EXECUTE'),helper;
  assert not has_function_privilege('agency',helper,'EXECUTE'),helper;
  assert not has_function_privilege('service_consumer',helper,'EXECUTE'),helper;
 end loop;
end $$;

-- Only this transaction's calls count, including the security-definer helpers.
-- Snapshot each boundary as the fixture owner while exercising the real app role.
set local track_functions='all';
create temporary view ux101_faq_counters as
select
 coalesce(sum(calls) filter(where funcid='hub.content_cluster_rows()'::regprocedure),0) as cluster_reads,
 coalesce(sum(calls) filter(where funcid='hub.content_candidate_rows()'::regprocedure),0) as candidate_reads,
 coalesce(sum(calls) filter(where funcid='hub.content_faq_rows()'::regprocedure),0) as answer_reads,
 coalesce(sum(calls) filter(where funcid='hub.faq_intake_state(uuid)'::regprocedure),0) as intake_states,
 coalesce(sum(calls) filter(where funcid='hub.compose_project_faq(uuid,text,text,boolean,boolean)'::regprocedure),0) as compositions,
 (select seq_scan from pg_stat_xact_user_tables where relid='staging.faq_clusters'::regclass) as cluster_seq_scans,
 (select coalesce(idx_scan,0) from pg_stat_xact_user_tables where relid='staging.faq_clusters'::regclass) as cluster_idx_scans,
 (select seq_tup_read+coalesce(idx_tup_fetch,0) from pg_stat_xact_user_tables where relid='staging.faq_clusters'::regclass) as cluster_rows_read
from pg_stat_xact_user_functions where schemaname='hub';
create temporary table ux101_faq_measurements as select 0 as boundary,c.* from ux101_faq_counters c;
set local role hub_app;
-- Each call has its own 12-second budget. Include JSON assembly and returning
-- the entire first page in the measured function, with the caller's real role.
set local statement_timeout='12s';
do $$ declare started timestamptz:=clock_timestamp();payload jsonb;begin
 payload:=hub.workspace_faq('corporate','sena',null,'',null,50,'th');
 raise notice 'workspace_faq corporate (426 clusters, 20k candidates): %',clock_timestamp()-started;
 assert jsonb_array_length(payload->'items')=50 and payload->>'next_cursor' is not null;
 assert payload->'selected_phase'='null'::jsonb;
 assert jsonb_array_length(payload->'unmatched_clusters')>0;
 assert exists(select 1 from jsonb_array_elements(payload->'items') q where jsonb_array_length(q->'legacy_clusters')>0);
end $$;
reset role;
insert into ux101_faq_measurements select 1,c.* from ux101_faq_counters c;
set local role hub_app;
do $$ declare started timestamptz:=clock_timestamp();payload jsonb;begin
 payload:=hub.workspace_faq('project',current_setting('test.ux101_project'),null,'',null,50,'th');
 raise notice 'workspace_faq project (426 clusters, 20k candidates): %',clock_timestamp()-started;
 assert jsonb_array_length(payload->'items')=50 and payload->>'next_cursor' is not null;
 assert payload->>'selected_phase'='UX101-P';
end $$;
reset role;
set local statement_timeout=default;
insert into ux101_faq_measurements select 2,c.* from ux101_faq_counters c;
do $$ declare m record;eligible integer;total_clusters integer;begin
 select count(*) into total_clusters from staging.faq_clusters;
 for m in
  select case when post.boundary=1 then 'corporate' else 'project' end as kind,
   post.cluster_reads-pre.cluster_reads as cluster_reads,post.candidate_reads-pre.candidate_reads as candidate_reads,
   post.answer_reads-pre.answer_reads as answer_reads,post.intake_states-pre.intake_states as intake_states,
   post.compositions-pre.compositions as compositions,post.cluster_seq_scans-pre.cluster_seq_scans as seq_scans,
   post.cluster_idx_scans-pre.cluster_idx_scans as idx_scans,post.cluster_rows_read-pre.cluster_rows_read as cluster_rows_read
  from ux101_faq_measurements post join ux101_faq_measurements pre on post.boundary=pre.boundary+1
  order by post.boundary
 loop
  select count(*) into eligible from staging.faq_clusters
   where suggested_level=m.kind and (m.kind='corporate' or 'UX101-P'=any(project_ids));
  raise notice 'workspace_faq %: cluster collections %, candidate collections %, answer collections %, eligible clusters %, intake states %, compositions %, cluster seq scans %, cluster index scans %, cluster rows read %',
   m.kind,m.cluster_reads,m.candidate_reads,m.answer_reads,eligible,m.intake_states,m.compositions,m.seq_scans,m.idx_scans,m.cluster_rows_read;
  assert m.cluster_reads=1 and m.answer_reads=1 and m.candidate_reads=0,m.kind;
  if m.kind='corporate' then
   assert m.compositions=0 and m.intake_states=eligible and m.seq_scans+m.idx_scans=1,m.kind;
  else
   -- The project composer also probes the raw cluster index for unanswered
   -- questions. Bound that work on the complete fixture, including its matches.
   assert m.compositions=1 and m.seq_scans=1 and m.cluster_rows_read<=2*total_clusters,m.kind;
   assert m.intake_states between eligible and eligible+2*(m.cluster_rows_read-total_clusters),m.kind;
  end if;
 end loop;
end $$;
set local track_functions=default;
set local role hub_app;

do $$ declare entity record;page jsonb;questions jsonb;begin
 for entity in select * from (values ('corporate','sena'),('business','residential'),
  ('brand','ux101_brand'),('programme','LIVNEX'),('project_group','UX101-G')) targets(kind,ref) loop
  page:=hub.workspace_page(entity.kind,entity.ref,'UX101-P');
  assert page->'selected_phase'='null'::jsonb,entity.kind;
  if entity.kind in ('corporate','business') then
   assert page->'phases'='[]'::jsonb,entity.kind;
  else
   assert exists(select 1 from jsonb_array_elements(page->'phases') ph where ph->>'rem_project_id'='UX101-P'),entity.kind;
  end if;
  assert not exists (
   select 1 from jsonb_array_elements((page#>'{overview,readiness,required}')||(page#>'{overview,readiness,recommended}')||
     (page#>'{overview,tasks}')) a where a#>>'{target,level}'='project'),entity.kind;
  questions:=hub.workspace_faq(entity.kind,entity.ref,'UX101-P','','q:ux101_q_01',1,'th');
  assert questions->'selected_phase'='null'::jsonb,entity.kind;
  assert questions#>>'{items,0,effective_answer,id}' is null,entity.kind;
  assert questions#>'{items,0,facts}'='[]'::jsonb,entity.kind;
 end loop;
 assert hub.workspace_page('unit_type',current_setting('test.ux101_unit'))->>'selected_phase'='UX101-P';
 assert hub.workspace_faq('unit_type',current_setting('test.ux101_unit'),null,'','q:ux101_q_01',1,'th')
  #>>'{items,0,effective_answer,source,scope_type}'='project';
 assert hub.workspace_faq('programme','LIVNEX',null,'','q:ux101_q_09',1,'th')
  #>>'{items,0,effective_answer,source,scope_type}'='brand';
 assert hub.workspace_faq('project_group','UX101-G',null,'','q:ux101_q_10',1,'th')
  #>>'{items,0,effective_answer,source,scope_type}'='programme';
 -- The standalone business filter still yields an explicitly selected residential template.
 assert hub.workspace_faq('business','solar',null,'ux101_q_',null,100,'th')->'items'='[]'::jsonb;
 assert hub.workspace_faq('business','solar',null,'','q:ux101_q_01',1,'th')#>>'{items,0,question_key}'='ux101_q_01';
end $$;
rollback;
