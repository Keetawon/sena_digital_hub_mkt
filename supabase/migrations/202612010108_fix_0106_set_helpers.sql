-- Fix 0106 set-helper column aliases, workspace_page records path, and restore 0105 fast content_history.

begin;

create or replace function hub.workspace_missing_fact_cells_set(project_ids uuid[])
returns table(project_id uuid, rem_ref text, unit_uuid uuid, unit_public_id text, project_ref text, scope_ord integer, unit_created_at timestamptz, cells jsonb)
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  today date := (current_timestamp at time zone 'Asia/Bangkok')::date;
begin
  if coalesce(cardinality(project_ids), 0) = 0 then return; end if;
  return query
  with scopes as materialized (
    -- Project scope first (exactly like the former per-project loop), then each unit.
    select p.id as project_id, p.public_project_id as project_ref, p.rem_project_id, p.brand_id,
      null::uuid as unit_uuid, null::text as unit_public_id, 0 as scope_ord, null::timestamptz as unit_created_at
    from hub.projects p
    where p.id = any(project_ids) and p.deleted_at is null
    union all
    select p.id, p.public_project_id, p.rem_project_id, p.brand_id, t.id, t.public_commercial_type_id, 1, t.created_at
    from hub.projects p
    join hub.commercial_types t on t.project_id = p.id and t.deleted_at is null and t.status <> 'withdrawn'
    where p.id = any(project_ids) and p.deleted_at is null
  ), numbered as materialized (
    select s.*, row_number() over (order by s.project_ref, s.scope_ord, s.unit_created_at, s.unit_uuid) as scope_no,
      hub.faq_project_form(s.project_id) as project_form,
      hub.content_rem_values(s.project_id) as rem,
      (select b.public_brand_id from hub.brands b where b.id = s.brand_id and b.deleted_at is null) as brand_ref
    from scopes s
  ), scoped as materialized (
    select n.*, case when n.unit_uuid is null then n.project_form else (select ct.product_form from hub.commercial_types ct where ct.id = n.unit_uuid) end as form,
      n.rem->>'group_id' as group_ref
    from numbered n
  ), business_codes as materialized (
    -- hub.business_project_matches(code, rem_id) expanded once per scope.
    select distinct s.scope_no, m.business_code
    from scoped s
    join hub.projects p on p.rem_project_id = s.rem_project_id and p.deleted_at is null
    join hub.brands b on b.id = p.brand_id and b.deleted_at is null
    join hub.brand_business m on m.brand_id = b.id
  ), candidate_faqs as materialized (
    select s.scope_no, f.id as faq_id, f.scope_type, f.scope_id
    from scoped s join hub.faqs f on f.state <> 'WITHDRAWN' and f.scope_type = 'project' and f.scope_id = s.rem_project_id
    union select s.scope_no, f.id, f.scope_type, f.scope_id
    from scoped s join hub.faqs f on f.state <> 'WITHDRAWN' and f.scope_type = 'unit_type' and s.unit_uuid is not null and f.scope_id = s.unit_uuid::text
    union select s.scope_no, f.id, f.scope_type, f.scope_id
    from scoped s join hub.faqs f on f.state <> 'WITHDRAWN' and f.scope_type = 'project_group' and s.group_ref is not null and f.scope_id = s.group_ref
    union select s.scope_no, f.id, f.scope_type, f.scope_id
    from scoped s join hub.faqs f on f.state <> 'WITHDRAWN' and f.scope_type = 'brand' and s.brand_ref is not null and f.scope_id = s.brand_ref
    union select s.scope_no, f.id, f.scope_type, f.scope_id
    from scoped s join business_codes bc on bc.scope_no = s.scope_no
    join hub.faqs f on f.state <> 'WITHDRAWN' and f.scope_type = 'business' and f.scope_id = bc.business_code
    union select s.scope_no, f.id, f.scope_type, f.scope_id
    from scoped s cross join hub.faqs f where f.state <> 'WITHDRAWN' and f.scope_type in ('programme', 'corporate')
  ), latest_versions as materialized (
    select distinct on (v.faq_id) v.faq_id, v.state, v.question_key, v.fact_keys, v.applies_to_project_ids, v.applicability_rule, v.review_due, v.effective_to, v.ai_exposure
    from hub.faq_versions v where v.faq_id in (select cf.faq_id from candidate_faqs cf)
    order by v.faq_id, v.version_no desc
  ), active_candidates as materialized (
    select cf.scope_no, cf.faq_id, cf.scope_type, cf.scope_id, lv.question_key, lv.fact_keys, lv.applicability_rule, lv.review_due, lv.effective_to, lv.ai_exposure,
      lv.applies_to_project_ids, hub.faq_scope_rank(cf.scope_type) as rank
    from candidate_faqs cf join latest_versions lv on lv.faq_id = cf.faq_id
    where lv.state <> 'WITHDRAWN'
  ), rule_cache as materialized (
    select distinct c.applicability_rule as rule, c.scope_type, c.scope_id from active_candidates c
    where c.applicability_rule is not null and c.applicability_rule <> '{}'::jsonb
  ), resolved_projects as materialized (
    select rc.rule, rc.scope_type, rc.scope_id, hub.faq_rule_projects(rc.rule, rc.scope_type, rc.scope_id) as projects from rule_cache rc
  ), resolved_candidates as materialized (
    select eq.question_key, eq.question_template, eq.ai_exposure as q_ai_exposure, eq.fact_keys as q_fact_keys, eq.web_sort,
      c.scope_no, s.project_id, s.rem_project_id, c.scope_type, c.rank, c.fact_keys as c_fact_keys, c.review_due, c.effective_to, c.ai_exposure as c_ai_exposure,
      c.applicability_rule,
      case when c.applicability_rule is not null and c.applicability_rule <> '{}'::jsonb then rp.projects else c.applies_to_project_ids end as phase_ids
    from active_candidates c
    join scoped s on s.scope_no = c.scope_no
    join hub.faq_questions eq on eq.question_key = c.question_key and eq.status = 'approved'
    left join resolved_projects rp on rp.rule = c.applicability_rule and rp.scope_type = c.scope_type and rp.scope_id = c.scope_id
    where (cardinality(eq.property_types) > 0 and (s.form is null or not s.form = any(eq.property_types))) is not true
      and (c.scope_type <> 'corporate' or eq.show_on_project_pages)
  ), matched_candidates as (
    select rc.* from resolved_candidates rc
    where ((rc.rem_project_id = any(rc.phase_ids))
      or (rc.scope_type = 'corporate' and cardinality(rc.phase_ids) = 0 and rc.applicability_rule = '{}'::jsonb)) is distinct from false
  ), ranked as (
    select mc.*, max(mc.rank) over (partition by mc.scope_no, mc.question_key) as max_rank,
      count(*) over (partition by mc.scope_no, mc.question_key, mc.rank) as rank_count
    from matched_candidates mc
  ), winners as (
    select r.* from ranked r
    where r.rank = r.max_rank and r.rank_count = 1
      and r.c_ai_exposure is distinct from 'internal' and r.q_ai_exposure is distinct from 'internal'
      and (r.effective_to is null or r.effective_to >= today) and (r.review_due is null or r.review_due >= today)
  ), winner_keys as (
    select w.scope_no, w.project_id, w.question_key, w.question_template->>'th' as question_label, w.web_sort,
      array(select distinct u.k from unnest(coalesce(w.c_fact_keys, '{}'::text[]) || coalesce(w.q_fact_keys, '{}'::text[])) as u(k) order by u.k) as keys
    from winners w
  ), needed as materialized (
    select wk.scope_no, wk.project_id, wk.question_key, u.k as key
    from winner_keys wk cross join lateral unnest(wk.keys) as u(k)
  ), base_keys as materialized (
    -- Non-price availability is project-level (hub.faq_fact_slot ignores the unit for
    -- every other key); the three parking inputs are resolved for percentages.
    select distinct n.project_id, n.key from needed n where n.key <> 'price.amount'
    union
    select distinct s.project_id, d.key
    from (select distinct nd.project_id from needed nd where nd.key in ('project.parking_pct_regular', 'project.parking_pct_total')) s
    cross join (values ('project.parking_regular'), ('project.unit_total'), ('project.parking_tandem')) d(key)
  ), base as materialized (
    -- hub.faq_fact_slot(project, key, 'th', null, false) for a stored fact, expressed set-based.
    select b.project_id, b.key, c.field_key as catalog_key, c.review_every_days, c.default_ai_exposure,
      f.id as fact_id, f.ai_exposure, f.as_of, f.value_number,
      case when c.field_key is null then false
        when f.id is null then null
        else f.ai_exposure <> 'internal' and f.as_of is not null and f.as_of <= today
          and (f.valid_to is null or f.valid_to >= today)
          and (c.review_every_days is null or f.as_of + c.review_every_days >= today)
          and (f.value_number is not null or f.value_bool is not null or f.value_date is not null
            or f.value_text is not null and nullif(btrim(f.value_text->>'th'), '') is not null
            or f.value_text is null and f.value_list is not null)
      end as available
    from base_keys b
    left join hub.field_catalog c on c.field_key = b.key and c.status = 'active' and c.section = 'facts' and c.entity = 'project'
    left join lateral (
      select x.* from hub.project_facts x join hub.projects px on px.id = x.project_id
      where x.project_id = b.project_id and x.fact_key = b.key and x.grain in ('project', 'phase:' || px.rem_project_id)
      order by (x.grain <> 'project') desc limit 1
    ) f on true
  ), derived as (
    -- Derived / REM values (no stored fact row): parking percentages, building
    -- counts, phase count and project status, with the same dependency and
    -- exposure rules as the per-key PL/pgSQL branch.
    select b.project_id, b.key,
      coalesce(l.available, false) and coalesce(r.available, false) and coalesce(r.value_number, 0) > 0
        and (b.key = 'project.parking_pct_regular' or coalesce(e.available, false)) as dep_ok,
      case when 'web_only' in (l.ai_exposure, r.ai_exposure, case when b.key = 'project.parking_pct_total' then e.ai_exposure end)
        then 'web_only' else b.default_ai_exposure end as exposure,
      least(l.as_of, r.as_of, case when b.key = 'project.parking_pct_total' then e.as_of end) as stamp
    from base b
    join base l on l.project_id = b.project_id and l.key = 'project.parking_regular'
    join base r on r.project_id = b.project_id and r.key = 'project.unit_total'
    left join base e on e.project_id = b.project_id and e.key = 'project.parking_tandem'
    where b.fact_id is null and b.catalog_key is not null and b.key in ('project.parking_pct_regular', 'project.parking_pct_total')
    union all
    select b.project_id, b.key,
      case when count(bl.building_key) filter (where bl.ai_exposure = 'internal') > 0 then false
        when b.key = 'project.building_count' then nullif(count(bl.building_key), 0) is not null
        else count(bl.building_key) filter (where bl.floors_above is null) = 0 and max(bl.floors_above) is not null end,
      case when bool_or(bl.ai_exposure = 'web_only') then 'web_only' else b.default_ai_exposure end,
      (max(bl.updated_at) at time zone 'Asia/Bangkok')::date
    from base b left join hub.project_buildings bl on bl.project_id = b.project_id
    where b.fact_id is null and b.catalog_key is not null and b.key in ('project.building_count', 'project.floors_max')
    group by b.project_id, b.key, b.default_ai_exposure
    union all
    select b.project_id, b.key, nullif(rv.v->>'group_id', '') is not null, b.default_ai_exposure,
      case when nullif(rv.v->>'group_id', '') is null then null
        else (select (min(d.source_snapshot_at) at time zone 'Asia/Bangkok')::date from staging.dw_projects d
          where d.source_record->>'rem_project_group_id' = rv.v->>'group_id') end
    from base b cross join lateral (select hub.content_rem_values(b.project_id) as v) rv
    where b.fact_id is null and b.catalog_key is not null and b.key = 'project.phase_count'
    union all
    select b.project_id, b.key, nullif(btrim(rv.v->>'project_status'), '') is not null, b.default_ai_exposure, (rv.v->>'as_of')::timestamptz::date
    from base b cross join lateral (select hub.content_rem_values(b.project_id) as v) rv
    where b.fact_id is null and b.catalog_key is not null and b.key = 'project.project_status'
    union all
    select b.project_id, b.key, false, b.default_ai_exposure, null::date
    from base b
    where b.fact_id is null and b.catalog_key is not null and b.key not in ('project.parking_pct_regular', 'project.parking_pct_total',
      'project.building_count', 'project.floors_max', 'project.phase_count', 'project.project_status')
  ), availability as (
    select s.scope_no, s.project_id, b.key, coalesce(b.available, false) as available
    from base b join scoped s on s.project_id = b.project_id
    where b.fact_id is not null or b.catalog_key is null
    union all
    select s.scope_no, s.project_id, d.key, coalesce(d.dep_ok, false) and d.stamp is not null and d.exposure <> 'internal'
    from derived d join scoped s on s.project_id = d.project_id
    union all
    -- hub.faq_fact_slot('price.amount'): first current approved price of the unit,
    -- or the project's starting price when no unit context is selected.
    (select distinct on (s.scope_no) s.scope_no, s.project_id, 'price.amount', true
    from scoped s
    join lateral jsonb_array_elements(hub.project_current_prices(s.project_id)) x on true
    where exists (select 1 from needed n where n.scope_no = s.scope_no and n.key = 'price.amount')
      and ((s.unit_public_id is null and x->>'kind' = 'starting') or (s.unit_public_id is not null and x->>'public_commercial_type_id' = s.unit_public_id))
    order by s.scope_no, case when x->>'kind' = 'unit_type' then 0 else 1 end, (x->>'amount')::numeric, x->>'public_price_id')
  ), missing_rows as (
    select n.scope_no, n.question_key, n.key
    from needed n left join availability a on a.scope_no = n.scope_no and a.key = n.key
    where not coalesce(a.available, false)
  ), cell_rows as (
    select wk.scope_no, wk.question_key, wk.question_label, wk.web_sort,
      to_jsonb(coalesce(array_agg(m.key order by m.key) filter (where m.key is not null), '{}'::text[])) as missing
    from winner_keys wk left join missing_rows m on m.scope_no = wk.scope_no and m.question_key = wk.question_key
    group by wk.scope_no, wk.question_key, wk.question_label, wk.web_sort
  )
  select sc.project_id, sc.rem_project_id, sc.unit_uuid, sc.unit_public_id, sc.project_ref, sc.scope_ord, sc.unit_created_at,
    coalesce((select jsonb_agg(jsonb_build_object('question_key', cr.question_key, 'question_label', cr.question_label,
        'state', 'waiting_for_fact', 'missing_fact_keys', cr.missing) order by cr.web_sort, cr.question_key)
      from cell_rows cr where cr.scope_no = sc.scope_no and cr.missing <> '[]'::jsonb), '[]'::jsonb)
  from scoped sc;
