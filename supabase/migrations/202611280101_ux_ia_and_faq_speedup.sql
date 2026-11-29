begin;

-- The Knowledge object boundary and EXECUTE grants remain on the existing helpers.
create index if not exists faq_clusters_level_qkey_sort_idx
  on staging.faq_clusters (suggested_level, suggested_question_key, sort_key, id);
create index if not exists faq_intake_decisions_cluster_latest_idx
  on hub.faq_intake_decisions (cluster_id, decided_at desc, id desc);

create or replace function hub.content_cluster_rows()
returns setof staging.faq_clusters
language plpgsql volatile security definer
set search_path = pg_catalog, pg_temp as $function$
begin
  perform hub.content_scope_lock();
  if not hub.can('knowledge', 'view') then return; end if;
  if hub.content_unrestricted('knowledge', 'view') then
    return query select r.* from staging.faq_clusters r;
  else
    return query select r.* from staging.faq_clusters r where hub.content_row_visible('faq_clusters', to_jsonb(r));
  end if;
end $function$;

create or replace function hub.content_candidate_rows()
returns setof staging.knowledge_candidates
language plpgsql volatile security definer
set search_path = pg_catalog, pg_temp as $function$
begin
  perform hub.content_scope_lock();
  if not hub.can('knowledge', 'view') then return; end if;
  if hub.content_unrestricted('knowledge', 'view') then
    return query select r.* from staging.knowledge_candidates r;
  else
    return query select r.* from staging.knowledge_candidates r where hub.content_row_visible('knowledge_candidates', to_jsonb(r));
  end if;
end $function$;

create or replace function hub.content_faq_rows()
returns setof hub.faqs
language plpgsql volatile security definer
set search_path = pg_catalog, pg_temp as $function$
begin
  perform hub.content_scope_lock();
  if not hub.can('knowledge', 'view') then return; end if;
  if hub.content_unrestricted('knowledge', 'view') then
    return query select r.* from hub.faqs r;
  else
    return query select r.* from hub.faqs r where hub.content_source_allowed('faqs', to_jsonb(r), 'knowledge');
  end if;
end $function$;

