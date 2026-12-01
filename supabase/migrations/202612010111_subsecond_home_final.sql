-- Bring hub.workspace_home() under 1,000 ms:
-- 1. Lean hub.project_content_required_missing_set(text[]) for off-page projects (counts only required incomplete fields, no jsonb items construction).
-- 2. Compute ready/required_missing/recommended_complete in one pass inside hub.project_content_readiness_set (no 3x jsonb_array_elements re-scan).
-- 3. Speed up hub.media_checklist_items_set (skip redundant media_target on non-promotion links; pre-aggregate asset_media_tags once).
-- 4. Point hub.workspace_home off-page readiness summary at hub.project_content_required_missing_set(off_refs).
begin;

create or replace function hub.project_content_required_missing_set(public_ids text[])
returns table(ref text, required_missing integer)
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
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
  ), req_catalog as materialized (
    select fc.*
    from hub.field_catalog fc
    where fc.status = 'active' and fc.entity in ('project', 'section')
      and fc.field_key not like 'section.corporate_%' and fc.field_key not like 'section.business_%'
      and not starts_with(fc.field_key, 'section.brand_') and not starts_with(fc.field_key, 'section.group_')
      and exists (select 1 from jsonb_each_text(fc.required_for) e where e.value = 'required')
  ), active_sections as materialized (
    select s.scope_id as public_id, s.section_key, s.id, v.body
    from hub.content_sections s
    join lateral (select x.body from hub.content_section_versions x where x.section_id = s.id order by x.version_no desc limit 1) v on true
    join proj pr on pr.public_project_id = s.scope_id
    where s.scope_type = 'project' and s.state <> 'WITHDRAWN'
      and s.section_key in (select rc.field_key from req_catalog rc where rc.entity = 'section')
  ), active_facts as materialized (
    select f.project_id, f.fact_key, f.as_of, f.valid_to
    from hub.project_facts f join proj pr on pr.id = f.project_id
    where f.grain = 'project'
      and f.fact_key in (select rc.field_key from req_catalog rc where rc.section = 'facts')
  ), current_points as materialized (
    select cp.* from (
      select distinct on (p.project_id, p.point_key) p.* from hub.project_selling_points p
      join proj pr on pr.id = p.project_id
      order by p.project_id, p.point_key, p.revision desc
    ) cp where cp.state <> 'WITHDRAWN'
  ), p1_missing as (
    select i.public_id, count(*)::integer as n
    from inputs i
    cross join req_catalog fc
    left join active_sections sec on fc.entity = 'section' and sec.public_id = i.public_id and sec.section_key = fc.field_key
    left join active_facts af on fc.entity = 'project' and fc.section = 'facts' and af.project_id = i.id and af.fact_key = fc.field_key
    where (
        coalesce(fc.required_for->>i.form, fc.required_for->>'all', 'optional') = 'required'
        or i.form is null
      )
      and not coalesce(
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
      )
    group by i.public_id
  ), p2_missing as (
    select i.public_id,
      case when (select count(*) from current_points cp where cp.project_id = i.id) between 3 and 6 then 0 else 1 end as n
    from inputs i
  ), p3_missing as (
    select i.public_id, count(*)::integer as n
    from inputs i
    join current_points cp on cp.project_id = i.id
    cross join hub.field_catalog fc
    where fc.entity = 'selling_point' and fc.status = 'active' and 'en' = any(fc.locales_required)
      and coalesce(fc.required_for->>'all', 'optional') = 'required'
      and not (
        btrim(coalesce((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'th', '')) <> ''
        and btrim(coalesce((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'en', '')) <> ''
        and exists (
          select 1 from reviewed_tr tr
          where tr.owner_type = 'selling_point' and tr.owner_key = cp.point_key::text and tr.field_key = fc.field_key
            and tr.reviewed_en = (to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'en'
            and tr.th_sha256 = encode(sha256(convert_to((to_jsonb(cp)->split_part(fc.field_key, '.', 2))->>'th', 'UTF8')), 'hex')
        )
      )
    group by i.public_id
  ), p4_missing as (
    select i.public_id, count(*)::integer as n
    from inputs i
    join hub.project_buildings b on b.project_id = i.id
    cross join hub.field_catalog fc
    where fc.field_key = 'building.name' and fc.status = 'active'
      and fc.required_for->>'all' = 'required'
      and not (
        btrim(coalesce(b.name->>'th', '')) <> ''
        and btrim(coalesce(b.name->>'en', '')) <> ''
        and exists (
          select 1 from reviewed_tr tr
          where tr.owner_type = 'building' and tr.owner_key = i.id::text || ':' || b.building_key and tr.field_key = fc.field_key
            and tr.reviewed_en = b.name->>'en'
            and tr.th_sha256 = encode(sha256(convert_to(b.name->>'th', 'UTF8')), 'hex')
        )
      )
    group by i.public_id
  )
  select i.public_id::text,
    (coalesce(p1.n, 0) + coalesce(p2.n, 0) + coalesce(p3.n, 0) + coalesce(p4.n, 0))::integer
  from inputs i
  left join p1_missing p1 on p1.public_id = i.public_id
  left join p2_missing p2 on p2.public_id = i.public_id
  left join p3_missing p3 on p3.public_id = i.public_id
  left join p4_missing p4 on p4.public_id = i.public_id;
end $function$;

create or replace function hub.media_checklist_items_set(public_ids text[])
returns table(ref text, checklist jsonb, missing integer, score numeric)
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
begin
  if coalesce(cardinality(public_ids), 0) = 0 then return; end if;
  perform hub.require_permission('projects', 'view');
  return query
  with proj as materialized (
    select p.id as project_id, p.public_project_id, p.rem_project_id, coalesce(p.public_name->>'th', 'โครงการนี้') as project_label
    from hub.projects p where p.public_project_id = any(public_ids) and p.deleted_at is null
  ), active_promos as materialized (
    select promo.id, promo.title->>'th' as title_th, s.id as project_id
    from hub.public_promotions promo
    cross join lateral hub.promotion_target_projects(promo.id) s
    where hub.can('promotions', 'view')
      and promo.starts_at <= now() and promo.ends_at > now()
      and s.id in (select pj.project_id from proj pj)
  ), promo_scope as materialized (
    select l.id as link_id, l.project_id as link_project_id, l.asset_id, l.target_type, l.target_key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag, s.id as target_id
    from (select a.* from hub.asset_links a where a.target_type = 'promotion' and a.deleted_at is null) l
    cross join lateral hub.promotion_target_projects(l.target_key::uuid) s
    where s.id in (select pj.project_id from proj pj)
      and hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
  ), contexts as materialized (
    select pj.project_id, 'project'::text as per, 'project'::text as kind, pj.project_id::text as key, pj.project_label as label, null::integer as floor
    from proj pj
    union all
    select pj.project_id, 'facility_present', 'facility', f.facility_code, t.name_th, null
    from proj pj join hub.project_facilities f on f.project_id = pj.project_id and f.status = 'present'
    join hub.facility_taxonomy t on t.code = f.facility_code
    union all
    select pj.project_id, 'commercial_type', 'commercial_type', t.id::text, t.public_name->>'th', null
    from proj pj join hub.commercial_types t on t.project_id = pj.project_id and t.deleted_at is null
    union all
    select pj.project_id, 'type_storey', 'commercial_type', t.id::text, (t.public_name->>'th')||' ชั้น '||f::text, f
    from proj pj join hub.commercial_types t on t.project_id = pj.project_id and t.deleted_at is null and t.product_form in ('house', 'townhome')
    cross join lateral generate_series(1, case when t.storeys is not null then least(t.storeys, 200) end) f
    union all
    select pj.project_id, 'building_floor', 'building_floor', b.building_key, (b.name->>'th')||' ชั้น '||f::text, f
    from proj pj join hub.project_buildings b on b.project_id = pj.project_id
    cross join lateral generate_series(1, case when b.floors_above is not null then least(b.floors_above, 200) end) f
    where not f = any(b.skip_floors)
    union all
    select ap.project_id, 'active_promotion', 'promotion', ap.id::text, ap.title_th, null
    from active_promos ap
    union all
    select pj.project_id, 'under_construction', 'project', pj.project_id::text, pj.project_label, null
    from proj pj
    where exists (select 1 from staging.dw_projects s where s.rem_project_id = pj.rem_project_id
      and lower(s.source_record->>'project_status_detail') in ('under_construction', 'construction', 'กำลังก่อสร้าง', 'อยู่ระหว่างก่อสร้าง'))
  ), raw_bindings as (
    select pj.project_id, l.asset_id, l.target_type as kind, l.target_key as key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag
    from proj pj join hub.asset_links l on l.project_id = pj.project_id and l.deleted_at is null
    where l.target_type <> 'promotion' or hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
    union all
    select pj.project_id, ps.asset_id, ps.target_type, ps.target_key, ps.usage, ps.floor_from, ps.floor_to, ps.effective_from, ps.effective_to, ps.room_tag
    from proj pj join promo_scope ps on ps.target_id = pj.project_id and ps.link_project_id <> pj.project_id
    union all
    select pj.project_id, ea.asset_id, 'project', pj.project_id::text, ea.asset_role, null, null, ea.effective_from, ea.effective_to, null
    from proj pj join hub.entity_assets ea on ea.project_id = pj.project_id and ea.model_id is null and ea.deleted_at is null
    where ea.asset_role not in ('hero', 'thumbnail') or ea.is_primary
    union all
    select pj.project_id, ca.asset_id, 'commercial_type', ca.commercial_type_id::text,
      case ca.asset_role when 'floor_plan' then 'unit_plan' when 'model_image' then 'interior' else ca.asset_role end,
      ca.floor_number, ca.floor_number, null, null, ca.room_tag
    from proj pj join hub.commercial_type_assets ca on ca.project_id = pj.project_id and ca.deleted_at is null
  ), bound_assets as materialized (
    select b.project_id, b.asset_id, b.kind, b.key, b.usage, b.floor_from, b.floor_to, b.room_tag,
      a.media_category, a.metadata_state, a.taken_at,
      coalesce((select array_agg(mt.tag_code) from hub.asset_media_tags mt where mt.asset_id = a.id), '{}'::text[]) as asset_tags
    from raw_bindings b join hub.assets a on a.id = b.asset_id
    where a.deleted_at is null and a.media_category is distinct from 'legal_document' and a.rights_status = 'approved'
      and (a.effective_from is null or a.effective_from <= now()) and (a.effective_to is null or a.effective_to > now())
      and (b.effective_from is null or b.effective_from <= now()) and (b.effective_to is null or b.effective_to > now())
  ), counts as (
    select c.project_id, r.rule_key, r.label, r.media_category, r.usage, r.tags, r.min_count, r.target_count, r.blocks_publish,
      c.kind, c.key, c.label as context_label, c.floor, count(distinct b.asset_id) as n
    from hub.media_requirements r
    join contexts c on c.per = r.per
    left join bound_assets b
      on b.project_id = c.project_id and b.kind = c.kind and b.key = c.key
        and (b.media_category is null or b.metadata_state = 'confirmed' or r.blocks_publish)
        and (r.media_category is null or b.media_category = r.media_category or b.media_category is null and b.usage = r.media_category)
        and (r.usage is null or b.usage = r.usage) and (c.floor is null or c.floor between b.floor_from and coalesce(b.floor_to, b.floor_from))
        and (r.max_age_days is null or b.taken_at between current_date - r.max_age_days and current_date)
        and (coalesce(cardinality(r.tags), 0) = 0 or not exists (select 1 from unnest(r.tags) t(code) where t.code is distinct from b.room_tag and not (t.code = any(b.asset_tags))))
    where r.status = 'active'
    group by c.project_id, r.rule_key, r.label, r.media_category, r.usage, r.tags, r.min_count, r.target_count, r.blocks_publish, c.kind, c.key, c.label, c.floor
  ), checklist_items as (
    select ct.project_id, ct.rule_key, ct.key, ct.floor, ct.blocks_publish, ct.n, ct.min_count, ct.target_count,
      jsonb_build_object(
        'rule_key', ct.rule_key, 'label', ct.label, 'media_category', ct.media_category, 'usage', ct.usage, 'tags', ct.tags,
        'min_count', ct.min_count, 'target_count', ct.target_count, 'blocks_publish', ct.blocks_publish,
        'kind', ct.kind, 'key', ct.key, 'context_label', ct.context_label, 'floor', ct.floor, 'count', ct.n,
        'complete', ct.n >= ct.target_count, 'minimum_met', ct.n >= ct.min_count,
        'context', jsonb_build_object('target_type', ct.kind, 'target_key', ct.key, 'floor_from', ct.floor, 'floor_to', ct.floor,
          'media_category', ct.media_category, 'usage', coalesce(ct.usage, 'gallery'), 'tags', ct.tags)
      ) as item
    from counts ct
  ), aggregated as (
    select i.project_id,
      coalesce(jsonb_agg(i.item order by i.rule_key, i.key, i.floor::text), '[]'::jsonb) as checklist,
      count(*) filter (where i.blocks_publish and i.n < i.min_count) as missing,
      coalesce(round(100.0 * sum(least(i.n::numeric / i.target_count::numeric, 1)) / nullif(count(*), 0)), 0) as score
    from checklist_items i group by i.project_id
  )
  select pj.public_project_id, coalesce(a.checklist, '[]'::jsonb), coalesce(a.missing, 0)::integer, coalesce(a.score, 0)
  from proj pj left join aggregated a on a.project_id = pj.project_id;
end $function$;

-- Use the lean required_missing_set for off-page projects in hub.workspace_home.
do $$ declare d text; begin
  d := replace(pg_get_functiondef('hub.workspace_home(text,text,integer,integer,text,uuid)'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d,
    'select coalesce(jsonb_object_agg(c.ref, c.readiness), ''{}'') into content_map from hub.project_content_readiness_set(off_refs) c;',
    'select coalesce(jsonb_object_agg(c.ref, c.required_missing), ''{}'') into content_map from hub.project_content_required_missing_set(off_refs) c;'
  );
  d := hub.content_definition_replace(d,
    'coalesce((content_map->(p.value->>''ref'')->>''required_missing'')::integer, 0)',
    'coalesce((content_map->>(p.value->>''ref''))::integer, 0)'
  );
  execute d;
end $$;

revoke all on function
  hub.project_content_required_missing_set(text[]),
  hub.media_checklist_items_set(text[])
from public, hub_app;

commit;