end $function$;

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
  ), proj as materialized (
    select p.*, p.public_project_id as public_id, to_jsonb(p) as p_json, hub.faq_project_form(p.id) as form
    from hub.projects p
    where p.public_project_id = any(public_ids) and p.deleted_at is null
      and ((select v.unr from visible v) or hub.content_scope_allowed('project', p.public_project_id, 'view'))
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
    select pr.id as project_id, hub.content_rem_values(pr.id) as v from proj pr
  ), phases as materialized (
    select r.project_id, (select count(*) from staging.dw_projects d where d.source_record->>'rem_project_group_id' = r.v->>'group_id') as n
    from rem r where nullif(r.v->>'group_id', '') is not null
  ), inputs as materialized (
    select pr.*, r.v as rem,
      jsonb_build_object('phase_count', ph.n, 'building_count', b.n, 'floors_max', b.floors,
        'parking_pct_regular', round(f.regular / nullif(f.units, 0) * 100, 2),
        'parking_pct_total', round((f.regular + f.tandem) / nullif(f.units, 0) * 100, 2)) as computed
    from proj pr
    left join facts f on f.project_id = pr.id
    left join buildings b on b.project_id = pr.id
    left join rem r on r.project_id = pr.id
    left join phases ph on ph.project_id = pr.id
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
              sec.id is not null and hub.translation_complete('section', sec.id::text, fc.field_key, sec.body)
            when fc.section = 'facts' then
              case
                when fc.source_policy = 'computed' then
                  i.computed->split_part(fc.field_key, '.', 2) is not null and i.computed->split_part(fc.field_key, '.', 2) <> 'null'::jsonb
                when fc.source_policy = 'rem' then
                  nullif(i.rem->>'project_status', '') is not null
                else
                  af.fact_key is not null and af.as_of is not null
                  and (af.valid_to is null or af.valid_to >= today)
                  and (fc.review_every_days is null or af.as_of + fc.review_every_days >= today)
              end
            else
              case
                when 'en' = any(fc.locales_required) then
                  hub.translation_complete('project', i.id::text, fc.field_key, i.p_json->split_part(fc.field_key, '.', 2))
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
        'complete', coalesce(hub.translation_complete('selling_point', cp.point_key::text, fc.field_key, to_jsonb(cp)->split_part(fc.field_key, '.', 2)), false)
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
        'complete', coalesce(hub.translation_complete('building', i.id::text || ':' || b.building_key, fc.field_key, b.name), false)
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
  ), promo_scope as materialized (
    select l.id as link_id, l.project_id as link_project_id, l.asset_id, l.target_type, l.target_key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag, s.id as target_id
    from (select a.* from hub.asset_links a where a.target_type = 'promotion' and a.deleted_at is null) l
    cross join lateral hub.promotion_target_projects(l.target_key::uuid) s
    where hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
  ), contexts as (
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
    select pj.project_id, 'active_promotion', 'promotion', promo.id::text, promo.title->>'th', null
    from proj pj
    join hub.public_promotions promo on promo.starts_at <= now() and promo.ends_at > now()
      and exists (select 1 from hub.promotion_target_projects(promo.id) scope where scope.id = pj.project_id)
    where hub.can('promotions', 'view')
    union all
    select pj.project_id, 'under_construction', 'project', pj.project_id::text, pj.project_label, null
    from proj pj
    where exists (select 1 from staging.dw_projects s where s.rem_project_id = pj.rem_project_id
      and lower(s.source_record->>'project_status_detail') in ('under_construction', 'construction', 'กำลังก่อสร้าง', 'อยู่ระหว่างก่อสร้าง'))
  ), bindings as (
    select pj.project_id, l.asset_id, l.target_type as kind, l.target_key as key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag
    from proj pj join hub.asset_links l on l.project_id = pj.project_id and l.deleted_at is null
    where hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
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
  ), counts as (
    select c.project_id, r.rule_key, r.label, r.media_category, r.usage, r.tags, r.min_count, r.target_count, r.blocks_publish,
      c.kind, c.key, c.label as context_label, c.floor, count(distinct a.id) as n
    from hub.media_requirements r
    join contexts c on c.per = r.per
    left join (bindings b join hub.assets a on a.id = b.asset_id)
      on b.project_id = c.project_id and b.kind = c.kind and b.key = c.key
        and a.deleted_at is null and a.media_category is distinct from 'legal_document'
        and (a.media_category is null or a.metadata_state = 'confirmed' or r.blocks_publish)
        and a.rights_status = 'approved' and (a.effective_from is null or a.effective_from <= now()) and (a.effective_to is null or a.effective_to > now())
        and (b.effective_from is null or b.effective_from <= now()) and (b.effective_to is null or b.effective_to > now())
        and (r.media_category is null or a.media_category = r.media_category or a.media_category is null and b.usage = r.media_category)
        and (r.usage is null or b.usage = r.usage) and (c.floor is null or c.floor between b.floor_from and coalesce(b.floor_to, b.floor_from))
        and (r.max_age_days is null or a.taken_at between current_date - r.max_age_days and current_date)
        and not exists (select 1 from unnest(r.tags) t(code) where t.code is distinct from b.room_tag
          and not exists (select 1 from hub.asset_media_tags mt where mt.asset_id = a.id and mt.tag_code = t.code))
    where r.status = 'active'
    group by c.project_id, r.rule_key, r.label, r.media_category, r.usage, r.tags, r.min_count, r.target_count, r.blocks_publish, c.kind, c.key, c.label, c.floor
  ), checklist_items as (
    select ct.project_id,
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
      coalesce(jsonb_agg(i.item order by i.item->>'rule_key', i.item->>'key', i.item->>'floor'), '[]'::jsonb) as checklist,
      count(*) filter (where (i.item->>'blocks_publish')::boolean and not (i.item->>'minimum_met')::boolean) as missing,
      coalesce(round(100.0 * sum(least((i.item->>'count')::numeric / (i.item->>'target_count')::numeric, 1)) / nullif(count(*), 0)), 0) as score
    from checklist_items i group by i.project_id
  )
  select pj.public_project_id, coalesce(a.checklist, '[]'::jsonb), coalesce(a.missing, 0)::integer, coalesce(a.score, 0)
  from proj pj left join aggregated a on a.project_id = pj.project_id;
end $function$;

do $$ declare d text; begin
  d := replace(pg_get_functiondef('hub.workspace_page(text,text,text)'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d,
    'jsonb_each(hub.project_commercial_records_set(p.public_project_id))',
    'jsonb_each(hub.project_commercial_records_set(p.public_project_id)->''records'')'
  );
  execute d;
end $$;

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

revoke all on function
  hub.workspace_missing_fact_cells_set(uuid[]),
  hub.project_content_readiness_set(text[]),
  hub.media_checklist_items_set(text[])
from public, hub_app;
grant execute on function hub.content_history(text,text,bigint,integer) to hub_app;

commit;