-- Resolving a single FAQ target needs the row's existing Knowledge predicate.
-- Building faq_read's full version history here re-read the collection twice
-- for every target. Keep the historical workspace_faq_allowed oracle intact.
do $migration$
declare d text;
begin
 d:=replace(pg_get_functiondef('hub.workspace_faq_target(uuid)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$ if not hub.workspace_faq_allowed(faq) then raise exception 'FAQ access denied' using errcode='42501';end if;
 select * into f from hub.faqs where id=faq;$old$,$new$ perform hub.content_scope_lock();
 select * into f from hub.faqs where id=faq;
 if faq is not null and (f.id is null or not hub.content_source_allowed('faqs',to_jsonb(f),'knowledge')) then
  raise exception 'FAQ access denied' using errcode='42501';
 end if;$new$);
 execute d;
end $migration$;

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
 scope_rem_ids text[];unit_public_id text;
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

 -- Scope evidence before looking up the latest decision. Both the question bank
 -- and the separate unmatched cursor use this same snapshot of active clusters.
 with eligible as materialized (
  select c.id,c.sort_key,c.template,c.holds,c.suggested_level,c.suggested_question_key,
   hub.faq_intake_state(c.id) as intake
  from hub.content_cluster_rows() c
  where c.suggested_level=scope_kind and (selected_key is null or c.suggested_question_key=selected_key)
   and case scope_kind
    when 'corporate' then true
    when 'business' then hub.business_cluster_matches(ref,c.project_ids,c.brand_ids)
    when 'brand' then exists (select 1 from hub.brands b where b.public_brand_id=ref and b.rem_brand_id=any(c.brand_ids))
    when 'programme' then c.project_ids && scope_rem_ids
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
     when bank.is_core then 1 else 2 end as priority
   from hub.faq_questions bank left join answers a using (question_key)
   left join jsonb_array_elements(composed->'cells') c on c.value->>'question_key'=bank.question_key
   left join jsonb_array_elements(composed->'items') i on i.value->>'question_key'=bank.question_key
   where bank.status='approved' and (selected_key is null or bank.question_key=selected_key)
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
   'display_state',display_state,'content_state',v.state,'own_answer',case when own.id is not null then jsonb_build_object('id',own.id,'revision',own.revision,'version_id',own.draft_version_id,'state',own.state) end,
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

-- Retain the 0098 page shape, source visibility and project readiness workflows.
do $migration$
declare d text:=replace(pg_get_functiondef('hub.workspace_page(text,text,text)'::regprocedure),chr(13),'');
begin
 d:=hub.content_definition_replace(d,$old$faq_scope:=hub.workspace_faq_scope_access(kind,ref,phase);$old$,$new$faq_scope:=hub.workspace_faq_scope_access(kind,ref,case when kind in ('project','unit_type') then phase end);$new$);
 d:=hub.content_definition_replace(d,$old$'selected_phase',faq_scope#>>'{selected,rem_project_id}'$old$,$new$'selected_phase',case when kind in ('project','unit_type') then faq_scope#>>'{selected,rem_project_id}' end$new$);
 d:=hub.content_definition_replace(d,$old$'selected_phase',p.rem_project_id,$old$,$new$'selected_phase',case when kind in ('project','unit_type') then p.rem_project_id end,$new$);
 d:=hub.content_definition_replace(d,$old$'phases',(select coalesce(jsonb_agg(x-'id'),'[]') from jsonb_array_elements(faq_scope->'projects') x),$old$,$new$'phases',case when kind in ('corporate','business') then '[]'::jsonb
    else (select coalesce(jsonb_agg(x-'id'),'[]') from jsonb_array_elements(faq_scope->'projects') x) end,$new$);
 d:=hub.content_definition_replace(d,$old$perform hub.content_scope_access(kind,ref,'view');ids:=hub.workspace_projects(kind,ref);p:=hub.workspace_phase(kind,ref,phase);$old$,$new$perform hub.content_scope_access(kind,ref,'view');
 if kind in ('project','unit_type') then p:=hub.workspace_phase(kind,ref,phase);end if;$new$);
 d:=hub.content_definition_replace(d,$old$ select coalesce(jsonb_agg(jsonb_build_object('rem_project_id',rem_project_id,'public_project_id',public_project_id,'name',public_name) order by public_project_id),'[]') into phases
  from hub.content_project_rows('projects') where id=any(ids);$old$,$new$ phases:='[]';
 if kind in ('project','unit_type','brand','programme','project_group') then
  ids:=hub.workspace_projects(kind,ref);
  select coalesce(jsonb_agg(jsonb_build_object('rem_project_id',rem_project_id,'public_project_id',public_project_id,'name',public_name) order by public_project_id),'[]') into phases
   from hub.content_project_rows('projects') where id=any(ids);
 end if;$new$);
 d:=hub.content_definition_replace(d,$old$  promotion_summary:=hub.workspace_promotions(kind,ref,phase,'all',1,0,null)->'counts';$old$,$new$  if kind='project' then
   promotion_summary:=hub.workspace_promotions(kind,ref,phase,'all',1,0,null)->'counts';$new$);
 d:=hub.content_definition_replace(d,$old$price.project_id=any(case when workspace_page.kind='project' then array[p.id] else ids end)$old$,$new$price.project_id=p.id$new$);
 d:=hub.content_definition_replace(d,$old$where cs.scope_type=kind and cs.scope_id=$old$,$new$where (cs.scope_type=kind or kind='project_group' and cs.scope_type='rem_project_group'
   and hub.content_source_allowed('content_sections',to_jsonb(cs),'knowledge')) and cs.scope_id=$new$);
 d:=hub.content_definition_replace(d,$old$where f.scope_type=kind and f.scope_id=$old$,$new$where (f.scope_type=kind or kind='project_group' and f.scope_type='rem_project_group') and f.scope_id=$new$);
 d:=hub.content_definition_replace(d,$old$  promotion_summary:=promotion_summary||jsonb_build_object$old$,$new$  else
   -- Member prices and promotions belong on their project pages. The overview
   -- reports only promotions owned by this brand, group or corporate workspace.
   with owned as (
    select x as promo from hub.workspace_promotion_rows(kind,ref,null) x
    where kind='corporate' and x->>'promotion_tier' in ('campaign','corporate')
     or kind='brand' and x->>'promotion_tier'='brand' and x#>>'{source,brand_id}'=ref
     or kind='project_group' and x->>'promotion_tier'='project_group' and x->>'owning_project_group_id'=ref
   )
   select jsonb_build_object('active',count(*) filter(where promo->>'group'='active'),
    'in_review',count(*) filter(where promo->>'group'='in_review'),'draft',count(*) filter(where promo->>'group'='draft'),
    'expired',count(*) filter(where promo->>'group'='expired'),'ending_soon',count(*) filter(where promo->'ending_soon'='true'::jsonb),
    'banner_missing',count(*) filter(where promo->'banner_missing'='true'::jsonb)) into promotion_summary from owned;
   invalid_prices:='[]';
  end if;
  promotion_summary:=promotion_summary||jsonb_build_object$new$);
 execute d;
end $migration$;

alter table hub.public_promotions
  drop constraint public_promotions_audience_check,
  add constraint public_promotions_audience_check check (
    audience in ('general', 'livnex', 'rentnex', 'rentnex_invest', 'existing_resident', 'investor')
  );

-- Keep issuance at the insert boundary so manual imports and concurrent
-- drafts share the unique namespace. Ordinary custom codes need no lock.
create function hub.promotion_issue_code() returns trigger
language plpgsql security definer set search_path = pg_catalog, pg_temp as $$
declare
  prefix text;
begin
  if new.code is not null and new.code !~ '^[[:space:]]*$' then
    if new.code ~ '^PRM-(CAM|CORP|BRD|GRP|PRJ)-[0-9]{4}-[0-9]{3}$' then
      perform pg_advisory_xact_lock(hashtextextended(left(new.code, -3), 101));
    end if;
    return new;
  end if;
  prefix := 'PRM-' || case new.promotion_tier
    when 'campaign' then 'CAM' when 'corporate' then 'CORP' when 'brand' then 'BRD'
    when 'project_group' then 'GRP' when 'project' then 'PRJ' end
    || '-' || to_char(statement_timestamp() at time zone 'Asia/Bangkok', 'YYMM') || '-';
  perform pg_advisory_xact_lock(hashtextextended(prefix, 101));
  select prefix || lpad(n::text, 3, '0') into new.code
    from generate_series(1, 999) n
    where not exists (select 1 from hub.public_promotions p where p.code = prefix || lpad(n::text, 3, '0'))
    order by n limit 1;
  if new.code is null then
    raise exception 'ออกรหัสอัตโนมัติครบ 999 รายการในเดือนนี้แล้ว กรุณากำหนดรหัสโปรโมชันเอง'
      using errcode = '23514', constraint = 'promotion_code_capacity';
  end if;
  return new;
end $$;
revoke all on function hub.promotion_issue_code() from public;
-- Alphabetical order runs promotion_benefit_sync first for pre-tier callers.
create trigger promotion_issue_code before insert on hub.public_promotions
  for each row execute function hub.promotion_issue_code();

do $$ declare d text;
begin
  d := replace(pg_get_functiondef('hub.promotion_references()'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d, $old$return jsonb_build_object($old$, $new$
  return (with visible_active_brands as materialized (
    select p.rem_project_id, p.brand_id
    from hub.promotion_scope_projects('{"promotion_tier":"campaign","all_active_projects":true}'::jsonb) active
    join hub.projects p on p.id = active.id
    where p.brand_id is not null and hub.content_promotion_reference_visible('project', p.id::text)
      and hub.content_promotion_reference_visible('brand', p.brand_id::text)
  ) select jsonb_build_object($new$);
  d := hub.content_definition_replace(d, $old$),'[]'));$old$, $new$),'[]')));$new$);
  d := hub.content_definition_replace(d, $old$'project_id',p.public_project_id) order by c.public_commercial_type_id$old$,
    $new$'project_id',p.public_project_id,'project_uuid',p.id,
      'brand_id',case when hub.content_promotion_reference_visible('brand',p.brand_id::text) then p.brand_id end) order by c.public_commercial_type_id$new$);
  d := hub.content_definition_replace(d, $old$'member_project_count',cardinality$old$, $new$
    'brand_ids',array(select distinct p.brand_id from visible_active_brands p
      where p.rem_project_id=any(hub.content_scope_projects('project_group',g.id)) order by p.brand_id),
    'member_project_count',cardinality$new$);
  d := hub.content_definition_replace(d, $old$"rentnex":"เรนท์เน็กซ์"$old$,
    $new$"rentnex":"เรนท์เน็กซ์","rentnex_invest":"เรนท์เน็กซ์ อินเวสต์ (RentNex Invest)"$new$);
  execute d;
