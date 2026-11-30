begin;

-- Migration 0105: Pure query-performance optimizations for unified workspace,
-- FAQ scope resolution, content history, and workspace home.
-- Zero changes to RBAC, content-scope enforcement, payloads, or auth.*.

-- 1. hub.workspace_confirmed_groups: instant exit when no published multi-project web page exists.
create or replace function hub.workspace_confirmed_groups()
 returns table(anchor text, members uuid[], page_key text)
 language plpgsql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  w record;
  refs text[];
  ids uuid[];
  candidates jsonb := '[]';
  item jsonb;
begin
  if not exists (
    select 1 from hub.web_pages p
    where p.page_type = 'project' and cardinality(p.project_ids) > 1 and p.published_version_id is not null
  ) then
    return;
  end if;
  if not hub.can('projects', 'view') or not hub.can('knowledge', 'view') then return; end if;
  for w in
    select p.*, v.payload
    from hub.web_pages p
    join hub.entity_versions v on v.id = p.published_version_id
      and v.web_page_id = p.id and v.entity_type = 'web_page'
    where p.page_type = 'project' and cardinality(p.project_ids) > 1
      and v.payload->>'config_revision' = p.revision::text
      and v.payload#>>'{_publication,approved_by}' is not null
  loop
    select array_agg(n->'data'->>'public_project_id' order by n->'data'->>'public_project_id') into refs
    from jsonb_array_elements(w.payload#>'{body,phases}') n;
    if refs is null or refs is distinct from array(select x from unnest(w.project_ids) x order by x)
       or cardinality(refs) <> (select count(distinct x) from unnest(refs) x) or not w.entity_ref = any(refs) then
      continue;
    end if;
    select array_agg(p.id order by p.public_project_id) into ids
    from hub.projects p
    where p.public_project_id = any(refs) and p.deleted_at is null
      and hub.content_scope_allowed('project', p.public_project_id, 'view');
    if cardinality(ids) is distinct from cardinality(refs)
       or (select count(distinct coalesce(p.brand_id::text, '')) from hub.projects p where p.id = any(ids)) <> 1 then
      continue;
    end if;
    begin
      perform hub.web_assert_sources(w.payload, 'view');
    exception when insufficient_privilege then continue;
    end;
    candidates := candidates || jsonb_build_array(jsonb_build_object('anchor', w.entity_ref, 'members', ids, 'page_key', w.page_key));
  end loop;
  for item in select value from jsonb_array_elements(candidates) loop
    if exists (
      select 1 from jsonb_array_elements(candidates) other
      where other->>'page_key' <> item->>'page_key'
        and exists (select 1 from jsonb_array_elements_text(item->'members') x where other->'members' ? x)
    ) then
      continue;
    end if;
    anchor := item->>'anchor';
    members := array(select value::uuid from jsonb_array_elements_text(item->'members'));
    page_key := item->>'page_key';
    return next;
  end loop;
end $function$;

-- 2. hub.require_content_source: short-circuit content_source_projects() for unrestricted callers
--    while preserving exact lock, permission, asset, translation, and promotion rules.
create or replace function hub.require_content_source(table_name text, row_data jsonb, tab text, level text)
 returns void
 language plpgsql
 security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  ids text[];
  global_row boolean;
begin
  if row_data is null or row_data = 'null'::jsonb then
    raise exception 'Content source not found' using errcode = 'P0002';
  end if;
  if table_name = 'assets' then
    if not hub.content_asset_scope_allowed((row_data->>'id')::uuid, level) then
      raise exception 'Asset scope denied' using errcode = '42501';
    end if;
    return;
  end if;
  if table_name = 'content_translations' then
    perform hub.require_content_translation_scope((row_data->>'id')::uuid, level);
    return;
  end if;
  if table_name = 'public_promotions' then
    perform hub.promotion_require_scope(row_data, level);
  end if;
  perform hub.content_scope_lock();
  perform hub.require_permission(tab, level);
  if hub.content_unrestricted(tab, level) then
    return;
  end if;
  global_row := table_name in (
    'field_catalog', 'facility_taxonomy', 'feature_catalog', 'faq_questions', 'faq_question_versions',
    'translation_glossary', 'media_tags', 'media_requirements', 'contact_domains', 'knowledge_topics',
    'ref_rail_lines', 'ref_rail_stations', 'ref_expressways', 'ref_expressway_ramps'
  );
  ids := hub.content_source_projects(table_name, row_data);
  perform hub.require_content_project_set(tab, level, ids, global_row);
end $function$;

-- 3. hub.workspace_faq_scope_access: eliminate hub.faq_references() full-catalog build on every call.
--    Resolve only the requested (kind, ref) and its matching projects directly.
create or replace function hub.workspace_faq_scope_access(
  kind text,
  ref text,
  phase text default null::text,
  required_level text default 'view'::text
)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  entry jsonb;
  projects jsonb := '[]'::jsonb;
  selected jsonb;
  name jsonb;
  scope_ref text := ref;
  group_ids uuid[];
  unit_project_rem text;
begin
  perform hub.require_permission('knowledge', 'view');
  if required_level is null or required_level not in ('view', 'edit', 'approve') then
    raise exception 'Invalid FAQ level' using errcode = '23514';
  end if;
  perform hub.require_permission('knowledge', required_level);
  perform hub.content_scope_lock();
  if not hub.content_unrestricted('knowledge', required_level) then
    perform hub.require_content_project_set(
      'knowledge',
      required_level,
      case
        when kind = 'project' then array[(select rem_project_id from hub.projects where public_project_id = ref)]
        else hub.content_scope_projects(kind, ref)
      end
    );
  end if;

  if kind = 'project' then
    select jsonb_build_object('id', r.rem_project_id, 'name', r.project_name_rem) into entry
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.public_project_id = ref and p.deleted_at is null
    limit 1;
    scope_ref := entry->>'id';
    if entry is not null and hub.content_scope_allowed('project', ref, 'view') then
      group_ids := hub.workspace_projects('project', ref);
    end if;
  elsif kind = 'business' then
    select jsonb_build_object('id', code, 'name', label->>'th', 'label', label) into entry
    from hub.businesses where code = ref;
  elsif kind = 'brand' then
    select jsonb_build_object('id', public_brand_id, 'name', public_name->>'th') into entry
    from hub.content_brand_rows('knowledge')
    where deleted_at is null and public_brand_id = ref
    limit 1;
  elsif kind = 'unit_type' then
    select jsonb_build_object('id', c.id, 'name', c.public_name->>'th', 'project_id', p.rem_project_id), p.rem_project_id
    into entry, unit_project_rem
    from hub.content_unit_rows('knowledge') c
    join hub.content_project_rows('knowledge') p on p.id = c.project_id
    where c.deleted_at is null and p.deleted_at is null and c.id::text = ref
    limit 1;
  elsif kind = 'project_group' then
    select jsonb_build_object('id', project_group_id, 'name', coalesce(source_record->>'project_group_name', project_group_id)) into entry
    from staging.dw_project_groups where project_group_id = ref;
  elsif kind = 'corporate' and ref = 'sena'
     or kind = 'programme' and ref in ('LIVNEX', 'LIVNEX_GOLD', 'RENTNEX', 'RENTNEX_BENEFIT', 'RENTNEX_INVEST') then
    entry := jsonb_build_object('id', ref, 'name', hub.workspace_name(kind, ref)->>'th');
  end if;

  if entry is null then
    raise exception 'FAQ scope not found' using errcode = 'P0002';
  end if;
  name := jsonb_build_object('th', coalesce(entry->>'name', ref));

  if kind = 'project' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null and (p.public_project_id = ref or p.id = any(group_ids));
  elsif kind = 'business' then
    if exists (select 1 from hub.brand_business where business_code = ref) then
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
        'name', jsonb_build_object('th', r.project_name_rem)
      ) order by p.public_project_id), '[]') into projects
      from hub.projects p
      join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
      where p.deleted_at is null and hub.business_project_matches(ref, p.rem_project_id);
    end if;
  elsif kind = 'brand' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.brands b on b.id = p.brand_id and b.public_brand_id = ref
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null;
  elsif kind = 'corporate' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null;
  elsif kind = 'unit_type' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null and p.rem_project_id = unit_project_rem;
  elsif kind = 'programme' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null
      and exists (select 1 from hub.project_programmes z where z.project_id = p.id and upper(z.programme_key) = ref and z.participating);
  elsif kind = 'project_group' then
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'rem_project_id', p.rem_project_id, 'public_project_id', p.public_project_id,
      'name', jsonb_build_object('th', r.project_name_rem)
    ) order by p.public_project_id), '[]') into projects
    from hub.projects p
    join hub.content_rem_project_rows('knowledge') r on r.rem_project_id = p.rem_project_id
    where p.deleted_at is null
      and exists (select 1 from staging.dw_projects z where z.rem_project_id = p.rem_project_id and z.source_record->>'rem_project_group_id' = ref);
  end if;

  if phase is not null then
    select x into selected from jsonb_array_elements(projects) x where x->>'rem_project_id' = phase;
  elsif kind = 'project' then
    select x into selected from jsonb_array_elements(projects) x where x->>'public_project_id' = ref;
  elsif kind = 'unit_type' then
    select x into selected from jsonb_array_elements(projects) x where x->>'rem_project_id' = unit_project_rem;
  end if;
  if (phase is not null or kind in ('project', 'unit_type')) and selected is null then
    raise exception 'FAQ phase not found' using errcode = 'P0002';
  end if;
  if kind = 'project' then
    scope_ref := selected->>'rem_project_id';
  end if;
  return jsonb_build_object('scope_type', kind, 'scope_id', scope_ref, 'name', name, 'projects', projects, 'selected', selected);
