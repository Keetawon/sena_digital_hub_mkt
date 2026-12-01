-- Sub-500ms workspace_home optimization:
-- 1. Set-based translation/form/dw lookup in hub.project_content_readiness_set (removes ~3,000 PL/pgSQL calls).
-- 2. Rule-gated binding scans in hub.project_media_required_missing_set.
-- 3. Single-pass expiry/review_due emission + lazy published_set in hub.workspace_content_tasks.
-- 4. Eliminate duplicate page_refs readiness computation in hub.workspace_home.
begin;

create or replace function hub.project_content_readiness_set(public_ids text[])
returns table(ref text, readiness jsonb)
language plpgsql volatile security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  today date := (current_timestamp at time zone 'Asia/Bangkok')::date;
begin
  if coalesce(cardinality(public_ids), 0) = 0 then return; end if;
  perform hub.require_permission('projects', 'view');
  perform hub.content_scope_lock();
  return query
  with visible as materialized (
    select hub.content_unrestricted('projects', 'view') as unr
  ), raw_proj as materialized (
    select p.*
    from hub.projects p
    where p.public_project_id = any(public_ids) and p.deleted_at is null
      and ((select v.unr from visible v) or hub.content_scope_allowed('project', p.public_project_id, 'view'))
  ), forms as materialized (
    select ct.project_id,
      case when count(*) = count(ct.product_form) and count(distinct ct.product_form) = 1 then min(ct.product_form) end as form
    from hub.commercial_types ct
    join raw_proj rp on rp.id = ct.project_id
    where ct.deleted_at is null
    group by ct.project_id
  ), proj as materialized (
    select p.*, p.public_project_id as public_id, to_jsonb(p) as p_json, fm.form
    from raw_proj p
    left join forms fm on fm.project_id = p.id
  ), facts as materialized (
    select pr.id as project_id,
      max(f.value_number) filter (where f.fact_key = 'project.unit_total') as units,
      max(f.value_number) filter (where f.fact_key = 'project.parking_regular') as regular,
      max(f.value_number) filter (where f.fact_key = 'project.parking_tandem') as tandem
    from proj pr
    join hub.project_facts f on f.project_id = pr.id and f.grain = 'project'
      and f.fact_key in ('project.unit_total', 'project.parking_regular', 'project.parking_tandem')
    group by pr.id
  ), buildings as materialized (
    select pr.id as project_id, nullif(count(*), 0) as n,
      case when count(*) filter (where b.floors_above is null) = 0 then max(b.floors_above) end as floors
    from proj pr join hub.project_buildings b on b.project_id = pr.id
    group by pr.id
  ), rem as materialized (
    select pr.id as project_id,
      coalesce(d.source_record->>'project_status_detail', d.source_record->>'project_status_code') as project_status,
      d.source_record->>'rem_project_group_id' as group_id
    from proj pr
    left join staging.dw_projects d on d.rem_project_id = pr.rem_project_id
  ), phase_groups as materialized (
    select d.source_record->>'rem_project_group_id' as group_id, count(*) as n
    from staging.dw_projects d
    where d.source_record->>'rem_project_group_id' in (select distinct r.group_id from rem r where nullif(r.group_id, '') is not null)
    group by 1
  ), inputs as materialized (
    select pr.*, r.project_status,
      jsonb_build_object('phase_count', ph.n, 'building_count', b.n, 'floors_max', b.floors,
        'parking_pct_regular', round(f.regular / nullif(f.units, 0) * 100, 2),
        'parking_pct_total', round((f.regular + f.tandem) / nullif(f.units, 0) * 100, 2)) as computed
    from proj pr
    left join facts f on f.project_id = pr.id
    left join buildings b on b.project_id = pr.id
    left join rem r on r.project_id = pr.id
    left join phase_groups ph on ph.group_id = r.group_id
  ), reviewed_tr as materialized (
    select t.owner_type, t.owner_key, t.field_key, t.th_sha256, t.reviewed_en
    from hub.content_translations t
    where t.translation_state = 'reviewed' and t.en_from_th_version = t.th_version
      and t.owner_type in ('project', 'section', 'selling_point', 'building')
  ), active_sections as materialized (
    select s.scope_id as public_id, s.section_key, s.id, v.body
    from hub.content_sections s
    join lateral (select x.body from hub.content_section_versions x where x.section_id = s.id order by x.version_no desc limit 1) v on true
    join proj pr on pr.public_project_id = s.scope_id
    where s.scope_type = 'project' and s.state <> 'WITHDRAWN'
  ), active_facts as materialized (
    select f.project_id, f.fact_key, f.as_of, f.valid_to
    from hub.project_facts f join proj pr on pr.id = f.project_id
    where f.grain = 'project'
  ), current_points as materialized (
    select cp.* from (
      select distinct on (p.project_id, p.point_key) p.* from hub.project_selling_points p
      join proj pr on pr.id = p.project_id
      order by p.project_id, p.point_key, p.revision desc
    ) cp where cp.state <> 'WITHDRAWN'
  ), part1 as (
    select i.public_id,
      row_number() over (partition by i.public_id order by fc.entity, fc.section, fc.sort, fc.field_key) as ord,
      jsonb_build_object(
        'field_key', fc.field_key,
        'label', fc.label,
        'required', (
          coalesce(fc.required_for->>i.form, fc.required_for->>'all', 'optional') = 'required'
          or (i.form is null and exists (select 1 from jsonb_each_text(fc.required_for) e where e.value = 'required'))
        ),
        'complete', coalesce(
          case
            when fc.entity = 'section' then
              sec.id is not null
              and btrim(coalesce(sec.body->>'th', '')) <> ''
              and btrim(coalesce(sec.body->>'en', '')) <> ''
              and exists (
                select 1 from reviewed_tr tr
                where tr.owner_type = 'section' and tr.owner_key = sec.id::text and tr.field_key = fc.field_key
                  and tr.reviewed_en = sec.body->>'en'
                  and tr.th_sha256 = encode(sha256(convert_to(sec.body->>'th', 'UTF8')), 'hex')
              )
            when fc.section = 'facts' then
              case
                when fc.source_policy = 'computed' then
                  i.computed->split_part(fc.field_key, '.', 2) is not null and i.computed->split_part(fc.field_key, '.', 2) <> 'null'::jsonb
                when fc.source_policy = 'rem' then
                  nullif(i.project_status, '') is not null
                else
                  af.fact_key is not null and af.as_of is not null
                  and (af.valid_to is null or af.valid_to >= today)
                  and (fc.review_every_days is null or af.as_of + fc.review_every_days >= today)
              end
            else
              case
                when 'en' = any(fc.locales_required) then
                  btrim(coalesce((i.p_json->split_part(fc.field_key, '.', 2))->>'th', '')) <> ''
                  and btrim(coalesce((i.p_json->split_part(fc.field_key, '.', 2))->>'en', '')) <> ''
                  and exists (
                    select 1 from reviewed_tr tr
                    where tr.owner_type = 'project' and tr.owner_key = i.id::text and tr.field_key = fc.field_key
                      and tr.reviewed_en = (i.p_json->split_part(fc.field_key, '.', 2))->>'en'
                      and tr.th_sha256 = encode(sha256(convert_to((i.p_json->split_part(fc.field_key, '.', 2))->>'th', 'UTF8')), 'hex')
                  )
                else
                  btrim(coalesce((i.p_json->split_part(fc.field_key, '.', 2))->>'th', '')) <> ''
              end
          end,
          false
        ),
        'owner_role', fc.owner_role,
        'review_every_days', fc.review_every_days,
        'surfaces', fc.surfaces
      ) as item
    from inputs i
    cross join hub.field_catalog fc
    left join active_sections sec on fc.entity = 'section' and sec.public_id = i.public_id and sec.section_key = fc.field_key
    left join active_facts af on fc.entity = 'project' and fc.section = 'facts' and af.project_id = i.id and af.fact_key = fc.field_key
    where fc.status = 'active' and fc.entity in ('project', 'section')
      and fc.field_key not like 'section.corporate_%' and fc.field_key not like 'section.business_%'
      and not starts_with(fc.field_key, 'section.brand_') and not starts_with(fc.field_key, 'section.group_')
  ), part2 as (
    select i.public_id, 100000 as ord,
      jsonb_build_object(
        'field_key', 'selling_point.count',
        'label', '{"th":"จุดขาย 3–6 ข้อ"}'::jsonb,
        'required', true,
        'complete', (select count(*) from current_points cp where cp.project_id = i.id) between 3 and 6
      ) as item
    from inputs i
  ), part3 as (
    select i.public_id,
      200000 + row_number() over (partition by i.public_id order by cp.point_key, fc.field_key) as ord,
      jsonb_build_object(
        'field_key', fc.field_key,
        'point_key', cp.point_key,
        'label', fc.label,
        'required', coalesce(fc.required_for->>'all', 'optional') = 'required',
        'complete', (
          btrim(coalesce((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'th', '')) <> ''
          and btrim(coalesce((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'en', '')) <> ''
          and exists (
            select 1 from reviewed_tr tr
            where tr.owner_type = 'selling_point' and tr.owner_key = cp.point_key::text and tr.field_key = fc.field_key
              and tr.reviewed_en = (to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'en'
              and tr.th_sha256 = encode(sha256(convert_to((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'th', 'UTF8')), 'hex')
          )
        )
      ) as item
    from inputs i
    join current_points cp on cp.project_id = i.id
    cross join hub.field_catalog fc
    where fc.entity = 'selling_point' and fc.status = 'active' and 'en' = any(fc.locales_required)
  ), part4 as (
    select i.public_id,
      300000 + row_number() over (partition by i.public_id order by b.building_key) as ord,
      jsonb_build_object(
        'field_key', fc.field_key,
        'building_key', b.building_key,
        'label', jsonb_build_object('th', coalesce(b.name->>'th', 'อาคาร') || ' · ชื่อและภาษาอังกฤษ'),
        'required', fc.required_for->>'all' = 'required',
        'complete', (
          btrim(coalesce(b.name->>'th', '')) <> ''
          and btrim(coalesce(b.name->>'en', '')) <> ''
          and exists (
            select 1 from reviewed_tr tr
            where tr.owner_type = 'building' and tr.owner_key = i.id::text || ':' || b.building_key and tr.field_key = fc.field_key
              and tr.reviewed_en = b.name->>'en'
              and tr.th_sha256 = encode(sha256(convert_to(b.name->>'th', 'UTF8')), 'hex')
          )
        )
      ) as item
    from inputs i
    join hub.project_buildings b on b.project_id = i.id
    cross join hub.field_catalog fc
    where fc.field_key = 'building.name' and fc.status = 'active'
  ), all_parts as (
    select public_id, ord, item from part1
    union all select public_id, ord, item from part2
    union all select public_id, ord, item from part3
    union all select public_id, ord, item from part4
  ), aggregated as (
    select ap.public_id, coalesce(jsonb_agg(ap.item order by ap.ord), '[]'::jsonb) as items
    from all_parts ap group by ap.public_id
  )
  select i.public_id::text,
    jsonb_build_object(
      'items', a.items,
      'ready', not exists (select 1 from jsonb_array_elements(a.items) x where (x->>'required')::boolean and not (x->>'complete')::boolean),
      'required_missing', (select count(*) from jsonb_array_elements(a.items) x where (x->>'required')::boolean and not (x->>'complete')::boolean),
      'recommended_complete', (select count(*) from jsonb_array_elements(a.items) x where not (x->>'required')::boolean and (x->>'complete')::boolean),
      'mode', 'PRIVATE_DRAFT',
      'published', false,
      'product_form', i.form
    )
  from inputs i left join aggregated a on a.public_id = i.public_id;
end $function$;

create or replace function hub.project_media_required_missing_set(public_ids text[])
returns table(ref text, required_missing integer)
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
begin
  if coalesce(cardinality(public_ids), 0) = 0 then return; end if;
  perform hub.require_permission('projects', 'view');
  return query
  with rules as materialized (
    select r.* from hub.media_requirements r where r.status = 'active' and r.blocks_publish
  ), rule_flags as materialized (
    select
      bool_or(r.per in ('project', 'under_construction')) as need_project,
      bool_or(r.per = 'facility_present') as need_facility,
      bool_or(r.per in ('commercial_type', 'type_storey')) as need_commercial,
      bool_or(r.per = 'building_floor') as need_building,
      bool_or(r.per = 'active_promotion') as need_promotion,
      bool_or(coalesce(cardinality(r.tags), 0) > 0) as need_tags
    from rules r
  ), proj as materialized (
    select p.id, p.public_project_id, p.rem_project_id from hub.projects p
    where p.public_project_id = any(public_ids) and p.deleted_at is null
  ), promo_scope as materialized (
    select l.id as link_id, l.project_id as link_project_id, l.asset_id, l.target_type, l.target_key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag, s.id as target_id
    from (select a.* from hub.asset_links a where a.target_type = 'promotion' and a.deleted_at is null) l
    cross join lateral hub.promotion_target_projects(l.target_key::uuid) s
    where (select rf.need_promotion from rule_flags rf)
      and hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
  ), contexts as materialized (
    select pj.id as project_id, 'project'::text as per, 'project'::text as kind, pj.id::text as key, null::integer as floor
    from proj pj where exists (select 1 from rules r where r.per = 'project')
    union all
    select pj.id, 'facility_present', 'facility', f.facility_code, null
    from proj pj join hub.project_facilities f on f.project_id = pj.id and f.status = 'present'
    where (select rf.need_facility from rule_flags rf)
    union all
    select pj.id, 'commercial_type', 'commercial_type', t.id::text, null
    from proj pj join hub.commercial_types t on t.project_id = pj.id and t.deleted_at is null
    where exists (select 1 from rules r where r.per = 'commercial_type')
    union all
    select pj.id, 'type_storey', 'commercial_type', t.id::text, f
    from proj pj join hub.commercial_types t on t.project_id = pj.id and t.deleted_at is null and t.product_form in ('house', 'townhome')
    cross join lateral generate_series(1, case when t.storeys is not null then least(t.storeys, 200) end) f
    where exists (select 1 from rules r where r.per = 'type_storey')
    union all
    select pj.id, 'building_floor', 'building_floor', b.building_key, f
    from proj pj join hub.project_buildings b on b.project_id = pj.id
    cross join lateral generate_series(1, case when b.floors_above is not null then least(b.floors_above, 200) end) f
    where (select rf.need_building from rule_flags rf) and not f = any(b.skip_floors)
    union all
    select pj.id, 'active_promotion', 'promotion', promo.id::text, null
    from proj pj
    join hub.public_promotions promo on promo.starts_at <= now() and promo.ends_at > now()
      and exists (select 1 from hub.promotion_target_projects(promo.id) scope where scope.id = pj.id)
    where (select rf.need_promotion from rule_flags rf) and hub.can('promotions', 'view')
    union all
    select pj.id, 'under_construction', 'project', pj.id::text, null
    from proj pj
    where exists (select 1 from rules r where r.per = 'under_construction')
      and exists (select 1 from staging.dw_projects s where s.rem_project_id = pj.rem_project_id
        and lower(s.source_record->>'project_status_detail') in ('under_construction', 'construction', 'กำลังก่อสร้าง', 'อยู่ระหว่างก่อสร้าง'))
  ), raw_bindings as (
    select pj.id as project_id, l.asset_id, l.target_type as kind, l.target_key as key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag
    from proj pj join hub.asset_links l on l.project_id = pj.id and l.deleted_at is null
    cross join rule_flags rf
    where (
        (l.target_type = 'project' and rf.need_project)
        or (l.target_type = 'facility' and rf.need_facility)
        or (l.target_type = 'commercial_type' and rf.need_commercial)
        or (l.target_type = 'building_floor' and rf.need_building)
        or (l.target_type = 'promotion' and rf.need_promotion and hub.media_target(pj.id, l.target_type, l.target_key, 'view'))
      )
    union all
    select pj.id, ps.asset_id, ps.target_type, ps.target_key, ps.usage, ps.floor_from, ps.floor_to, ps.effective_from, ps.effective_to, ps.room_tag
    from proj pj join promo_scope ps on ps.target_id = pj.id and ps.link_project_id <> pj.id
    where (select rf.need_promotion from rule_flags rf)
    union all
    select pj.id, ea.asset_id, 'project', pj.id::text, ea.asset_role, null, null, ea.effective_from, ea.effective_to, null
    from proj pj join hub.entity_assets ea on ea.project_id = pj.id and ea.model_id is null and ea.deleted_at is null
    where (select rf.need_project from rule_flags rf)
      and (ea.asset_role not in ('hero', 'thumbnail') or ea.is_primary)
    union all
    select pj.id, ca.asset_id, 'commercial_type', ca.commercial_type_id::text,
      case ca.asset_role when 'floor_plan' then 'unit_plan' when 'model_image' then 'interior' else ca.asset_role end,
      ca.floor_number, ca.floor_number, null, null, ca.room_tag
    from proj pj join hub.commercial_type_assets ca on ca.project_id = pj.id and ca.deleted_at is null
    where (select rf.need_commercial from rule_flags rf)
  ), bound_assets as materialized (
    select b.project_id, b.asset_id, b.kind, b.key, b.usage, b.floor_from, b.floor_to, b.room_tag, a.media_category, a.taken_at,
      case when (select rf.need_tags from rule_flags rf)
        then coalesce((select array_agg(mt.tag_code) from hub.asset_media_tags mt where mt.asset_id = a.id), '{}'::text[])
        else '{}'::text[] end as asset_tags
    from raw_bindings b join hub.assets a on a.id = b.asset_id
    where a.deleted_at is null and a.media_category is distinct from 'legal_document' and a.rights_status = 'approved'
      and (a.effective_from is null or a.effective_from <= now()) and (a.effective_to is null or a.effective_to > now())
      and (b.effective_from is null or b.effective_from <= now()) and (b.effective_to is null or b.effective_to > now())
  ), unmet as (
    select c.project_id, r.min_count, count(distinct b.asset_id) as n
    from contexts c join rules r on r.per = c.per
    left join bound_assets b on b.project_id = c.project_id and b.kind = c.kind and b.key = c.key
      and (r.media_category is null or b.media_category = r.media_category or b.media_category is null and b.usage = r.media_category)
      and (r.usage is null or b.usage = r.usage)
      and (c.floor is null or c.floor between b.floor_from and coalesce(b.floor_to, b.floor_from))
      and (r.max_age_days is null or b.taken_at between current_date - r.max_age_days and current_date)
      and not exists (select 1 from unnest(r.tags) t(code) where t.code is distinct from b.room_tag and not (t.code = any(b.asset_tags)))
    group by c.project_id, r.rule_key, c.kind, c.key, r.min_count
  )
  select pj.public_project_id, coalesce(sum(case when u.n < u.min_count then 1 else 0 end), 0)::integer
  from proj pj left join unmet u on u.project_id = pj.id
  group by pj.public_project_id;
end $function$;

create or replace function hub.workspace_content_tasks(bud text default null::text, brand text default null::text)
returns setof jsonb
language plpgsql
stable security definer
set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  actor text := hub.workspace_require()::text;
  today date := (current_timestamp at time zone 'Asia/Bangkok')::date;
  can_publish_web boolean := hub.can_special('knowledge', 'knowledge.publish_web');
  can_approve_content boolean := hub.can('projects', 'approve') or hub.can('brands', 'approve') or hub.can('knowledge', 'approve');
  can_review_tab boolean := null;
  filtered boolean := bud is not null or brand is not null;
  native_all jsonb;
  native_map jsonb := '{}'::jsonb;
  review_keys jsonb := '{}'::jsonb;
  published_loaded boolean := false;
  published_set jsonb := '{}'::jsonb;
  published_version_ids jsonb := '{}'::jsonb;
  r jsonb;
  source jsonb;
  version jsonb;
  identity jsonb;
  kind text;
  state text;
  context jsonb;
  scope_type text;
  scope_id text;
  category text;
  base jsonb;
  dependency jsonb;
  native jsonb;
  can_review boolean;
  drift boolean;
  phases text[];
  table_name text;
  dependency_identity jsonb;
  authors jsonb;
  native_state text;
  native_version jsonb;
  old_values jsonb;
  new_values jsonb;
  light_identity jsonb;
  dep_key text;
  expiry date;
  review_date date;
  has_review_rows boolean;
begin
  select coalesce(jsonb_agg(n), '[]'::jsonb) into native_all from hub.workspace_native_rows() n;

  -- Emit expiring and review_due tasks directly from the already-loaded native_all
  -- (replaces calling hub.publication_expiry_tasks which rescanned workspace_native_rows
  -- and computed workspace_native_publishable on every non-expiring row).
  for r in
    select n from jsonb_array_elements(native_all) n
    where coalesce((n->>'expires_on')::date, ((n->>'expires_at')::timestamptz at time zone 'Asia/Bangkok')::date) <= today + 30
       or (n->>'review_due')::date <= today + 30
  loop
    if filtered then
      if not hub.workspace_scope_matches_tab(r->>'scope_type', r->>'scope_id',
        array(select jsonb_array_elements_text(r->'phases')), bud, brand, r->>'source_tab') then
        continue;
      end if;
    end if;
    base := jsonb_build_object(
      'kind', r->'kind', 'item_id', r->'item_id', 'version_id', r->'version_id', 'version_no', r->'version_no',
      'source_tab', r->'source_tab', 'scope_type', r->'scope_type', 'scope_id', r->'scope_id',
      'label', r->'label', 'state', r->'state',
      'context', r->'context' || jsonb_strip_nulls(jsonb_build_object('version', r->'version_id', 'revision', r->'version_no')),
      'decision_reason', coalesce(r#>'{version,decision_reason}', r#>'{version,return_reason}',
        (select to_jsonb(a.reason) from audit.change_log a where r->>'state' = 'RETURNED' and a.table_name = 'hub.' || (r->>'table_name')
         and a.after_row @> (r->'identity') and upper(a.after_row->>'state') = 'RETURNED' order by a.id desc limit 1))
    );
    expiry := coalesce((r->>'expires_on')::date, ((r->>'expires_at')::timestamptz at time zone 'Asia/Bangkok')::date);
    review_date := (r->>'review_due')::date;
    if expiry <= today + 30 then
      return next base || jsonb_build_object(
        'id', 'expiring:' || (r->>'kind') || ':' || (r->>'item_id') || ':' || coalesce(r->>'version_id', r->>'version_no', r->>'expires_at', 'current'),
        'category', 'expiring', 'due', expiry, 'overdue', expiry < today);
    end if;
    if review_date <= today + 30 then
      return next base || jsonb_build_object(
        'id', 'review_due:' || (r->>'kind') || ':' || (r->>'item_id') || ':' || coalesce(r->>'version_id', r->>'version_no', r->>'expires_at', 'current'),
        'category', 'review_due', 'due', review_date, 'overdue', review_date < today);
    end if;
  end loop;

  select coalesce(jsonb_object_agg(
    (case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end) || ':' || coalesce(n->>'item_id', ''),
    n || jsonb_build_object('kind', case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end)
  ), '{}'::jsonb) into native_map
  from jsonb_array_elements(native_all) n;

  select coalesce(jsonb_object_agg(k, true), '{}'::jsonb), count(*) > 0
  into review_keys, has_review_rows
  from (
    select distinct cv.kind || ':' || coalesce(cv.identity->>'id', cv.identity->>'question_key', '') as k
    from hub.content_review_versions cv
  ) rk;

  can_review_tab := can_approve_content or hub.can('promotions', 'approve');

  for r in
    select n || jsonb_build_object('kind', case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end,
        '_source', case when n->>'kind' = 'disclosure' then to_jsonb(d) end)
    from jsonb_array_elements(native_all) n
    left join hub.project_disclosures d on d.id = case when n->>'kind' = 'disclosure' then (n->>'item_id')::uuid end
    where n->>'kind' in ('section', 'faq', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'construction_progress', 'article', 'question', 'promotion')
      and (n->>'kind' = 'promotion'
        or n->>'state' not in ('DRAFT', 'PUBLISHED')
        or (has_review_rows and review_keys ? ((case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end) || ':' || coalesce(n->>'item_id', ''))))
    union all
    select jsonb_build_object('kind', v.kind, 'identity', v.identity, 'version', to_jsonb(v))
    from (select distinct on (cv.kind, cv.identity) cv.* from hub.content_review_versions cv order by cv.kind, cv.identity, cv.version_no desc) v
    where has_review_rows
      and v.state <> 'DRAFT'
      and not (native_map ? (v.kind || ':' || coalesce(v.identity->>'id', v.identity->>'question_key', '')))
    union all
    select jsonb_build_object('kind', 'selling_point', 'identity', hub.content_workflow_identity('selling_point', to_jsonb(p)), 'version', to_jsonb(p))
    from (select distinct on (project_id, point_key) * from hub.project_selling_points order by project_id, point_key, revision desc) p
    where p.state not in ('DRAFT', 'WITHDRAWN')
  loop
    begin
      kind := r->>'kind'; native := null;
      identity := case when r ? 'item_id' then case kind when 'question' then jsonb_build_object('question_key', r->>'item_id') else jsonb_build_object('id', r->>'item_id') end else r->'identity' end;

      -- Lazily load published dependency sets ONLY when a candidate actually needs publication checking.
      if can_publish_web and not published_loaded and (
        upper(coalesce(r->>'state', r#>>'{version,state}', '')) = 'APPROVED'
      ) then
        with all_deps as materialized (
          select d from hub.web_pages p join hub.entity_versions v on v.id = p.published_version_id cross join lateral hub.web_dependencies(v.payload) d
          union all select d from hub.projects p join hub.entity_versions v on v.id = p.published_version_id
            cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
          union all select d from hub.brands b join hub.brand_versions v on v.id = b.published_version_id
            cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
          union all select d from hub.public_promotions p join hub.promotion_versions v on v.id = p.published_version_id
            cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
        )
        select
          coalesce((select jsonb_object_agg(k, true) from (
            select distinct coalesce(d->>'table', '') || '|' || coalesce((d->'identity')::text, '') || '|' || coalesce(d#>>'{approval,version_id}', '') || '|' || coalesce(d->>'hash', '') as k
            from all_deps
          ) keys), '{}'::jsonb),
          coalesce((select jsonb_object_agg(vid, true) from (
            select distinct d#>>'{approval,version_id}' as vid from all_deps where d#>>'{approval,version_id}' is not null
          ) vids), '{}'::jsonb)
        into published_set, published_version_ids;
        published_loaded := true;
      end if;

      if kind <> 'promotion' then
        if r ? 'context' then
          native_state := upper(coalesce(r->>'state', ''));
          native_version := r->'version';
          if kind = 'question' then
            if coalesce(r#>>'{version,review_state}', '') not in ('IN_REVIEW', 'RETURNED') then continue; end if;
          elsif native_state not in ('RETURNED', 'IN_REVIEW', 'APPROVED') then
            continue;
          elsif native_state = 'APPROVED' then
            old_values := coalesce(nullif(native_version#>'{payload,_staged_values}', 'null'), nullif(native_version->'staged_evidence', 'null'), '{}') - '_disclosure_sources';
            if kind = 'disclosure' then
              new_values := coalesce(hub.content_workflow_staged_values('disclosure', coalesce(r->'_source', '{}'::jsonb)
                || jsonb_build_object('_disclosure_sources', native_version#>'{staged_evidence,_disclosure_sources}')) - '_disclosure_sources', '{}'::jsonb);
            else
              new_values := '{}'::jsonb;
            end if;
            drift := native_version->>'staged_invalidated_at' is not null or old_values is distinct from new_values;
            if not drift and (not can_publish_web
              or published_version_ids ? coalesce(r->>'version_id', '')
              or not (coalesce((r->>'ready')::boolean, false) and coalesce((r->>'current_material')::boolean, false))) then
              continue;
            end if;
          end if;
        elsif kind = 'selling_point' and upper(coalesce(r#>>'{version,state}', '')) = 'APPROVED' then
          if not can_publish_web then continue; end if;
          light_identity := r->'identity' || jsonb_build_object('revision', r->'version'->'revision');
          begin
            if published_set ? ('project_selling_points|' || light_identity::text || '||'
              || coalesce(hub.web_hash(hub.web_source_content(hub.web_source('project_selling_points', light_identity))), '')) then
              continue;
            end if;
          exception when insufficient_privilege or no_data_found then null;
          end;
        elsif upper(coalesce(r#>>'{version,state}', '')) = 'APPROVED'
          and (not can_approve_content or (
            r#>>'{version,staged_invalidated_at}' is null
            and kind not in ('project', 'brand', 'disclosure', 'fact', 'building')
            and coalesce(nullif(r#>'{version,payload,_staged_values}', 'null'::jsonb), '{}'::jsonb) - '_disclosure_sources' = '{}'::jsonb
          ))
          and (not can_publish_web
            or r#>>'{version,approved_by}' = actor
            or actor::uuid = any(coalesce(array(select (x)::uuid from jsonb_array_elements_text(coalesce(r#>'{version,editors}', '[]'::jsonb)) x), '{}'::uuid[]))
            or r#>>'{version,payload,ai_exposure}' = 'internal'
            or published_version_ids ? coalesce(r#>>'{version,id}', '')) then
          continue;
        end if;
      end if;

      source := hub.content_workflow_source(kind, identity, 'view');
      version := hub.content_workflow_version(kind, identity, source);
      if version is null and r->>'state' = 'RETURNED' then version := r->'version'; end if;
      if version is null then continue; end if;
      state := upper(coalesce(
        case when kind = 'question' then source->>'review_state' end,
        version->>'state',
        case when kind = 'question' and source->>'status' = 'approved' then 'APPROVED' end,
        'DRAFT'
      ));
      if version ? 'source_hash' and hub.content_workflow_payload(kind, version->'payload') - '_staged_values'
         is distinct from hub.content_workflow_payload(kind, source) - '_staged_values' then
        continue;
      end if;
      if upper(coalesce(source->>'state', source->>'status', '')) in ('WITHDRAWN', 'RETIRED') then continue; end if;
      if r ? 'context' then
        native := r;
      elsif kind in ('section', 'faq', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme',
                     'construction_progress', 'article', 'question', 'glossary', 'asset', 'solar', 'promotion') then
        native := native_map->(kind || ':' || coalesce(source->>'id', source->>'term_key', source->>'question_key', ''));
      end if;
      if state = 'DRAFT' and not (kind = 'promotion' and native->>'state' = 'IN_REVIEW') then continue; end if;
      context := coalesce(native->'context', hub.publication_task_context(kind, source));
      if context is null then continue; end if;
      scope_type := coalesce(native->>'scope_type', context->>'scope_type');
      scope_id := coalesce(native->>'scope_id', context->>'scope_id');
      if filtered then
        phases := array(select jsonb_array_elements_text(coalesce(native->'phases', '[]')));
        if not hub.workspace_scope_matches_tab(scope_type, scope_id, phases, bud, brand, source->>'_tab') then continue; end if;
      end if;
      drift := version->>'staged_invalidated_at' is not null or (
        (coalesce(nullif(version#>'{payload,_staged_values}', 'null'), nullif(version->'staged_evidence', 'null'), '{}') - '_disclosure_sources')
        is distinct from ((case when kind = 'disclosure' then hub.content_workflow_staged_values(kind, source || jsonb_build_object('_disclosure_sources', version#>'{staged_evidence,_disclosure_sources}')) else coalesce(source->'_staged_values', '{}') end) - '_disclosure_sources')
      );
      can_review := false;
      if can_review_tab and (state = 'IN_REVIEW' or (state = 'APPROVED' and drift) or kind = 'promotion') then
        begin
          perform hub.content_workflow_source(kind, identity, 'approve');
          can_review := true;
        exception when insufficient_privilege or no_data_found then can_review := false;
        end;
      end if;
      authors := '[]'::jsonb;
      if state = 'RETURNED' or kind = 'promotion' then
        authors := case when kind = 'selling_point' then to_jsonb(hub.content_workflow_authors(kind, identity, source)) else coalesce(version->'editors', to_jsonb(hub.content_workflow_authors(kind, identity, source))) end;
      end if;
      if kind = 'promotion' then
        authors := coalesce(source->'editors', '[]') || coalesce(native->'reviewers', '[]');
        can_review := can_review and not (authors ? actor);
        if state = 'DRAFT' and native->>'state' = 'IN_REVIEW' then state := 'IN_REVIEW'; end if;
      end if;
      category := case
        when state = 'RETURNED' and authors ? actor then 'returned'
        when can_review and (state = 'IN_REVIEW' or state = 'APPROVED' and drift) then 'approval'
      end;
      if category is null and state = 'APPROVED' and not drift and can_publish_web then
        if not published_loaded then
          with all_deps as materialized (
            select d from hub.web_pages p join hub.entity_versions v on v.id = p.published_version_id cross join lateral hub.web_dependencies(v.payload) d
            union all select d from hub.projects p join hub.entity_versions v on v.id = p.published_version_id
              cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
            union all select d from hub.brands b join hub.brand_versions v on v.id = b.published_version_id
              cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
            union all select d from hub.public_promotions p join hub.promotion_versions v on v.id = p.published_version_id
              cross join lateral jsonb_array_elements(coalesce(v.review_evidence->'dependencies', '[]')) d
          )
          select
            coalesce((select jsonb_object_agg(k, true) from (
              select distinct coalesce(d->>'table', '') || '|' || coalesce((d->'identity')::text, '') || '|' || coalesce(d#>>'{approval,version_id}', '') || '|' || coalesce(d->>'hash', '') as k
              from all_deps
            ) keys), '{}'::jsonb),
            coalesce((select jsonb_object_agg(vid, true) from (
              select distinct d#>>'{approval,version_id}' as vid from all_deps where d#>>'{approval,version_id}' is not null
            ) vids), '{}'::jsonb)
          into published_set, published_version_ids;
          published_loaded := true;
        end if;
        begin
          perform hub.publication_actor();
          if kind = 'promotion' then
            perform hub.publication_promotion_check((source->>'id')::uuid, (source->>'draft_revision')::integer, hub.promotion_payload((source->>'id')::uuid));
            if not exists (
              select 1 from hub.public_promotions p join hub.promotion_versions v on v.id = p.published_version_id
              where p.id = (source->>'id')::uuid and v.draft_revision = (source->>'draft_revision')::integer
            ) then category := 'publish'; end if;
          else
            table_name := case kind
              when 'faq' then 'faq_versions' when 'section' then 'content_section_versions' when 'article' then 'article_versions'
              when 'unit_type' then 'commercial_type_versions' when 'price' then 'project_price_versions'
              when 'disclosure' then 'project_commercial_versions' when 'sales_term' then 'project_commercial_versions'
              when 'programme' then 'project_commercial_versions' when 'progress' then 'project_commercial_versions'
              else hub.content_workflow_table(kind)
            end;
            dependency_identity := case
              when table_name in ('faq_versions', 'content_section_versions', 'article_versions', 'commercial_type_versions', 'project_price_versions', 'project_commercial_versions') then jsonb_build_object('id', version->>'id')
              when kind = 'selling_point' then identity || jsonb_build_object('revision', source->'revision')
              else identity
            end;
            if table_name in ('faq_versions', 'content_section_versions', 'article_versions', 'commercial_type_versions', 'project_price_versions', 'project_commercial_versions')
               and published_version_ids ? coalesce(version->>'id', '') then
              null;
            elsif native is not null and not (coalesce((native->>'ready')::boolean, false) and coalesce((native->>'current_material')::boolean, false)) then
              null;
            else
              dependency := hub.web_dependency(table_name, dependency_identity, source->>'_tab');
              dep_key := coalesce(dependency->>'table', '') || '|' || coalesce((dependency->'identity')::text, '') || '|' || coalesce(dependency#>>'{approval,version_id}', '') || '|' || coalesce(dependency->>'hash', '');
              if not (published_set ? dep_key) then
                perform hub.publication_dependency_check(dependency, true, true);
                if (native is null or coalesce((native->>'ready')::boolean, false) and coalesce((native->>'current_material')::boolean, false))
                   and hub.publication_task_native_ready(kind, source, version) then
                  category := 'publish';
                end if;
              end if;
            end if;
          end if;
        exception when insufficient_privilege or no_data_found or check_violation or serialization_failure then category := null;
        end;
      end if;
      if category is null then continue; end if;
      base := jsonb_build_object(
        'kind', case when kind = 'progress' then 'construction_progress' else kind end,
        'item_id', coalesce(r->>'item_id', source->>'id', source->>'point_key', source->>'question_key', source->>'term_key', source->>'building_key', source->>'facility_code'),
        'version_id', case when kind not in ('question', 'promotion') then version->'id' end,
        'version_no', coalesce(version->'version_no', version->'revision', source->'draft_revision'),
        'source_tab', source->>'_tab', 'scope_type', scope_type, 'scope_id', scope_id,
        'label', coalesce(native->'label', source->'public_name', source->'label', source->'title', source->'name', jsonb_build_object('th', coalesce(source->>'fact_key', source->>'building_key', source->>'facility_code', source->>'page_key', kind))),
        'state', state, 'identity', identity, 'expected_hash', hub.content_workflow_hash(source), 'needs_reapproval', drift,
        'context', context || jsonb_strip_nulls(jsonb_build_object('version', case when kind not in ('question', 'promotion') then version->'id' end, 'revision', coalesce(version->'version_no', version->'revision', source->'draft_revision'))),
        'decision_reason', coalesce(version->'decision_reason', source->'decision_reason', source->'return_reason')
      );
      return next base || jsonb_build_object('id', category || ':' || kind || ':' || hub.web_hash(identity) || ':' || coalesce(version->>'id', version->>'revision', source->>'draft_revision'), 'category', category);
    exception when insufficient_privilege or no_data_found then continue;
    end;
  end loop;
end $function$;

-- Avoid computing project_content_readiness_set twice for the 25 on-page projects in workspace_home.
do $$ declare d text; begin
  d := replace(pg_get_functiondef('hub.workspace_home(text,text,integer,integer,text,uuid)'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d,
    'from hub.project_content_readiness_set(all_refs) c',
    'from hub.project_content_readiness_set(off_refs) c'
  );
  execute d;
end $$;

revoke all on function
  hub.project_content_readiness_set(text[]),
  hub.project_media_required_missing_set(text[])
from public, hub_app;
grant execute on function
  hub.workspace_content_tasks(text,text),
  hub.workspace_home(text,text,integer,integer,text,uuid)
to hub_app;

commit;