end $$;

-- Brand and project-group narratives have their own bilingual catalog and length limits.
insert into hub.field_catalog (
  field_key, entity, section, sort, label, help, value_kind, source_policy,
  locales_required, required_for, surfaces, validation
)
select 'section.' || k, 'section', 'narrative', position, jsonb_build_object('th', th, 'en', en),
  jsonb_build_object('th', guidance), 'rich', 'mkt', array['th', 'en'], '{}'::jsonb,
  array[surface, 'jsonld', 'llms_txt', 'chatbot'], jsonb_build_object('max_length', characters, 'ai_translation', true)
from (values
  ('brand_tagline', 1, 'คำขวัญ / Tagline ประจำแบรนด์', 'Brand tagline', 'ประโยคสั้นที่ลูกค้าจดจำแบรนด์ได้', 'web.brand.sections', 300),
  ('brand_concept', 2, 'แนวคิดและตัวตนแบรนด์ (Brand Positioning & Concept)', 'Brand concept', 'แบรนด์เชื่อในอะไร และถ่ายทอดแนวคิดนั้นผ่านที่อยู่อาศัยอย่างไร', 'web.brand.sections', 12000),
  ('brand_target_audience', 3, 'กลุ่มลูกค้าเป้าหมายและไลฟ์สไตล์ พร้อมช่วงราคาอ้างอิง', 'Target audience', 'อธิบายความต้องการและไลฟ์สไตล์ของกลุ่มลูกค้า ระบุช่วงราคาที่ใช้วางตำแหน่งแบรนด์และแหล่งอ้างอิง', 'web.brand.sections', 6000),
  ('brand_signature', 4, 'จุดขายและมาตรฐานประจำแบรนด์ (Signature Pillars)', 'Brand signature', 'รายละเอียดงานออกแบบหรือประสบการณ์ที่พบได้ในโครงการของแบรนด์', 'web.brand.sections', 6000),
  ('group_overview', 1, 'ภาพรวมกลุ่มโครงการและจุดเด่นร่วมกัน', 'Project group overview', 'แนวคิดและจุดเด่นที่โครงการทุกเฟสมีร่วมกัน', 'web.project_group.sections', 12000),
  ('group_location', 2, 'ศักยภาพทำเล การเดินทาง และสถานที่สำคัญรอบกลุ่มโครงการ', 'Project group location', 'ย่าน การเดินทาง และสถานที่ใกล้เคียงที่ใช้ร่วมกันทุกเฟส', 'web.project_group.sections', 12000)
) f(k, position, th, en, guidance, surface, characters);