end $function$;

-- 4. hub.workspace_faq: cache resolved ancestor scope names and edit permissions across FAQ rows.
do $migration$
declare
  definition text := replace(pg_get_functiondef('hub.workspace_faq(text,text,text,text,text,integer,text)'::regprocedure), chr(13), '');
begin
  definition := hub.content_definition_replace(
    definition,
    $part$  scope_rem_ids text[];unit_public_id text;programme_ref text;scope_owner text;$part$,
    $part$  scope_rem_ids text[];unit_public_id text;programme_ref text;scope_owner text;
  scope_name_cache jsonb := '{}'::jsonb;edit_allowed_cache jsonb := '{}'::jsonb;src_cache_key text;src_name jsonb;src_can_edit boolean;$part$
  );
  definition := hub.content_definition_replace(
    definition,
    $part$  can_edit_scope:=hub.workspace_faq_scope_allowed(kind,ref,'edit');$part$,
    $part$  can_edit_scope:=hub.workspace_faq_scope_allowed(kind,ref,'edit');
  scope_name_cache := jsonb_build_object(kind || ':' || ref, faq_scope->'name');
  edit_allowed_cache := jsonb_build_object(kind || ':' || ref, to_jsonb(can_edit_scope));$part$
  );
  definition := hub.content_definition_replace(
    definition,
    $part$   if f.id is not null then
    select fv.* into v from hub.faq_versions fv where fv.faq_id=f.id and fv.state<>'WITHDRAWN' order by fv.version_no desc limit 1;
    target:=hub.workspace_faq_target(f.id);
    source:=jsonb_build_object('scope_type',f.scope_type,'scope_id',f.scope_id,'name',hub.workspace_faq_scope_access(target->>'level',target->>'id')->'name','target',target)||hub.workspace_faq_impact(f.id);
   end if;$part$,
    $part$   src_can_edit := false;
   if f.id is not null then
    select fv.* into v from hub.faq_versions fv where fv.faq_id=f.id and fv.state<>'WITHDRAWN' order by fv.version_no desc limit 1;
    target:=hub.workspace_faq_target(f.id);
    src_cache_key := coalesce(target->>'level', '') || ':' || coalesce(target->>'id', '');
    if scope_name_cache ? src_cache_key then
      src_name := scope_name_cache->src_cache_key;
    else
      src_name := hub.workspace_faq_scope_access(target->>'level', target->>'id')->'name';
      scope_name_cache := scope_name_cache || jsonb_build_object(src_cache_key, src_name);
    end if;
    if edit_allowed_cache ? src_cache_key then
      src_can_edit := (edit_allowed_cache->>src_cache_key)::boolean;
    else
      src_can_edit := hub.workspace_faq_scope_allowed(target->>'level', target->>'id', 'edit');
      edit_allowed_cache := edit_allowed_cache || jsonb_build_object(src_cache_key, to_jsonb(src_can_edit));
    end if;
    source:=jsonb_build_object('scope_type',f.scope_type,'scope_id',f.scope_id,'name',src_name,'target',target)||hub.workspace_faq_impact(f.id);
   end if;$part$
  );
  definition := hub.content_definition_replace(
    definition,
    $part$     'edit_source',case when f.id is not null and hub.workspace_faq_scope_allowed(target->>'level',target->>'id','edit') then target end)));$part$,
    $part$     'edit_source',case when f.id is not null and src_can_edit then target end)));$part$
  );
  execute definition;
end $migration$;