do $$
declare d text; fn regprocedure;
begin
  foreach fn in array array['hub.translation_allowed(text)'::regprocedure, 'hub.writing_aid_field_safe(text)'::regprocedure] loop
    d := hub.content_definition_replace(pg_get_functiondef(fn),
      $old$'section.corporate_services',$old$,
      $new$'section.corporate_services','section.brand_tagline','section.brand_concept','section.brand_target_audience','section.brand_signature','section.group_overview','section.group_location',$new$);
    execute d;
  end loop;

  d := pg_get_functiondef('hub.save_content_section_before_scopes(text,text,text,integer,jsonb)'::regprocedure);
  d := hub.content_definition_replace(d,
    $old$select * into prior from hub.content_sections where scope_type=kind and scope_id=ref and section_key=key for update;$old$,
    $new$if starts_with(key,'section.brand_') <> (kind='brand')
       or starts_with(key,'section.group_') <> (kind in ('project_group','rem_project_group')) then
      raise exception 'Section key does not belong to this scope' using errcode='23514';
    end if;
    select * into prior from hub.content_sections where scope_type=kind and scope_id=ref and section_key=key for update;$new$);
  d := hub.content_definition_replace(d, $old$hub.content_locales(body->'body',12000,true)$old$,
    $new$hub.content_locales(body->'body',least(12000,coalesce((field.validation->>'max_length')::int,12000)),true)$new$);
  execute d;

  d := hub.content_definition_replace(pg_get_functiondef('hub.project_content_readiness_before_media(text)'::regprocedure),
    $old$fc.field_key not like 'section.business_%'$old$,
    $new$fc.field_key not like 'section.business_%' and not starts_with(fc.field_key,'section.brand_') and not starts_with(fc.field_key,'section.group_')$new$);
  execute d;
end $$;

-- Keep original source totals for exports. Count active residential projects with the same
-- caller-scoped input used by the registration service. Global source counts are restricted.
do $$
declare d text;
begin
  d := pg_get_functiondef('hub.brand_completeness()'::regprocedure);
  d := hub.content_definition_replace(d,
    $old$for s in select value from jsonb_array_elements(hub.brand_registration_rows()) loop$old$,
    $new$for s in
      with active_projects as materialized (
        select p.rem_brand_id, count(*)::integer as active_count
        from hub.content_rem_project_rows('brands') p
        where coalesce(p.source_record->>'is_deleted',p.source_record->>'isDeleted','false') <> 'true'
        group by p.rem_brand_id
      ), sources as (
        select r, coalesce(case when hub.content_unrestricted('brands','view')
            then (src.source_record->>'non_deleted_residential_project_count')::integer end, p.active_count, 0) as active_count
        from jsonb_array_elements(hub.brand_registration_rows()) r
        join hub.content_rem_brand_rows() src on src.rem_brand_id=r->>'rem_brand_id'
        left join active_projects p using (rem_brand_id)
      )
      select r || jsonb_build_object('active_residential_project_count',active_count,
        'reason_codes',case when active_count=0 and not (r->'reason_codes' ? 'no_residential_project')
            then (r->'reason_codes') || '["no_residential_project"]'::jsonb else r->'reason_codes' end)
      from sources
    loop$new$);
  d := hub.content_definition_replace(d,
    $old$case when r->>'status' = 'not_created' then 100 else jsonb_array_length(r#>'{readiness,missing}') end desc, r->>'rem_brand_id'$old$,
    $new$(r->>'status' = 'not_created'),
      (r->>'active_residential_project_count')::integer desc, jsonb_array_length(r#>'{readiness,missing}') desc, r->>'rem_brand_id'$new$);
  d := hub.content_definition_replace(d,
    $old$return jsonb_build_object('rows', rows, 'counts',$old$,
    $new$return jsonb_build_object('rows', rows,
      'can_create_brand', hub.can_special('brands','brands.manage_catalog') and hub.content_unrestricted('brands','view'),
      'can_request_brand', hub.content_project_set_allowed('brands','edit','{}',true),
      'counts',$new$);
  execute d;
end $$;

-- Show REM brand memberships even when the Marketing draft has not been linked yet.
-- Keep the existing linked projects projection for callers that depend on those assignments.
do $$
declare d text;
begin
  d := hub.content_definition_replace(pg_get_functiondef('hub.brand_detail(text)'::regprocedure),
    $old$return scoped_result;$old$,
    $new$return scoped_result || jsonb_build_object('rem_projects', case when hub.can('projects','view') then (
      select coalesce(jsonb_agg(jsonb_build_object(
        'public_project_id', p.public_project_id, 'rem_project_id', s.rem_project_id,
        'name', coalesce(nullif(btrim(p.public_name->>'th'),''),s.project_name_rem)
      ) order by s.project_name_rem, s.rem_project_id), '[]'::jsonb)
      from staging.rem_projects s left join hub.projects p on p.rem_project_id=s.rem_project_id and p.deleted_at is null
      where s.rem_brand_id=scoped_result->>'rem_brand_id'
        and hub.content_project_allowed('brands','view',s.rem_project_id)
        and hub.content_project_allowed('projects','view',s.rem_project_id)
    ) else '[]'::jsonb end);$new$);
  execute d;
end $$;

-- A keyed narrative can carry the historical REM group spelling. Resolve it
-- to the existing group's Knowledge ACL, keeping the stored row and version IDs.
-- Unkeyed candidate evidence continues to use its original evidence ACL.
create function hub.section_scope_kind(stored_kind text, field_key text) returns text
language sql immutable set search_path=pg_catalog,pg_temp as $$
 select case when stored_kind='rem_project_group' and field_key is not null then 'project_group' else stored_kind end
$$;
revoke all on function hub.section_scope_kind(text,text) from public;

do $migration$
declare d text; fn regprocedure; signed_name text;
begin
 d:=hub.content_definition_replace(pg_get_functiondef('hub.section_visible(uuid)'::regprocedure),
  $old$else hub.content_scope_allowed(scope_type,scope_id,'view')$old$,
  $new$else hub.content_scope_allowed(hub.section_scope_kind(scope_type,section_key),scope_id,'view')$new$);
 execute d;
 d:=replace(pg_get_functiondef('hub.content_source_projects(text,jsonb)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$  return hub.content_scope_projects(row_data->>'scope_type',row_data->>'scope_id');
 when 'contacts'$old$,$new$  return hub.content_scope_projects(hub.section_scope_kind(row_data->>'scope_type',row_data->>'section_key'),row_data->>'scope_id');
 when 'contacts'$new$);
 execute d;
 d:=pg_get_functiondef('hub.content_row_visible(text,jsonb)'::regprocedure);
 d:=hub.content_definition_replace(d,$old$when table_name in ('content_sections','contacts') then$old$,
  $new$when table_name='content_sections' then hub.content_scope_tab(hub.section_scope_kind(row_data->>'scope_type',row_data->>'section_key'))
  when table_name='contacts' then$new$);
 d:=hub.content_definition_replace(d,$old$select hub.content_scope_tab(scope_type) from hub.content_sections where id=$old$,
  $new$select hub.content_scope_tab(hub.section_scope_kind(scope_type,section_key)) from hub.content_sections where id=$new$);
 execute d;
 d:=hub.content_definition_replace(pg_get_functiondef('hub.track_content_translation()'::regprocedure),
  $old$select hub.content_scope_tab(scope_type),scope_id into tab,scope from hub.content_sections$old$,
  $new$select hub.content_scope_tab(hub.section_scope_kind(scope_type,section_key)),scope_id into tab,scope from hub.content_sections$new$);
 execute d;
 d:=hub.content_definition_replace(pg_get_functiondef('hub.content_workflow_source(text,jsonb,text)'::regprocedure),
  $old$scope := row_data->>'scope_type';$old$,
  $new$scope := case when kind='section' then hub.section_scope_kind(row_data->>'scope_type',row_data->>'section_key')
   else row_data->>'scope_type' end;$new$);
 execute d;

 -- Both spellings use the same advisory lock, revision and version history.
 -- An already ambiguous historical pair must never silently edit the other row.
 foreach signed_name in array array['save_content_section(text,text,text,integer,jsonb)','submit_content_section(text,text,text,integer)'] loop
  fn:=('hub.'||signed_name)::regprocedure;
  d:=hub.content_definition_replace(pg_get_functiondef(fn),
   $old$begin perform hub.content_scope_access(kind,ref,'edit');$old$,
   $new$begin kind:=hub.section_scope_kind(kind,key); perform hub.content_scope_access(kind,ref,'edit');$new$);
  execute d;
  fn:=('hub.'||replace(signed_name,'(','_before_scopes('))::regprocedure;
  d:=hub.content_definition_replace(pg_get_functiondef(fn),
   $old$where scope_type=kind and scope_id=ref and section_key=key for update;$old$,
   $new$where (scope_type=kind or kind='project_group' and scope_type='rem_project_group')
     and scope_id=ref and section_key=key order by id limit 1 for update;
   if kind='project_group' and (select count(*) from hub.content_sections where scope_type in ('project_group','rem_project_group')
      and scope_id=ref and section_key=key)>1 then
    raise exception 'Ambiguous project group section' using errcode='40001';
   end if;$new$);
  execute d;
 end loop;
end $migration$;

commit;