-- 5. hub.workspace_native_rows_before_scopes & hub.workspace_native_rows:
--    Materialize per-tab unrestricted flags once per call and eliminate duplicate
--    per-row permission/source scans while preserving exact restricted-scope checks.
create or replace function hub.workspace_native_rows_before_scopes()
 returns setof jsonb
 language sql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
  with perm as materialized (
    select
      hub.content_scope_lock() as _lock,
      hub.can('knowledge', 'view') as can_knowledge,
      hub.content_unrestricted('projects', 'view') as unr_projects,
      hub.content_unrestricted('brands', 'view') as unr_brands,
      hub.content_unrestricted('knowledge', 'view') as unr_knowledge
  ),
  raw_expiring_links as materialized (
    select l.asset_id, l.id as binding_id, l.project_id, l.target_type, l.target_key, l.usage, l.floor_from, l.floor_to, l.effective_to
    from hub.asset_links l
    join hub.assets a on a.id = l.asset_id and a.deleted_at is null
    where l.deleted_at is null and (a.effective_to is not null or l.effective_to is not null)
  ),
  raw_expiring_entity as materialized (
    select l.asset_id, l.id as binding_id, l.project_id, l.asset_role, l.effective_to
    from hub.entity_assets l
    join hub.assets a on a.id = l.asset_id and a.deleted_at is null
    where l.deleted_at is null and (a.effective_to is not null or l.effective_to is not null)
  ),
  raw_expiring_brand as materialized (
    select l.asset_id, l.id as binding_id, l.brand_id, l.asset_role, l.effective_to
    from hub.brand_assets l
    join hub.assets a on a.id = l.asset_id and a.deleted_at is null
    where l.deleted_at is null and (a.effective_to is not null or l.effective_to is not null)
  ),
  raw_expiring_unit as materialized (
    select l.asset_id, l.id as binding_id, l.project_id, l.commercial_type_id, l.asset_role
    from hub.commercial_type_assets l
    join hub.assets a on a.id = l.asset_id and a.deleted_at is null
    where l.deleted_at is null and a.effective_to is not null
  ),
  media(asset_id, binding_id, tab, kind, ref, expires_at, context, phases) as (
    select l.asset_id, l.binding_id, 'projects', 'project', p.public_project_id, l.effective_to,
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('target_type', l.target_type, 'target_key', l.target_key, 'usage', l.usage, 'floor_from', l.floor_from, 'floor_to', l.floor_to),
      array[p.rem_project_id]
    from raw_expiring_links l
    cross join perm
    join hub.projects p on p.id = l.project_id and p.deleted_at is null
    where (perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view'))
      and hub.media_target(p.id, l.target_type, l.target_key, 'view')
    union all
    select l.asset_id, l.binding_id, 'projects', 'project', p.public_project_id, l.effective_to,
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('usage', l.asset_role),
      array[p.rem_project_id]
    from raw_expiring_entity l
    cross join perm
    join hub.projects p on p.id = l.project_id and p.deleted_at is null
    where perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view')
    union all
    select l.asset_id, l.binding_id, 'brands', 'brand', b.public_brand_id, l.effective_to,
      hub.workspace_context('brand', b.public_brand_id) || jsonb_build_object('usage', l.asset_role),
      '{}'::text[]
    from raw_expiring_brand l
    cross join perm
    join hub.brands b on b.id = l.brand_id and b.deleted_at is null
    where perm.unr_brands or hub.content_scope_allowed('brand', b.public_brand_id, 'view')
    union all
    select l.asset_id, l.binding_id, 'projects', 'project', p.public_project_id, null::timestamptz,
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('unit_type', t.public_commercial_type_id, 'usage', l.asset_role),
      array[p.rem_project_id]
    from raw_expiring_unit l
    cross join perm
    join hub.projects p on p.id = l.project_id and p.deleted_at is null
    join hub.commercial_types t on t.id = l.commercial_type_id and t.deleted_at is null
    where perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view')
  ), rows(kind, item_id, source_tab, scope_type, scope_id, label, version, context, table_name, identity, owner_type, owner_key, ready, current_material, phases) as (
    select 'section', s.id::text, hub.content_scope_tab(s.scope_type), s.scope_type, s.scope_id, coalesce(f.label, s.title), to_jsonb(v),
      hub.workspace_context(s.scope_type, s.scope_id) || jsonb_build_object('tab', 'narrative', 'field', s.section_key, 'item', s.id),
      'content_section_versions', jsonb_build_object('id', v.id), 'section', s.id::text, true, true, v.applies_to_project_ids
    from hub.content_sections s
    cross join perm
    join hub.content_section_versions v on v.id = s.draft_version_id
    left join hub.field_catalog f on f.field_key = s.section_key
    where s.state <> 'WITHDRAWN'
      and (
        case
          when s.scope_type = 'project' and perm.unr_projects then
            exists (select 1 from hub.projects px where px.public_project_id = s.scope_id and px.deleted_at is null)
          when s.scope_type = 'brand' and perm.unr_brands then
            exists (select 1 from hub.brands bx where bx.public_brand_id = s.scope_id and bx.deleted_at is null)
          when s.scope_type = 'business' and perm.unr_knowledge then
            exists (select 1 from hub.businesses bzx where bzx.code = s.scope_id)
          when s.scope_type = 'corporate' and perm.unr_knowledge then
            s.scope_id = 'sena'
          when s.scope_type = 'programme' and perm.unr_knowledge then
            s.scope_id in ('LIVNEX', 'LIVNEX_GOLD', 'RENTNEX', 'RENTNEX_BENEFIT', 'RENTNEX_INVEST')
          when s.scope_type = 'project_group' and perm.unr_knowledge then
            exists (select 1 from staging.dw_project_groups gx where gx.project_group_id = s.scope_id)
            or exists (select 1 from staging.dw_projects dx where dx.source_record->>'rem_project_group_id' = s.scope_id)
          when s.scope_type = 'unit_type' and perm.unr_projects then
            exists (select 1 from hub.commercial_types cx join hub.projects px on px.id = cx.project_id where cx.id::text = s.scope_id and cx.deleted_at is null and px.deleted_at is null)
          else
            hub.section_visible(s.id) and hub.content_scope_allowed(s.scope_type, s.scope_id, 'view')
        end
      )
    union all
    select 'faq', f.id::text, 'knowledge', f.scope_type, f.scope_id, v.question, to_jsonb(v),
      hub.workspace_context(f.scope_type, f.scope_id) || jsonb_build_object('tab', 'faq', 'faq', f.id, 'question', v.question_key, 'item', f.id),
      'faq_versions', jsonb_build_object('id', v.id), 'faq', f.id::text,
      not exists (select 1 from hub.faq_sources fs join hub.knowledge_reviews kr on kr.candidate_id = fs.candidate_id where fs.faq_id = f.id and kr.decision <> 'accepted'),
      true, case when v.applicability_rule <> '{}' then hub.faq_rule_projects(v.applicability_rule, f.scope_type, f.scope_id) else v.applies_to_project_ids end
    from hub.content_faq_rows() f
    cross join perm
    join hub.faq_versions v on v.id = f.draft_version_id
    where f.state <> 'WITHDRAWN'
      and (perm.unr_knowledge or hub.content_source_allowed('faqs', to_jsonb(f), 'knowledge'))
    union all
    select 'unit_type', t.id::text, 'projects', 'project', p.public_project_id, v.payload->'public_name', to_jsonb(v),
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('tab', 'unit-types', 'unit_type', t.public_commercial_type_id, 'item', t.id),
      'commercial_type_versions', jsonb_build_object('id', v.id), 'commercial_type', t.id::text,
      (hub.unit_type_readiness(t.id)->>'ready')::boolean, v.payload = hub.unit_type_snapshot(t.id), array[p.rem_project_id]
    from hub.commercial_types t
    cross join perm
    join hub.projects p on p.id = t.project_id and p.deleted_at is null
    join lateral (select x.* from hub.commercial_type_versions x where x.commercial_type_id = t.id order by revision desc limit 1) v
      on v.revision = t.revision or v.state = 'returned' and t.status = 'draft' and t.revision = v.revision + 1
    where t.deleted_at is null and t.status <> 'withdrawn'
      and (perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view'))
    union all
    select 'price', r.id::text, 'projects', 'project', p.public_project_id, coalesce(v.payload->'display_text', jsonb_build_object('th', v.payload->>'public_price_id')), to_jsonb(v),
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('tab', 'prices', 'unit_type', (select public_commercial_type_id from hub.commercial_types where id = r.commercial_type_id and deleted_at is null), 'item', r.id, 'field', 'price.amount'),
      'project_price_versions', jsonb_build_object('id', v.id), 'price', r.id::text,
      (hub.project_price_readiness(r.id)->>'ready')::boolean, v.payload = hub.project_price_snapshot(r.id), array[p.rem_project_id]
    from hub.project_prices r
    cross join perm
    join hub.projects p on p.id = r.project_id and p.deleted_at is null
    join lateral (select x.* from hub.project_price_versions x where x.price_id = r.id order by revision desc limit 1) v
      on v.revision = r.revision or v.state = 'returned' and r.state = 'draft' and r.revision = v.revision + 1
    where r.state <> 'withdrawn'
      and (perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view'))
    union all
    select hub.project_commercial_entity(v.kind), v.record_id::text, 'projects', 'project', p.public_project_id,
      coalesce(nullif(v.payload->'legal_project_name', '{}'), nullif(v.payload->'conditions', '{}'), nullif(v.payload->'basis', '{}'), jsonb_build_object('th', coalesce(v.payload->>'programme_key', v.payload->>'component', v.payload->>'public_content_id'))), to_jsonb(v),
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('tab', v.kind, 'item', v.record_id, 'field', hub.project_commercial_entity(v.kind) || '.' || case v.kind when 'disclosures' then 'legal_project_name' when 'sales-terms' then 'conditions' when 'programmes' then 'programme_key' else 'percent' end),
      'project_commercial_versions', jsonb_build_object('id', v.id), hub.project_commercial_entity(v.kind), v.record_id::text,
      (hub.project_commercial_readiness(v.kind, v.record_id)->>'ready')::boolean, v.payload = hub.project_commercial_snapshot(v.kind, v.record_id), array[p.rem_project_id]
    from hub.project_commercial_versions v
    cross join perm
    join hub.projects p on p.id = v.project_id and p.deleted_at is null
    cross join lateral (select hub.web_source(hub.project_commercial_table(v.kind), jsonb_build_object('id', v.record_id)) value) r
    where not exists (select 1 from hub.project_commercial_versions later where later.kind = v.kind and later.record_id = v.record_id and later.revision > v.revision)
      and r.value->>'state' <> 'withdrawn'
      and ((r.value->>'revision')::integer = v.revision or v.state = 'returned' and r.value->>'state' = 'draft' and (r.value->>'revision')::integer = v.revision + 1)
      and (perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view'))
    union all
    select 'article', a.id::text, 'knowledge', 'article', a.id::text, v.title, to_jsonb(v), jsonb_build_object('article', a.id, 'item', a.id, 'field', 'article.title'),
      'article_versions', jsonb_build_object('id', v.id), 'article', a.id::text, hub.article_reference_issues(v.id) = '[]', true,
      array(select p.rem_project_id from hub.article_links l join hub.projects p on l.kind = 'project' and p.public_project_id = l.ref where l.version_id = v.id and p.deleted_at is null)
    from hub.content_article_rows() a
    cross join perm
    join hub.article_versions v on v.id = a.draft_version_id
    where perm.can_knowledge and a.state <> 'WITHDRAWN'
      and not exists (select 1 from hub.article_links l where l.version_id = v.id and not hub.article_reference_allowed(l.kind, l.ref))
    union all
    select 'question', q.question_key, 'knowledge', 'question', q.question_key, q.question_template,
      to_jsonb(q) || jsonb_build_object('version_no', q.revision, 'state', upper(q.status), 'editors', jsonb_build_array(q.version_author)),
      jsonb_build_object('tab', 'bank', 'question', q.question_key, 'field', 'faq_question.question_template'),
      'faq_questions', jsonb_build_object('question_key', q.question_key), 'faq_question', q.question_key, true, true, '{}'::text[]
    from hub.faq_questions q
    cross join perm
    where q.status <> 'retired' and perm.can_knowledge
    union all
    select 'glossary', g.term_key, 'knowledge', 'glossary', g.term_key, g.term,
      to_jsonb(g) || jsonb_build_object('version_no', g.revision, 'state', upper(g.status), 'editors', jsonb_build_array(g.version_author)),
      jsonb_build_object('tab', 'glossary', 'term', g.term_key, 'item', g.term_key, 'field', 'glossary.term'),
      null::text, null::jsonb, 'glossary', g.term_key, true, true, '{}'::text[]
    from hub.translation_glossary g
    cross join perm
    where g.status <> 'retired' and perm.can_knowledge
    union all
    select 'asset', a.id::text || ':' || m.binding_id::text, m.tab, m.kind, m.ref,
      coalesce(nullif(a.caption, '{}'), nullif(a.alt_text, '{}'), jsonb_build_object('th', a.original_filename)),
      jsonb_build_object('state', 'MEDIA', 'version_no', a.updated_at::text, 'effective_to', least(a.effective_to, m.expires_at)),
      m.context || jsonb_build_object('tab', 'media', 'item', a.id, 'binding', m.binding_id, 'field', case when a.effective_to is not null and (m.expires_at is null or a.effective_to <= m.expires_at) then 'asset.effective_to' else 'binding.effective_to' end, 'media_category', a.media_category),
      'assets', jsonb_build_object('id', a.id), 'asset', a.id::text, true, true, m.phases
    from media m
    join hub.assets a on a.id = m.asset_id
    where a.deleted_at is null and least(a.effective_to, m.expires_at) is not null and hub.can_read_asset(a.id)
    union all
    select 'solar', s.id::text, 'projects', 'project', p.public_project_id, s.usage_profile, to_jsonb(s) || jsonb_build_object('version_no', s.revision),
      hub.workspace_context('project', p.public_project_id) || jsonb_build_object('tab', 'features', 'item', s.id, 'field', 'solar_estimate.usage_profile'),
      'solar_estimates', jsonb_build_object('id', s.id), 'solar_estimate', s.id::text, s.as_of <= (current_timestamp at time zone 'Asia/Bangkok')::date, true, array[p.rem_project_id]
    from hub.solar_estimates s
    cross join perm
    join hub.projects p on p.id = s.project_id and p.deleted_at is null
    where s.state <> 'withdrawn'
      and (perm.unr_projects or hub.content_scope_allowed('project', p.public_project_id, 'view'))
    union all
    select 'promotion', p.id::text, 'promotions',
      case when p.promotion_tier in ('campaign', 'corporate') then 'corporate' else p.promotion_tier end,
      coalesce(pr.public_project_id, b.public_brand_id, p.owning_project_group_id, 'sena'),
      p.title,
      to_jsonb(p) || jsonb_build_object(
        'version_no', p.draft_revision,
        'state', case
          when prd.ready then 'APPROVED'
          when exists (select 1 from hub.promotion_reviews where promotion_id = p.id and review_revision = p.draft_revision) then 'IN_REVIEW'
          else 'DRAFT'
        end,
        'approved_by', null,
        'approvers', coalesce((
          select jsonb_agg(reviewed_by)
          from (
            select distinct on (review_type) reviewed_by, decision
            from hub.promotion_reviews
            where promotion_id = p.id and review_revision = p.draft_revision
            order by review_type, event_seq desc
          ) decisions where decision = 'APPROVED'
        ), '[]')
      ),
      hub.workspace_context(
        case when p.promotion_tier in ('campaign', 'corporate') then 'corporate' else p.promotion_tier end,
        coalesce(pr.public_project_id, b.public_brand_id, p.owning_project_group_id, 'sena')
      ) || jsonb_build_object('promotion', p.id, 'item', p.id, 'tab', 'promotions', 'field', 'promotion.title'),
      null::text, null::jsonb, 'promotion', p.id::text, prd.ready, true,
      array(select target.rem_project_id from hub.promotion_target_projects(p.id) tp join hub.projects target on target.id = tp.id)
    from hub.content_promotion_rows() p
    left join hub.projects pr on pr.id = p.project_id
    left join hub.brands b on b.id = p.owning_brand_id
    cross join lateral (select (hub.promotion_readiness(hub.promotion_payload(p.id))->>'ready')::boolean as ready) prd
    where hub.promotion_scope_visible(p.id)
      and (p.promotion_tier in ('campaign', 'corporate', 'project_group')
           or p.project_id is not null and pr.deleted_at is null
           or p.owning_brand_id is not null and b.deleted_at is null)
  )
  select to_jsonb(r) || jsonb_build_object(
    'state', upper(r.version->>'state'),
    'version_id', case when r.kind in ('promotion', 'solar', 'question', 'glossary', 'asset') then null else r.version->>'id' end,
    'version_no', case when r.kind = 'asset' then null else coalesce(r.version->'version_no', r.version->'revision') end,
    'editors', coalesce(r.version->'editors', '[]'),
    'reviewers', coalesce((select jsonb_agg(distinct x) from jsonb_path_query(r.version, '$.translations.**.reviewed_by') x where x <> 'null'), '[]') ||
      coalesce((
        select jsonb_agg(distinct t.reviewed_by)
        from hub.content_translations t
        where r.current_material and t.owner_type = r.owner_type and t.owner_key = r.owner_key
          and t.translation_state = 'reviewed' and t.en_from_th_version = t.th_version and t.reviewed_by is not null
      ), '[]'),
    'approvers', coalesce(r.version->'approvers', case when r.version->>'approved_by' is not null then jsonb_build_array(r.version->'approved_by') else '[]'::jsonb end),
    'expires_on', case when r.kind <> 'asset' then coalesce(r.version->'effective_to', r.version#>'{payload,valid_to}', r.version#>'{payload,effective_to}') end,
    'expires_at', case when r.kind = 'promotion' then r.version->'ends_at' when r.kind = 'asset' then r.version->'effective_to' end,
    'review_due', r.version->'review_due'
  )
  from rows r
$function$;

create or replace function hub.workspace_native_rows()
 returns setof jsonb
 language sql
 security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
  with perm as materialized (
    select
      hub.content_scope_lock() as _lock,
      hub.can('knowledge', 'view') as can_knowledge,
      hub.content_unrestricted('projects', 'view') as unr_projects,
      hub.content_unrestricted('brands', 'view') as unr_brands,
      hub.content_unrestricted('knowledge', 'view') as unr_knowledge
  )
  select case when r->>'kind' = 'promotion' then hub.content_promotion_projection(r) ||
    jsonb_build_object(
      'scope_type', context.kind,
      'scope_id', context.ref,
      'phases', (select coalesce(jsonb_agg(x), '[]') from jsonb_array_elements_text(r->'phases') x
        where hub.content_project_allowed('promotions', 'view', x) and hub.content_project_allowed('projects', 'view', x)),
      'context', hub.workspace_context(context.kind, context.ref) || jsonb_build_object(
        'promotion', r->'item_id', 'item', r->'item_id', 'tab', 'promotions', 'field', 'promotion.title'
      )
    )
    else r end
  from hub.workspace_native_rows_before_scopes() r
  cross join perm
  left join lateral (
    select r->>'scope_type' kind, r->>'scope_id' ref, 0 priority
    where r->>'kind' = 'promotion' and hub.content_promotion_reference_visible(r->>'scope_type', r->>'scope_id')
    union all
    select 'project', p.public_project_id, 1
    from hub.promotion_target_projects(case when r->>'kind' = 'promotion' then (r->>'item_id')::uuid end) target
    join hub.projects p on p.id = target.id
    where r->>'kind' = 'promotion' and hub.content_promotion_reference_visible('project', p.id::text)
    order by priority, ref limit 1
  ) context on true
  where case
    when r->>'kind' = 'promotion' then context.ref is not null and hub.promotion_scope_visible((r->>'item_id')::uuid)
    when r->>'kind' = 'glossary' then perm.can_knowledge
    when r->>'table_name' is not null then
      case
        when r->>'table_name' not in ('assets', 'content_translations', 'public_promotions')
             and ((r->>'source_tab' = 'projects' and perm.unr_projects)
                  or (r->>'source_tab' = 'brands' and perm.unr_brands)
                  or (r->>'source_tab' = 'knowledge' and perm.unr_knowledge))
        then true
        else hub.content_source_allowed(r->>'table_name', hub.web_source(r->>'table_name', r->'identity'), r->>'source_tab')
      end
    else false
  end
$function$;

-- 6. audit.change_log B-tree expression indexes + hub.content_history rewrite:
--    Replaces hundreds of per-UUID GIN bitmap scans with single index-only B-tree probes.
create index if not exists change_log_table_after_id_idx
  on audit.change_log (table_name, (after_row->>'id'), id desc) where after_row ? 'id';
create index if not exists change_log_table_before_id_idx
  on audit.change_log (table_name, (before_row->>'id'), id desc) where before_row ? 'id';
create index if not exists change_log_table_after_project_idx
  on audit.change_log (table_name, (after_row->>'project_id'), id desc) where after_row ? 'project_id';
create index if not exists change_log_table_before_project_idx
  on audit.change_log (table_name, (before_row->>'project_id'), id desc) where before_row ? 'project_id';
create index if not exists change_log_table_after_asset_idx
  on audit.change_log (table_name, (after_row->>'asset_id'), id desc) where after_row ? 'asset_id';
create index if not exists change_log_table_before_asset_idx
  on audit.change_log (table_name, (before_row->>'asset_id'), id desc) where before_row ? 'asset_id';
create index if not exists change_log_table_after_scope_idx
  on audit.change_log (table_name, (after_row->>'scope_id'), id desc) where after_row ? 'scope_id';
create index if not exists change_log_table_after_owner_idx
  on audit.change_log (table_name, (after_row->>'owner_key'), id desc) where after_row ? 'owner_key';

create or replace function hub.content_history(kind text, ref text, before_id bigint default null::bigint, page_size integer default 50)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  rows jsonb := '[]'::jsonb;
  cand_ids bigint[] := '{}';
  ev audit.change_log;
  ctx jsonb;
  faq_scope jsonb;
  target_project_ids uuid[] := '{}';
  target_project_id_texts text[] := '{}';
  target_public_ids text[] := '{}';
  target_rem_ids text[] := '{}';
  target_asset_ids uuid[] := '{}';
  target_asset_id_texts text[] := '{}';
  target_brand_id uuid;
  target_brand_ref text;
  target_section_ids text[] := '{}';
  target_contact_ids text[] := '{}';
  target_faq_ids text[] := '{}';
  target_promo_ids text[] := '{}';
  target_review_item_ids text[] := '{}';
  has_review_audit boolean;
  small_shared_tables text[];
  project_tables constant text[] := array[
    'hub.model_types', 'hub.entity_assets', 'hub.commercial_types', 'hub.commercial_type_sources',
    'hub.commercial_type_assets', 'hub.commercial_type_versions', 'hub.project_facts',
    'hub.project_buildings', 'hub.project_selling_points', 'hub.project_facilities',
    'hub.project_features', 'hub.solar_estimates', 'hub.project_places', 'hub.project_prices',
    'hub.project_price_versions', 'hub.project_disclosures', 'hub.project_sales_terms',
    'hub.project_programmes', 'hub.project_progress', 'hub.project_commercial_versions',
    'hub.website_text_decision', 'hub.asset_links', 'hub.media_links', 'hub.media_link_targets'
  ];
begin
  if not hub.content_scope_allowed(kind, ref, 'view') then
    perform hub.workspace_faq_scope_access(kind, ref);
  end if;
  if page_size is null or page_size not between 1 and 100 or before_id <= 0 then
    raise exception 'Invalid history page' using errcode = '23514';
  end if;

  small_shared_tables := array[
    'hub.publication_releases', 'hub.web_publications', 'hub.publication_release_members',
    'hub.web_pages', 'hub.web_changes', 'hub.articles', 'hub.article_versions', 'hub.article_links',
    'hub.entity_aliases', 'hub.knowledge_fact_candidates', 'hub.faq_intake_decisions'
  ];
  has_review_audit := exists (
    select 1 from audit.change_log a
    where a.table_name = 'hub.content_review_versions' and (before_id is null or a.id < before_id)
    limit 1
  );

  if kind = 'project' then
    if hub.content_scope_allowed('project', ref, 'view') then
      target_project_ids := hub.workspace_projects('project', ref);
    else
      faq_scope := hub.workspace_faq_scope_access('project', ref);
      select coalesce(array_agg((x->>'id')::uuid), '{}') into target_project_ids
      from jsonb_array_elements(coalesce(faq_scope->'projects', '[]'::jsonb)) x;
    end if;
    if cardinality(target_project_ids) = 0 then
      select coalesce(array_agg(p.id), '{}') into target_project_ids
      from hub.projects p where p.public_project_id = ref and p.deleted_at is null;
    end if;
    select coalesce(array_agg(x::text), '{}') into target_project_id_texts from unnest(target_project_ids) x;

    select
      coalesce(array_agg(distinct p.public_project_id), '{}'),
      coalesce(array_agg(distinct p.rem_project_id), '{}')
    into target_public_ids, target_rem_ids
    from hub.projects p where p.id = any(target_project_ids);

    select p.brand_id, b.public_brand_id into target_brand_id, target_brand_ref
    from hub.projects p left join hub.brands b on b.id = p.brand_id and b.deleted_at is null
    where p.id = any(target_project_ids) limit 1;

    select coalesce(array_agg(pr.id::text), '{}') into target_promo_ids
    from hub.public_promotions pr
    where pr.project_id = any(target_project_ids)
       or (target_brand_id is not null and pr.owning_brand_id = target_brand_id)
       or pr.all_active_projects
       or exists (select 1 from jsonb_array_elements(coalesce(pr.targets, '[]'::jsonb)) t where t->>'type' in ('project', 'brand', 'project_group'));

    select coalesce(array_agg(distinct x.asset_id), '{}') into target_asset_ids
    from (
      select asset_id from hub.entity_assets where project_id = any(target_project_ids) and deleted_at is null
      union
      select asset_id from hub.asset_links where project_id = any(target_project_ids) and deleted_at is null
      union
      select asset_id from hub.commercial_type_assets where project_id = any(target_project_ids) and deleted_at is null
    ) x where x.asset_id is not null;
    select coalesce(array_agg(x::text), '{}') into target_asset_id_texts from unnest(target_asset_ids) x;

    select coalesce(array_agg(s.id::text), '{}') into target_section_ids
    from hub.content_sections s
    where s.scope_type = 'project' and (s.scope_id = any(target_public_ids) or s.scope_id = any(target_rem_ids));

    select coalesce(array_agg(c.id::text), '{}') into target_contact_ids
    from hub.contacts c
    where c.scope_type = 'project' and c.scope_id = any(target_public_ids);

    select coalesce(array_agg(f.id::text), '{}') into target_faq_ids
    from hub.faqs f
    where (f.scope_type = 'project' and f.scope_id = any(target_rem_ids))
       or (f.scope_type = 'unit_type' and exists (
            select 1 from hub.commercial_types ct where ct.project_id = any(target_project_ids) and ct.id::text = f.scope_id
          ));

    if has_review_audit then
      select coalesce(array_agg(distinct x.item_id), '{}') into target_review_item_ids
      from (
        select pid::text as item_id from unnest(target_project_ids) pid
        union select target_brand_id::text where target_brand_id is not null
        union select sid from unnest(target_section_ids) sid
        union select cid from unnest(target_contact_ids) cid
        union select fid from unnest(target_faq_ids) fid
        union select id::text from hub.commercial_types where project_id = any(target_project_ids)
        union select id::text from hub.project_prices where project_id = any(target_project_ids)
        union select id::text from hub.project_disclosures where project_id = any(target_project_ids)
        union select id::text from hub.project_sales_terms where project_id = any(target_project_ids)
        union select id::text from hub.project_programmes where project_id = any(target_project_ids)
        union select id::text from hub.project_progress where project_id = any(target_project_ids)
        union select id::text from hub.project_facts where project_id = any(target_project_ids)
        union select id::text from hub.project_features where project_id = any(target_project_ids)
        union select id::text from hub.project_places where project_id = any(target_project_ids)
        union select id::text from hub.solar_estimates where project_id = any(target_project_ids)
      ) x where x.item_id is not null;
    end if;

    with candidate_ids as (
      select a.id from audit.change_log a
      where a.table_name = 'hub.projects' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_project_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.projects' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_project_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = any(project_tables || array['hub.entity_versions'])
        and a.after_row ? 'project_id' and (a.after_row->>'project_id') = any(target_project_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = any(project_tables || array['hub.entity_versions'])
        and a.before_row ? 'project_id' and (a.before_row->>'project_id') = any(target_project_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.entity_versions' and a.after_row @> '{"entity_type":"web_page"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.entity_versions' and a.before_row @> '{"entity_type":"web_page"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.assets' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.assets' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
        and a.after_row ? 'asset_id' and (a.after_row->>'asset_id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
        and a.before_row ? 'asset_id' and (a.before_row->>'asset_id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where target_brand_id is not null and a.table_name = 'hub.brands'
        and a.after_row ? 'id' and (a.after_row->>'id') = target_brand_id::text
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where target_brand_id is not null and a.table_name = 'hub.brands'
        and a.before_row ? 'id' and (a.before_row->>'id') = target_brand_id::text
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where target_brand_id is not null and a.table_name in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
        and a.after_row @> jsonb_build_object('brand_id', target_brand_id::text)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where target_brand_id is not null and a.table_name in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
        and a.before_row @> jsonb_build_object('brand_id', target_brand_id::text)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.contacts' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = any(target_public_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on a.table_name || '' = 'hub.contacts' and a.before_row @> jsonb_build_object('scope_id', pub_id)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_sections' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_section_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_sections' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_section_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_section_ids) sid
      join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.after_row @> jsonb_build_object('section_id', sid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_section_ids) sid
      join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.before_row @> jsonb_build_object('section_id', sid)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.faqs' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.faqs' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_faq_ids) fid
      join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.after_row @> jsonb_build_object('faq_id', fid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_faq_ids) fid
      join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.before_row @> jsonb_build_object('faq_id', fid)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_gaps' and a.after_row ? 'project_id' and (a.after_row->>'project_id') = any(target_rem_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_gaps' and a.before_row ? 'project_id' and (a.before_row->>'project_id') = any(target_rem_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_translations' and a.after_row ? 'scope_id'
        and ((a.after_row->>'scope_id') = any(target_public_ids) or (target_brand_ref is not null and (a.after_row->>'scope_id') = target_brand_ref))
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('scope_id', pub_id)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where target_brand_ref is not null and a.table_name || '' = 'hub.content_translations'
        and a.before_row @> jsonb_build_object('scope_id', target_brand_ref)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_translations' and a.after_row ? 'owner_key'
        and (a.after_row->>'owner_key') = any(target_section_ids || target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_section_ids || target_faq_ids) ok
      join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('owner_key', ok)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"article"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"article"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_review_item_ids) rid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.after_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_review_item_ids) rid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.before_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_project_ids) pid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.after_row @> jsonb_build_object('identity', jsonb_build_object('project_id', pid::text))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_project_ids) pid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.before_row @> jsonb_build_object('identity', jsonb_build_object('project_id', pid::text))
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and (a.after_row @> '{"kind":"page_config"}'::jsonb or a.after_row @> '{"kind":"article"}'::jsonb)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where cardinality(target_promo_ids) > 0
        and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.after_row ? 'id' and (a.after_row->>'id') = any(target_promo_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where cardinality(target_promo_ids) > 0
        and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.before_row ? 'id' and (a.before_row->>'id') = any(target_promo_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_promo_ids) prid
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.after_row @> jsonb_build_object('promotion_id', prid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_promo_ids) prid
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.before_row @> jsonb_build_object('promotion_id', prid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
        and a.after_row @> jsonb_build_object('payload', jsonb_build_object('target_project_ids', jsonb_build_array(pub_id)))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
        and a.before_row @> jsonb_build_object('payload', jsonb_build_object('target_project_ids', jsonb_build_array(pub_id)))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
        and a.after_row @> jsonb_build_object('resolved_project_ids', jsonb_build_array(pub_id))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_public_ids) pub_id
      join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
        and a.before_row @> jsonb_build_object('resolved_project_ids', jsonb_build_array(pub_id))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_rem_ids) rem_id
      join audit.change_log a on (a.table_name || '') in ('hub.content_sections', 'hub.content_section_versions', 'hub.faqs', 'hub.faq_versions', 'hub.faq_sources')
        and a.after_row @> jsonb_build_object('applies_to_project_ids', jsonb_build_array(rem_id))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_rem_ids) rem_id
      join audit.change_log a on (a.table_name || '') in ('hub.content_sections', 'hub.content_section_versions', 'hub.faqs', 'hub.faq_versions', 'hub.faq_sources')
        and a.before_row @> jsonb_build_object('applies_to_project_ids', jsonb_build_array(rem_id))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(small_shared_tables) st(tname)
      join audit.change_log a on a.table_name = st.tname
      where before_id is null or a.id < before_id
    )
    select coalesce(array_agg(distinct id order by id desc), '{}') into cand_ids from candidate_ids;
  else
    if kind = 'brand' then
      select b.id into target_brand_id from hub.brands b where b.public_brand_id = ref and b.deleted_at is null;
      if target_brand_id is not null then
        select coalesce(array_agg(distinct ba.asset_id), '{}') into target_asset_ids
        from hub.brand_assets ba where ba.brand_id = target_brand_id and ba.deleted_at is null and ba.asset_id is not null;
        select coalesce(array_agg(x::text), '{}') into target_asset_id_texts from unnest(target_asset_ids) x;
        select coalesce(array_agg(pr.id::text), '{}') into target_promo_ids
        from hub.public_promotions pr where pr.owning_brand_id = target_brand_id;
      end if;
    end if;

    select coalesce(array_agg(s.id::text), '{}') into target_section_ids
    from hub.content_sections s
    where (s.scope_type = kind or kind = 'project_group' and s.scope_type = 'rem_project_group')
      and s.scope_id = ref;

    select coalesce(array_agg(c.id::text), '{}') into target_contact_ids
    from hub.contacts c
    where c.scope_type = kind and c.scope_id = ref;

    select coalesce(array_agg(f.id::text), '{}') into target_faq_ids
    from hub.faqs f
    where (f.scope_type = kind or kind = 'project_group' and f.scope_type = 'rem_project_group')
      and f.scope_id = ref;

    if has_review_audit then
      select coalesce(array_agg(distinct x.item_id), '{}') into target_review_item_ids
      from (
        select target_brand_id::text as item_id where target_brand_id is not null
        union select ba.id::text from hub.brand_assets ba where target_brand_id is not null and ba.brand_id = target_brand_id
        union select aid::text from unnest(target_asset_ids) aid
        union select sid from unnest(target_section_ids) sid
        union select cid from unnest(target_contact_ids) cid
        union select fid from unnest(target_faq_ids) fid
      ) x where x.item_id is not null;
    end if;

    with candidate_ids as (
      select a.id from audit.change_log a
      where kind = 'brand' and target_brand_id is not null and a.table_name = 'hub.brands'
        and a.after_row ? 'id' and (a.after_row->>'id') = target_brand_id::text
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and target_brand_id is not null and a.table_name = 'hub.brands'
        and a.before_row ? 'id' and (a.before_row->>'id') = target_brand_id::text
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and target_brand_id is not null and (a.table_name || '') in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
        and a.after_row @> jsonb_build_object('brand_id', target_brand_id::text)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and target_brand_id is not null and (a.table_name || '') in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
        and a.before_row @> jsonb_build_object('brand_id', target_brand_id::text)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and a.table_name = 'hub.assets' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and a.table_name = 'hub.assets' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
        and a.after_row ? 'asset_id' and (a.after_row->>'asset_id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
        and a.before_row ? 'asset_id' and (a.before_row->>'asset_id') = any(target_asset_id_texts)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'business' and a.table_name in ('hub.businesses', 'hub.brand_business')
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.contacts' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
        and (a.after_row->>'scope_type') = kind
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.contacts' and a.before_row @> jsonb_build_object('scope_type', kind, 'scope_id', ref)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_sections' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_section_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_sections' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_section_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_section_ids) sid
      join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.after_row @> jsonb_build_object('section_id', sid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_section_ids) sid
      join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.before_row @> jsonb_build_object('section_id', sid)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_sections' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.content_sections' and a.before_row @> jsonb_build_object('scope_id', ref)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.faqs' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.faqs' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_faq_ids) fid
      join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.after_row @> jsonb_build_object('faq_id', fid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_faq_ids) fid
      join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.before_row @> jsonb_build_object('faq_id', fid)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.faqs' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.faqs' and a.before_row @> jsonb_build_object('scope_id', ref)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'corporate' and a.table_name in ('hub.faq_questions', 'hub.faq_question_versions', 'hub.translation_glossary')
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_translations' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('scope_id', ref)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name = 'hub.content_translations' and a.after_row ? 'owner_key'
        and (a.after_row->>'owner_key') = any(target_section_ids || target_faq_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_section_ids || target_faq_ids) ok
      join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('owner_key', ok)
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"article"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"article"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"question"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"question"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_review_item_ids) rid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.after_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_review_item_ids) rid
      join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
        and a.before_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
      where before_id is null or a.id < before_id
      union
      select a.id from audit.change_log a
      where has_review_audit and kind = 'corporate' and a.table_name || '' = 'hub.content_review_versions'
        and (a.after_row @> '{"kind":"question"}'::jsonb or a.after_row @> '{"kind":"glossary"}'::jsonb
             or a.after_row @> '{"kind":"article"}'::jsonb or a.after_row @> '{"kind":"page_config"}'::jsonb)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where has_review_audit and kind <> 'corporate' and a.table_name || '' = 'hub.content_review_versions'
        and a.after_row @> '{"kind":"page_config"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.entity_versions' and a.after_row @> '{"entity_type":"web_page"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where a.table_name || '' = 'hub.entity_versions' and a.before_row @> '{"entity_type":"web_page"}'::jsonb
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and cardinality(target_promo_ids) > 0
        and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.after_row ? 'id' and (a.after_row->>'id') = any(target_promo_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from audit.change_log a
      where kind = 'brand' and cardinality(target_promo_ids) > 0
        and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.before_row ? 'id' and (a.before_row->>'id') = any(target_promo_ids)
        and (before_id is null or a.id < before_id)
      union
      select a.id from unnest(target_promo_ids) prid
      join audit.change_log a on kind = 'brand' and (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.after_row @> jsonb_build_object('promotion_id', prid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(target_promo_ids) prid
      join audit.change_log a on kind = 'brand' and (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
        and a.before_row @> jsonb_build_object('promotion_id', prid)
      where before_id is null or a.id < before_id
      union
      select a.id from unnest(small_shared_tables) st(tname)
      join audit.change_log a on a.table_name = st.tname
      where before_id is null or a.id < before_id
    )
    select coalesce(array_agg(distinct id order by id desc), '{}') into cand_ids from candidate_ids;
  end if;

  for ev in
    select * from audit.change_log l
    where l.id = any(cand_ids)
    order by l.id desc
  loop
    ctx := null;
    select x into ctx
    from (
      select distinct on (x->>'kind', x->>'ref') x
      from hub.workspace_history_contexts(ev.table_name, coalesce(ev.after_row, ev.before_row)) x
      where hub.workspace_history_matches(x, kind, ref)
    ) matched
    limit 1;
    if ctx is not null and hub.workspace_history_visible(ev) then
      rows := rows || jsonb_build_array(hub.workspace_history_event(ev, ctx));
      exit when jsonb_array_length(rows) > page_size;
    end if;
  end loop;

  return jsonb_build_object(
    'items', case when jsonb_array_length(rows) > page_size then rows - (jsonb_array_length(rows) - 1) else rows end,
    'next_cursor', case when jsonb_array_length(rows) > page_size then rows->(page_size - 1)->>'audit_id' end
  );
end $function$;

-- 7. hub.workspace_projects: per-kind indexed lookups + single unrestricted check
--    instead of calling content_scope_allowed() on all 82 projects on every call.
create or replace function hub.workspace_projects(kind text, ref text)
 returns uuid[]
 language plpgsql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  result uuid[] := '{}';
  unr boolean;
begin
  perform hub.content_scope_access(kind, ref, 'view');
  if kind = 'project' then
    select g.members into result
    from hub.workspace_confirmed_groups() g
    where exists (select 1 from hub.projects p where p.public_project_id = ref and p.id = any(g.members));
    if result is not null then
      return result;
    end if;
    unr := hub.content_unrestricted('projects', 'view');
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    where p.deleted_at is null and p.public_project_id = ref
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
    return result;
  end if;

  unr := hub.content_unrestricted('projects', 'view');
  if kind = 'business' then
    if not exists (select 1 from hub.brand_business where business_code = ref) then
      return '{}'::uuid[];
    end if;
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    where p.deleted_at is null
      and hub.business_project_matches(ref, p.rem_project_id)
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  elsif kind = 'brand' then
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    join hub.brands b on b.id = p.brand_id and b.public_brand_id = ref
    where p.deleted_at is null
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  elsif kind = 'corporate' then
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    where p.deleted_at is null
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  elsif kind = 'programme' then
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    where p.deleted_at is null
      and exists (select 1 from hub.project_programmes x where x.project_id = p.id and upper(x.programme_key) = ref and x.participating)
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  elsif kind = 'project_group' then
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.projects p
    where p.deleted_at is null
      and exists (select 1 from staging.dw_projects d where d.rem_project_id = p.rem_project_id and d.source_record->>'rem_project_group_id' = ref)
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  elsif kind = 'unit_type' then
    select coalesce(array_agg(p.id order by p.public_project_id), '{}') into result
    from hub.commercial_types c
    join hub.projects p on p.id = c.project_id and p.deleted_at is null
    where c.id::text = ref and c.deleted_at is null
      and (unr or hub.content_scope_allowed('project', p.public_project_id, 'view'));
  end if;
  return result;
end $function$;

-- 8. hub.workspace_home: replace O(N^2) jsonb array scans/copies on tasks & projects
--    with O(1) jsonb hash-set deduplication + jsonb[] array_append, and hoist permission flags.
create or replace function hub.workspace_home(
  bud text default null::text,
  brand text default null::text,
  page_offset integer default 0,
  page_size integer default 25,
  task_kind text default null::text,
  selected_gap uuid default null::uuid
)
 returns jsonb
 language plpgsql
 stable security definer
 set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  actor uuid;
  projects_arr jsonb[] := '{}';
  tasks_arr jsonb[] := '{}';
  seen_task_ids jsonb := '{}'::jsonb;
  projects jsonb := '[]';
  tasks jsonb := '[]';
  p record;
  r record;
  faq_scope record;
  item jsonb;
  readiness jsonb;
  preview jsonb;
  context jsonb;
  category text;
  task_id text;
  deadline date;
  today date := (current_timestamp at time zone 'Asia/Bangkok')::date;
  selected jsonb;
  total integer;
  missing_projects integer := 0;
  task_total integer;
  task_counts jsonb;
  brand_groups jsonb := '[]';
  bud_groups jsonb;
  cover jsonb;
  blogo jsonb;
  u_count integer;
  f_count integer;
  pr_count integer;
  proj_idx integer := 0;
  can_knowledge boolean;
  can_promotions boolean;
  unr_projects boolean;
  unr_brands boolean;
begin
  actor := hub.workspace_require();
  if page_offset is null or page_size is null or page_offset not between 0 and 100000 or page_size not between 1 and 100 or length(bud) > 200 or length(brand) > 128
     or task_kind is not null and task_kind not in ('returned', 'approval', 'publish', 'expiring', 'fact_missing', 'review_due', 'unanswered') then
    raise exception 'Invalid workspace filters' using errcode = '23514';
  end if;

  can_knowledge := hub.can('knowledge', 'view');
  can_promotions := hub.can('promotions', 'view');
  unr_projects := hub.content_unrestricted('projects', 'view');
  unr_brands := hub.content_unrestricted('brands', 'view');

  for p in
    select x.*, b.public_brand_id, b.public_name as brand_name, bu.rem_bu_id, bu.rem_bu_code, bu.rem_bu_name, bu.source_snapshot_at
    from hub.content_project_rows('projects') x
    left join hub.content_brand_rows('brands') b on b.id = x.brand_id and (unr_brands or hub.content_scope_allowed('brand', b.public_brand_id, 'view'))
    left join hub.workspace_project_bu() bu on bu.project_id = x.id
    where x.deleted_at is null
      and (unr_projects or hub.content_scope_allowed('project', x.public_project_id, 'view'))
      and (bud is null or bu.rem_bu_id = bud)
      and (brand is null or b.public_brand_id = brand)
    order by x.public_project_id
  loop
    if proj_idx < page_offset or proj_idx >= page_offset + page_size then
      readiness := jsonb_build_object('required_missing', hub.project_required_missing_summary(p.public_project_id));
      cover := null; blogo := null; u_count := null; f_count := null; pr_count := null;
    else
      readiness := hub.workspace_project_readiness(p.public_project_id);
      select jsonb_build_object('id', top_cand.id, 'public_url', top_cand.public_url) into cover
      from (
        select cand.id, cand.public_url, row_number() over (order by cand.prio, cand.sec, cand.ord, cand.id) as rnk
        from (
          select a.id, a.public_url, case ea.asset_role when 'hero' then 1 else 2 end as prio, (not ea.is_primary)::int as sec, ea.display_order as ord
          from hub.entity_assets ea join hub.assets a on a.id = ea.asset_id
          where ea.project_id = p.id and ea.model_id is null and ea.deleted_at is null and a.deleted_at is null
            and ea.asset_role in ('hero', 'thumbnail') and a.mime_type like 'image/%' and a.media_category is distinct from 'legal_document'
          union all
          select a.id, a.public_url,
            case
              when al.usage = 'hero' then 3
              when a.media_category = 'exterior' then 4
              when a.media_category = 'facility' then 5
              when a.media_category = 'interior' then 6
              else 7
            end as prio,
            0 as sec, al.sort as ord
          from hub.asset_links al join hub.assets a on a.id = al.asset_id
          where al.project_id = p.id and al.deleted_at is null and a.deleted_at is null
            and a.mime_type like 'image/%'
            and coalesce(a.media_category, '') not in ('floor_plan', 'unit_plan', 'map', 'master_plan', 'legal_document', 'promotion_ad')
        ) cand
        order by cand.prio, cand.sec, cand.ord, cand.id
        limit 3
      ) top_cand
      where hub.can_read_asset(top_cand.id)
      order by top_cand.rnk
      limit 1;

      if p.brand_id is not null and p.public_brand_id is not null then
        select jsonb_build_object('id', a.id, 'public_url', a.public_url) into blogo
        from hub.brand_assets ba join hub.assets a on a.id = ba.asset_id
        where ba.brand_id = p.brand_id and ba.deleted_at is null and a.deleted_at is null
          and ba.asset_role = 'logo_primary' and ba.is_primary and a.mime_type like 'image/%'
          and hub.can_read_asset(a.id)
        limit 1;
      else
        blogo := null;
      end if;

      select count(*) into u_count from hub.commercial_types ct where ct.project_id = p.id and ct.deleted_at is null and ct.status <> 'withdrawn';
      f_count := case when can_knowledge then (
        select count(*) from hub.faqs fq where fq.scope_type = 'project' and fq.scope_id = p.rem_project_id and fq.state <> 'WITHDRAWN'
      ) else 0 end;
      pr_count := case when can_promotions then (
        select count(*) from hub.public_promotions pr
        where (pr.project_id = p.id or pr.owning_brand_id = p.brand_id or pr.all_active_projects)
          and pr.ends_at > now() and hub.promotion_scope_visible(pr.id)
      ) else 0 end;
    end if;

    if coalesce((readiness->>'required_missing')::integer, 0) > 0 then
      missing_projects := missing_projects + 1;
    end if;

    projects_arr := array_append(projects_arr, jsonb_build_object(
      'ref', p.public_project_id,
      'name', p.public_name,
      'rem_project_id', p.rem_project_id,
      'published', p.published_version_id is not null,
      'cover_image', cover,
      'brand_logo', blogo,
      'unit_type_count', u_count,
      'faq_count', f_count,
      'promotion_count', pr_count,
      'brand', case when p.public_brand_id is not null then jsonb_build_object('ref', p.public_brand_id, 'name', p.brand_name) end,
      'bud', case when p.rem_bu_id is not null then jsonb_build_object('id', p.rem_bu_id, 'code', p.rem_bu_code, 'name', p.rem_bu_name, 'as_of', p.source_snapshot_at) end,
      'readiness', readiness
    ));
    proj_idx := proj_idx + 1;

    if can_knowledge then
      for faq_scope in
        select null::uuid id, null::text public_id
        union all
        select t.id, t.public_commercial_type_id from hub.commercial_types t
        where t.project_id = p.id and t.deleted_at is null and t.status <> 'withdrawn'
      loop
        preview := hub.workspace_missing_fact_cells(p.id, faq_scope.public_id);
        for item in select value from jsonb_array_elements(coalesce(preview->'cells', '[]')) where value->>'state' = 'waiting_for_fact' loop
          for r in select value field_key from jsonb_array_elements_text(coalesce(item->'missing_fact_keys', '[]')) loop
            task_id := 'fact:' || p.public_project_id || ':' || (item->>'question_key') || ':' || r.field_key || ':' || case when r.field_key = 'price.amount' then coalesce(faq_scope.id::text, 'project') else 'project' end;
            if not (seen_task_ids ? task_id) then
              seen_task_ids := seen_task_ids || jsonb_build_object(task_id, true);
              context := hub.workspace_context('project', p.public_project_id)
                || jsonb_build_object('tab', case when r.field_key = 'price.amount' then 'prices' else 'facts' end, 'field', r.field_key, 'question', item->>'question_key')
                || jsonb_strip_nulls(jsonb_build_object('unit_type', faq_scope.public_id));
              select context || jsonb_strip_nulls(jsonb_build_object('grain', f.grain, 'item', f.id, 'phase', case when f.grain like 'phase:%' then substr(f.grain, 7) end)) into context
              from (select 1) seed
              left join lateral (
                select x.id, x.grain from hub.project_facts x
                where x.project_id = p.id and x.fact_key = r.field_key and x.grain in ('project', 'phase:' || p.rem_project_id)
                order by (x.grain <> 'project') desc limit 1
              ) f on true;
              tasks_arr := array_append(tasks_arr, jsonb_build_object(
                'id', task_id,
                'category', 'fact_missing',
                'kind', case when r.field_key = 'price.amount' then 'price' else 'fact' end,
                'label', jsonb_build_object('th', item->>'question_label'),
                'project', p.public_project_id,
                'project_name', p.public_name,
                'context', context
              ));
            end if;
          end loop;
        end loop;
      end loop;
    end if;

    for r in select f.id, f.fact_key, f.grain, f.valid_to, f.as_of, c.review_every_days, c.label from hub.project_facts f join hub.field_catalog c on c.field_key = f.fact_key where f.project_id = p.id loop
      context := hub.workspace_context('project', p.public_project_id) || jsonb_strip_nulls(jsonb_build_object('tab', 'facts', 'field', r.fact_key, 'item', r.id, 'grain', r.grain,
        'phase', case when r.grain like 'phase:%' then substr(r.grain, 7) end, 'building', case when r.grain like 'building:%' then substr(r.grain, 10) end));
      for category, deadline in select 'expiring', r.valid_to union all select 'review_due', r.as_of + r.review_every_days loop
        if deadline <= today + 30 then
          tasks_arr := array_append(tasks_arr, jsonb_build_object(
            'id', category || ':fact:' || r.id, 'category', category, 'kind', 'fact', 'item_id', r.id,
            'label', r.label, 'project', p.public_project_id, 'project_name', p.public_name,
            'due', deadline, 'overdue', deadline < today, 'context', context
          ));
        end if;
      end loop;
    end loop;
  end loop;

  projects := coalesce(to_jsonb(projects_arr), '[]'::jsonb);
  tasks := coalesce(to_jsonb(tasks_arr), '[]'::jsonb);

  select tasks || coalesce(jsonb_agg(t), '[]') into tasks from hub.workspace_content_tasks(bud, brand) t;

  if can_knowledge then
    for r in
      select g.*, gp.public_project_id, gp.public_name
      from hub.content_gap_rows() g
      join hub.content_project_rows('projects') gp on gp.rem_project_id = g.project_id
      where g.gap_code = 'NO_ANSWER' and g.state <> 'resolved' and (g.assignee is null or g.assignee = actor)
        and gp.deleted_at is null and (unr_projects or hub.content_scope_allowed('project', gp.public_project_id, 'view'))
        and (g.id = selected_gap or hub.workspace_scope_matches('project', gp.public_project_id, array[gp.rem_project_id], bud, brand))
    loop
      item := jsonb_build_object(
        'id', 'gap:' || r.id, 'category', 'unanswered', 'kind', 'gap', 'item_id', r.id,
        'label', r.public_name, 'project', r.public_project_id,
        'question_text_available', false,
        'context', hub.workspace_context('project', r.public_project_id) || jsonb_strip_nulls(jsonb_build_object('tab', 'faq', 'gap', r.id, 'question', r.question_key)),
        'occurrences', r.occurrences, 'last_seen', r.last_seen
      );
      if r.id = selected_gap then selected := item; end if;
      if hub.workspace_scope_matches('project', r.public_project_id, array[r.project_id], bud, brand) then
        tasks := tasks || jsonb_build_array(item);
      end if;
    end loop;
  end if;

  for r in
    select b.* from hub.content_brand_rows('brands') b
    where b.deleted_at is null and (unr_brands or hub.content_scope_allowed('brand', b.public_brand_id, 'view'))
      and (brand is null or b.public_brand_id = brand)
      and (bud is null or exists (select 1 from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = b.public_brand_id))
    order by b.public_brand_id
  loop
    readiness := hub.workspace_brand_readiness(r.public_brand_id);
    brand_groups := brand_groups || jsonb_build_array(jsonb_build_object(
      'ref', r.public_brand_id, 'name', r.public_name, 'readiness', readiness,
      'required_missing', readiness->'required_missing',
      'projects', (select count(*) from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = r.public_brand_id),
      'project_required_missing', (select coalesce(sum((x#>>'{readiness,required_missing}')::integer), 0) from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = r.public_brand_id)
    ));
  end loop;

  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'code', code, 'name', name, 'projects', n, 'required_missing', missing) order by id), '[]') into bud_groups
  from (
    select x#>>'{bud,id}' id, x#>>'{bud,code}' code, x#>>'{bud,name}' name, count(*) n, sum((x#>>'{readiness,required_missing}')::integer) missing
    from jsonb_array_elements(projects) x where x->'bud' <> 'null'::jsonb
    group by x#>>'{bud,id}', x#>>'{bud,code}', x#>>'{bud,name}'
  ) grouped;

  select jsonb_build_object(
    'all', count(*),
    'returned', count(*) filter (where x->>'category' = 'returned'),
    'approval', count(*) filter (where x->>'category' = 'approval'),
    'publish', count(*) filter (where x->>'category' = 'publish'),
    'expiring', count(*) filter (where x->>'category' = 'expiring'),
    'review_due', count(*) filter (where x->>'category' = 'review_due'),
    'fact_missing', count(*) filter (where x->>'category' = 'fact_missing'),
    'unanswered', count(*) filter (where x->>'category' = 'unanswered')
  ) into task_counts
  from jsonb_array_elements(tasks) x;

  total := jsonb_array_length(projects);
  select coalesce(jsonb_agg(value), '[]') into projects
  from (select value from jsonb_array_elements(projects) with ordinality order by ordinality offset page_offset limit page_size) bounded;

  select count(*) into task_total from jsonb_array_elements(tasks) x where task_kind is null or x->>'category' = task_kind;
  select coalesce(jsonb_agg(value), '[]') into tasks
  from (
    select value from jsonb_array_elements(tasks)
    where task_kind is null or value->>'category' = task_kind
    order by case value->>'category' when 'returned' then 0 when 'approval' then 1 when 'publish' then 2 else 3 end, value->>'due', value->>'id'
    offset page_offset limit page_size
  ) bounded;

  return jsonb_build_object(
    'projects', projects,
    'project_total', total,
    'tasks', tasks,
    'task_total', task_total,
    'task_counts', task_counts,
    'scope_summary', jsonb_build_object(
      'unrestricted_projects', unr_projects,
      'visible_projects', total,
      'missing_projects', missing_projects
    ),
    'selected_gap', selected,
    'brands', brand_groups,
    'buds', bud_groups,
    'offset', page_offset,
    'limit', page_size,
    'as_of', current_timestamp
  );
end $function$;

commit;
