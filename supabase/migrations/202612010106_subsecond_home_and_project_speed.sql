begin;

-- Migration 0106: sub-second Home / Project Workspace / Workflow Inventory.
-- Pure query-shape optimizations. No RBAC, content-scope, revocation or JSON
-- schema change; every guard still runs through the same hub.* functions.
--
--  A. hub.project_progress_cache: per-identity validity deadlines. Rows without
--     a future time-dependent input stay valid ('infinity') until a
--     hub.project_progress_dirty trigger invalidates them, so the 278-project
--     list no longer rebuilds itself 24 hours after warming.
--  B. Set-based replacements for the per-project PL/pgSQL loops that Home ran
--     355+ times per call (missing-fact cells, content readiness, media
--     checklist, brand readiness).
--  C. hub.workspace_content_tasks: provable no-task rows are skipped before any
--     per-row content_workflow_source/version call; permission bits hoisted.
--  D. hub.content_workflow_items: one-pass inventory item (single source load,
--     single version load, single history-context lookup) + set-based state
--     resolution, with a per-call grant short-circuit for unrestricted callers.
--  E. hub.project_commercial_workspace path for hub.workspace_page: set-based
--     readiness items; hub.content_history: bounded per-branch candidate caps.
--  F. hub.workspace_home: consumes the set-based helpers.

-- ============================================================================
-- A. Per-identity cache validity
-- ============================================================================
create or replace function hub.refresh_project_progress(ids text[]) returns void
language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
begin
  if coalesce(cardinality(ids),0)=0 then return; end if;
  -- Serialize projection maintenance only; never lock or edit the draft/publication.
  perform pg_advisory_xact_lock(710040);
  with base as materialized (
    select s.*,p.id project_id,p.public_project_id,p.updated_at,p.published_version_id,
      b.brand_name_rem,company.company_name_rem,bc.public_name brand_public_name,g.source_record gold_record,
      hub.project_source_review(s.rem_project_id) review,
      case when p.id is not null then hub.draft_payload(p.id) else jsonb_build_object('rem_project_id',s.rem_project_id,'models','[]'::jsonb,'assets','[]'::jsonb) end payload,
      live.payload live_payload,
      (select count(*) from hub.entity_versions v where v.project_id=p.id) version_count,
      (live_brand.published_version_id is null and exists(select 1 from hub.brand_versions v where v.brand_id=live_brand.id)) live_brand_withdrawn,
      exists(select 1 from public_api.projects published where published.public_project_id=p.public_project_id) publication_available
    from staging.rem_projects s left join hub.projects p on p.rem_project_id=s.rem_project_id and p.deleted_at is null
    left join staging.rem_brands b on b.rem_brand_id=s.rem_brand_id left join hub.brands bc on bc.id=p.brand_id
    left join staging.rem_companies company on company.rem_company_id=s.rem_company_id
    left join staging.dw_projects g on g.rem_project_id=s.rem_project_id
    left join hub.entity_versions live on live.id=p.published_version_id
    left join hub.brands live_brand on live_brand.id=(live.payload->>'brand_id')::uuid
    where s.rem_project_id=any(ids)
  ), checks as materialized (select base.*,hub.snapshot_readiness(payload) readiness from base),
  models as (select rem_project_id,count(*) n from staging.rem_models where rem_project_id=any(ids)
    and coalesce(source_record->>'isDeleted',source_record->>'is_deleted','false')<>'true' group by rem_project_id),
  knowledge as (select project_id,count(*) staged,count(r.candidate_id) reviewed
    from staging.knowledge_candidates c cross join lateral unnest(c.project_ids) project_id
    left join hub.knowledge_reviews r on r.candidate_id=c.id where project_id=any(ids) group by project_id),
  -- Each row expires only when one of ITS OWN time-dependent inputs crosses:
  -- the project's effective dates, its bound assets/bindings (draft, published
  -- snapshot and the 30-day attention horizon) and its brand's logo bindings.
  -- Rows with no future deadline never expire on their own.
  deadlines as materialized (
    select c.rem_project_id,min(d.t) boundary from checks c cross join lateral (
      select unnest(array[ea.effective_from,ea.effective_to,a.effective_from,a.effective_to,a.effective_to-interval '30 days']) t
      from hub.entity_assets ea join hub.assets a on a.id=ea.asset_id where ea.project_id=c.project_id and ea.deleted_at is null
      union all select unnest(array[a.effective_from,a.effective_to,a.effective_to-interval '30 days']) from hub.assets a
      where a.id in(select (item->>'id')::uuid from jsonb_array_elements(coalesce(c.payload->'assets','[]'::jsonb)) item)
      union all select unnest(array[a.effective_from,a.effective_to,a.effective_to-interval '30 days']) from hub.assets a
      where a.id in(select (item->>'id')::uuid from jsonb_array_elements(coalesce(c.live_payload->'assets','[]'::jsonb)) item)
      union all select unnest(array[p.effective_from,p.effective_to]) from hub.projects p where p.id=c.project_id
      union all select unnest(array[ba.effective_from,ba.effective_to,a.effective_from,a.effective_to]) from hub.brands b
      join hub.brand_assets ba on ba.brand_id=b.id and ba.deleted_at is null join hub.assets a on a.id=ba.asset_id and a.deleted_at is null
      where b.rem_brand_id=c.rem_brand_id or b.id=(select p.brand_id from hub.projects p where p.id=c.project_id)
      union all select unnest(array[a.effective_from,a.effective_to]) from hub.projects p join public_api.brands bv on bv.id=p.brand_id
      join hub.brand_versions v on v.id=bv.version_id cross join lateral jsonb_array_elements(coalesce(v.payload->'assets','[]'::jsonb)) item
      join hub.assets a on a.id=(item->>'id')::uuid where p.id=c.project_id
    ) d where d.t>now() group by c.rem_project_id
  )
  insert into hub.project_progress_cache(rem_project_id,source,record,knowledge,thumbnail,brand_logo,refreshed_at,valid_until)
  select c.rem_project_id,jsonb_build_object('rem_project_id',c.rem_project_id,'project_name_rem',c.project_name_rem,
    'rem_brand_id',c.rem_brand_id,'brand_name_rem',c.brand_name_rem,'source_record',c.source_record,
    'rem_company_id',c.rem_company_id,'company_name_rem',c.company_name_rem,'source_updated_at',c.source_updated_at,
    'source_snapshot_at',c.source_snapshot_at,'source_fingerprint',c.source_fingerprint,'intake_manifest_sha256',c.intake_manifest_sha256,
    'source_review',c.review,'first_seen_at',c.first_seen_at,'mirror_imported_at',
      (select min(batch.imported_at) from staging.intake_batches batch where batch.manifest_sha256=c.intake_manifest_sha256
        or batch.datasets->'projects'->'rows' @> jsonb_build_array(jsonb_build_object('record',jsonb_build_object('project_id',c.rem_project_id)))),
    'model_count',coalesce(m.n,0),'public_project_id',c.public_project_id,
    'gold_source',jsonb_build_object('record',jsonb_build_object('marketing_project_group_id',c.gold_record->'marketing_project_group_id',
      'project_group_conflict',c.gold_record->'project_group_conflict','project_identity_conflict',c.gold_record->'project_identity_conflict')),
    'readiness',case when c.project_id is null then hub.compact_source_readiness(c.readiness) else null end),
    case when c.project_id is not null then jsonb_build_object('detail',c.payload||jsonb_build_object('readiness',c.readiness,
      'published_version_id',c.published_version_id,'publication_available',c.publication_available,'updated_at',c.updated_at,
      'brand_summary',jsonb_build_object('public_name',c.brand_public_name),'facilities',hub.project_facility_payload(c.project_id)),
      'live_payload',c.live_payload,'version_count',c.version_count,'live_brand_withdrawn',c.live_brand_withdrawn,
      'live_assets',(select coalesce(jsonb_agg(jsonb_build_object('id',a.id,'rights_status',a.rights_status,'effective_to',a.effective_to)),'[]')
        from hub.assets a where a.id in(select (item->>'id')::uuid from jsonb_array_elements(c.live_payload->'assets') item))) end,
    jsonb_build_object('staged',coalesce(k.staged,0),'reviewed',coalesce(k.reviewed,0)),
    (select jsonb_build_object('id',a.id,'public_url',null) from hub.entity_assets ea join hub.assets a on a.id=ea.asset_id
      where ea.project_id=c.project_id and ea.asset_role='thumbnail' and ea.is_primary and ea.model_id is null
      and ea.deleted_at is null and a.deleted_at is null and a.mime_type like 'image/%' limit 1),
    (select jsonb_build_object('id',a.id,'public_url',null) from hub.brands b join hub.brand_assets ba on ba.brand_id=b.id join hub.assets a on a.id=ba.asset_id
      where b.rem_brand_id=c.rem_brand_id and b.deleted_at is null and ba.asset_role='logo_primary' and ba.is_primary
      and ba.deleted_at is null and a.deleted_at is null and a.mime_type like 'image/%' limit 1),clock_timestamp(),coalesce(dl.boundary,'infinity'::timestamptz)
    from checks c left join models m using(rem_project_id) left join knowledge k on k.project_id=c.rem_project_id
    left join staging.intake_batches i on i.manifest_sha256=c.intake_manifest_sha256
    left join deadlines dl on dl.rem_project_id=c.rem_project_id
  on conflict(rem_project_id) do update set source=excluded.source,record=excluded.record,knowledge=excluded.knowledge,
    thumbnail=excluded.thumbnail,brand_logo=excluded.brand_logo,refreshed_at=excluded.refreshed_at,valid_until=excluded.valid_until;
  delete from hub.project_progress_dirty where rem_project_id=any(ids);
end $$;

-- ============================================================================
-- B1. Set-based hub.workspace_missing_fact_cells for many project/unit scopes.
--     Same FAQ resolution, ranking and hub.faq_fact_slot availability rules as
--     hub.workspace_missing_fact_cells(uuid,text); one query for every scope.
-- ============================================================================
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
    from (select distinct project_id from needed where key in ('project.parking_pct_regular', 'project.parking_pct_total')) s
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
    from base b join scopes s on s.project_id = b.project_id
    where b.fact_id is not null or b.catalog_key is null
    union all
    select s.scope_no, s.project_id, d.key, coalesce(d.dep_ok, false) and d.stamp is not null and d.exposure <> 'internal'
    from derived d join scopes s on s.project_id = d.project_id
    union all
    -- hub.faq_fact_slot('price.amount'): first current approved price of the unit,
    -- or the project's starting price when no unit context is selected.
    (select distinct on (s.scope_no) s.scope_no, s.project_id, 'price.amount', true
    from scopes s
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
  from scopes sc;
end $function$;

-- ============================================================================
-- B2. Set-based hub.project_content_readiness_before_media for many projects
--     (identical items/order/summary; one query instead of one call per project).
-- ============================================================================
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
    select p.*, to_jsonb(p) as p_json, hub.faq_project_form(p.id) as form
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

-- ============================================================================
-- B3. Media half of hub.project_required_missing_summary for many projects
--     (blocking rules only; same contexts, bindings and counting rules).
-- ============================================================================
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
  ), proj as materialized (
    select p.id, p.public_project_id, p.rem_project_id from hub.projects p
    where p.public_project_id = any(public_ids) and p.deleted_at is null
  ), promo_scope as materialized (
    select l.id as link_id, l.project_id as link_project_id, l.asset_id, l.target_type, l.target_key, l.usage, l.floor_from, l.floor_to,
      l.effective_from, l.effective_to, l.room_tag, s.id as target_id
    from (select a.* from hub.asset_links a where a.target_type = 'promotion' and a.deleted_at is null) l
    cross join lateral hub.promotion_target_projects(l.target_key::uuid) s
    where exists (select 1 from rules r where r.per = 'active_promotion')
      and hub.media_target(l.project_id, l.target_type, l.target_key, 'view')
  ), contexts as materialized (
    select pj.id as project_id, 'project'::text as per, 'project'::text as kind, pj.id::text as key, null::integer as floor
    from proj pj where exists (select 1 from rules r where r.per = 'project')
    union all
    select pj.id, 'facility_present', 'facility', f.facility_code, null
    from proj pj join hub.project_facilities f on f.project_id = pj.id and f.status = 'present'
    where exists (select 1 from rules r where r.per = 'facility_present')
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
    where exists (select 1 from rules r where r.per = 'building_floor') and not f = any(b.skip_floors)
    union all
    select pj.id, 'active_promotion', 'promotion', promo.id::text, null
    from proj pj
    join hub.public_promotions promo on promo.starts_at <= now() and promo.ends_at > now()
      and exists (select 1 from hub.promotion_target_projects(promo.id) scope where scope.id = pj.id)
    where exists (select 1 from rules r where r.per = 'active_promotion') and hub.can('promotions', 'view')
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
    where l.target_type <> 'promotion' or hub.media_target(pj.id, l.target_type, l.target_key, 'view')
    union all
    select pj.id, ps.asset_id, ps.target_type, ps.target_key, ps.usage, ps.floor_from, ps.floor_to, ps.effective_from, ps.effective_to, ps.room_tag
    from proj pj join promo_scope ps on ps.target_id = pj.id and ps.link_project_id <> pj.id
    union all
    select pj.id, ea.asset_id, 'project', pj.id::text, ea.asset_role, null, null, ea.effective_from, ea.effective_to, null
    from proj pj join hub.entity_assets ea on ea.project_id = pj.id and ea.model_id is null and ea.deleted_at is null
    where ea.asset_role not in ('hero', 'thumbnail') or ea.is_primary
    union all
    select pj.id, ca.asset_id, 'commercial_type', ca.commercial_type_id::text,
      case ca.asset_role when 'floor_plan' then 'unit_plan' when 'model_image' then 'interior' else ca.asset_role end,
      ca.floor_number, ca.floor_number, null, null, ca.room_tag
    from proj pj join hub.commercial_type_assets ca on ca.project_id = pj.id and ca.deleted_at is null
  ), bound_assets as materialized (
    select b.project_id, b.asset_id, b.kind, b.key, b.usage, b.floor_from, b.floor_to, b.room_tag, a.media_category, a.taken_at,
      coalesce((select array_agg(mt.tag_code) from hub.asset_media_tags mt where mt.asset_id = a.id), '{}'::text[]) as asset_tags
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

-- ============================================================================
-- B4. hub.media_checklist items for many projects (items / required_missing /
--     recommended_score of the live checklist; broken_links and unknown_coverage
--     are not part of the Home projection and stay with hub.media_checklist).
-- ============================================================================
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
    from proj pj join hub.project_facilities f on f.project_id = pj.id and f.status = 'present'
    join hub.facility_taxonomy t on t.code = f.facility_code
    union all
    select pj.project_id, 'commercial_type', 'commercial_type', t.id::text, t.public_name->>'th', null
    from proj pj join hub.commercial_types t on t.project_id = pj.id and t.deleted_at is null
    union all
    select pj.project_id, 'type_storey', 'commercial_type', t.id::text, (t.public_name->>'th')||' ชั้น '||f::text, f
    from proj pj join hub.commercial_types t on t.project_id = pj.id and t.deleted_at is null and t.product_form in ('house', 'townhome')
    cross join lateral generate_series(1, case when t.storeys is not null then least(t.storeys, 200) end) f
    union all
    select pj.project_id, 'building_floor', 'building_floor', b.building_key, (b.name->>'th')||' ชั้น '||f::text, f
    from proj pj join hub.project_buildings b on b.project_id = pj.id
    cross join lateral generate_series(1, case when b.floors_above is not null then least(b.floors_above, 200) end) f
    where not f = any(b.skip_floors)
    union all
    select pj.project_id, 'active_promotion', 'promotion', promo.id::text, promo.title->>'th', null
    from proj pj
    join hub.public_promotions promo on promo.starts_at <= now() and promo.ends_at > now()
      and exists (select 1 from hub.promotion_target_projects(promo.id) scope where scope.id = pj.id)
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

-- ============================================================================
-- B5. hub.workspace_project_readiness for many projects: the same content
--     items + media items with their Home contexts, in the same order.
-- ============================================================================
create or replace function hub.workspace_project_readiness_set(public_ids text[])
returns table(ref text, readiness jsonb)
language plpgsql volatile security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
begin
  if coalesce(cardinality(public_ids), 0) = 0 then return; end if;
  return query
  with content as materialized (
    select c.ref, c.readiness as base from hub.project_content_readiness_set(public_ids) c
  ), media as materialized (
    select m.ref, m.checklist, m.missing, m.score from hub.media_checklist_items_set(public_ids) m
  ), ctx as materialized (
    select c.ref, hub.workspace_context('project', c.ref) as pc from content c
  ), content_items as (
    select ci.ref, 0 as part, e.ord,
      e.item || jsonb_build_object('context',
        x.pc || jsonb_build_object('field', e.item->>'field_key', 'tab',
          coalesce((select f.section from hub.field_catalog f where f.field_key = e.item->>'field_key'), 'narrative'))
        || case when e.item ? 'point_key' then jsonb_build_object('tab', 'narrative', 'item', e.item->'point_key') else '{}'::jsonb end
        || case when e.item ? 'building_key' then jsonb_build_object('tab', 'buildings', 'building', e.item->'building_key', 'item', e.item->'building_key') else '{}'::jsonb end) as item
    from content ci
    join ctx x on x.ref = ci.ref
    cross join lateral jsonb_array_elements(ci.base->'items') with ordinality as e(item, ord)
    where e.item->>'field_key' not like 'asset.%'
  ), media_items as (
    select mi.ref, 1 as part, e.ord,
      jsonb_build_object(
        'field_key', cx.mc->'field', 'label', e.item->'label', 'context_label', e.item->'context_label',
        'required', e.item->'blocks_publish',
        'complete', case when (e.item->>'blocks_publish')::boolean then e.item->'minimum_met' else e.item->'complete' end,
        'context', cx.mc
      ) as item
    from media mi
    join ctx x on x.ref = mi.ref
    cross join lateral jsonb_array_elements(mi.checklist) with ordinality as e(item, ord)
    cross join lateral (
      select x.pc || (e.item->'context') || jsonb_build_object('tab', 'media', 'rule_key', e.item->>'rule_key',
        'field', 'asset.'||coalesce(e.item->>'media_category', 'media_category'))
        || case e.item#>>'{context,target_type}'
          when 'facility' then jsonb_build_object('facility', e.item#>'{context,target_key}')
          when 'commercial_type' then jsonb_build_object('unit_type',
            (select ct.public_commercial_type_id from hub.commercial_types ct where ct.id::text = e.item#>>'{context,target_key}' and ct.deleted_at is null))
          when 'building_floor' then jsonb_build_object('building', e.item#>'{context,target_key}')
          when 'promotion' then jsonb_build_object('promotion', e.item#>'{context,target_key}')
          else '{}'::jsonb end as mc
    ) cx
  ), combined as (
    select c.ref, (c.base || jsonb_build_object('media_recommended_score', m.score,
      'required_missing', (c.base->>'required_missing')::integer + m.missing,
      'ready', (c.base->>'ready')::boolean and m.missing = 0)) as summary,
      coalesce((select jsonb_agg(i.item order by i.part, i.ord) from (
        select ci.part, ci.ord, ci.item from content_items ci where ci.ref = c.ref
        union all select mi.part, mi.ord, mi.item from media_items mi where mi.ref = c.ref
      ) i), '[]'::jsonb) as items
    from content c join media m on m.ref = c.ref
  )
  select cb.ref, cb.summary || jsonb_build_object('items', cb.items)
  from combined cb;
end $function$;

-- ============================================================================
-- B6. hub.workspace_brand_readiness for many brands (same missing fields,
--     contexts and summary; brand_snapshot_readiness expressed set-based).
-- ============================================================================
create or replace function hub.workspace_brand_readiness_set(public_ids text[])
returns table(ref text, readiness jsonb)
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
begin
  if coalesce(cardinality(public_ids), 0) = 0 then return; end if;
  return query
  with visible as materialized (
    select hub.content_unrestricted('brands', 'view') as unr
  ), brands as materialized (
    select b.id, b.public_brand_id, b.public_name, hub.brand_draft_payload(b.id) as payload
    from hub.content_brand_rows('brands') b
    where b.deleted_at is null and b.public_brand_id = any(public_ids)
      and ((select v.unr from visible v) or hub.content_scope_allowed('brand', b.public_brand_id, 'view'))
  ), checks as (
    select br.id, br.public_brand_id, br.public_name, br.payload,
      (jsonb_typeof(br.payload#>'{public_name,th}') is distinct from 'string' or coalesce(btrim(br.payload#>>'{public_name,th}'), '') = '') as miss_name,
      (jsonb_typeof(br.payload#>'{description,th}') is distinct from 'string' or coalesce(btrim(br.payload#>>'{description,th}'), '') = '') as miss_desc,
      (coalesce(br.payload->>'slug', '') !~ '^[a-z0-9]+(-[a-z0-9]+)*$') as miss_slug,
      (br.payload->>'status' is distinct from 'active') as miss_status,
      not exists (select 1 from staging.rem_brands s where s.rem_brand_id = br.payload->>'rem_brand_id' and not s.is_deleted) as miss_source,
      not exists (select 1 from jsonb_array_elements(coalesce(br.payload->'assets', '[]'::jsonb)) logo
        where logo->>'asset_role' = 'logo_primary' and (logo->>'is_primary')::boolean) as miss_logo
    from brands br
  ), asset_checks as (
    select c.id, e.ord, e.item,
      (jsonb_typeof(e.item#>'{alt_text,th}') is distinct from 'string' or coalesce(btrim(e.item#>>'{alt_text,th}'), '') = '') as miss_alt,
      (not exists (select 1 from hub.assets a where a.id = (e.item->>'id')::uuid and a.deleted_at is null
        and a.mime_type like 'image/%' and a.rights_status = 'approved'
        and (a.effective_from is null or a.effective_from <= now()) and (a.effective_to is null or a.effective_to > now()))
        or (e.item->>'effective_from')::timestamptz > now() or (e.item->>'effective_to')::timestamptz <= now()) as miss_rights
    from checks c cross join lateral jsonb_array_elements(coalesce(c.payload->'assets', '[]'::jsonb)) with ordinality as e(item, ord)
  ), missing as (
    select id, 1 as ord, '{"field":"public_name.th","message":"กรอกชื่อแบรนด์ภาษาไทย"}'::jsonb as m from checks where miss_name
    union all select id, 2, '{"field":"description.th","message":"กรอกคำอธิบายแบรนด์ภาษาไทย"}'::jsonb from checks where miss_desc
    union all select id, 3, '{"field":"slug","message":"ระบุ slug เป็นตัวอักษรอังกฤษพิมพ์เล็ก ตัวเลข และขีดกลาง"}'::jsonb from checks where miss_slug
    union all select id, 4, '{"field":"status","message":"เปิดใช้งานแบรนด์ก่อนเผยแพร่"}'::jsonb from checks where miss_status
    union all select id, 5, '{"field":"source.rem_brand_id","message":"ตรวจสอบแบรนด์ต้นทางที่ยังใช้งานได้"}'::jsonb from checks where miss_source
    union all select id, 6, '{"field":"assets.logo_primary","message":"เลือกโลโก้หลัก"}'::jsonb from checks where miss_logo
    union all select id, 100 + ac.ord * 2, jsonb_build_object('field', 'assets.'||(ac.item->>'id')||'.alt_text', 'message', 'กรอกคำอธิบายภาพภาษาไทย')
    from asset_checks ac where ac.miss_alt
    union all select id, 100 + ac.ord * 2 + 1, jsonb_build_object('field', 'assets.'||(ac.item->>'id')||'.rights', 'message', 'โลโก้ยังไม่ได้รับอนุมัติหรือสิทธิ์ใช้งานหมดอายุ')
    from asset_checks ac where ac.miss_rights
  ), items as (
    select c.id, c.public_brand_id, c.public_name, m.ord, m.m,
      case when m.m->>'field' like 'assets.%' then
        hub.workspace_context('brand', c.public_brand_id) || jsonb_build_object('field', 'brand.'||split_part(m.m->>'field', '.', 1), 'tab', 'identity')
        || jsonb_build_object('tab', 'media', 'usage', 'logo_primary', 'field', m.m->>'field')
        || case when split_part(m.m->>'field', '.', 2) ~ '^[0-9a-f-]{36}$' then
          jsonb_build_object('item', split_part(m.m->>'field', '.', 2), 'field', 'asset.'||split_part(m.m->>'field', '.', 3),
            'usage', (select ba.asset_role from hub.brand_assets ba where ba.brand_id = c.id
              and ba.asset_id = split_part(m.m->>'field', '.', 2)::uuid and ba.deleted_at is null order by ba.is_primary desc, ba.id limit 1))
          else '{}'::jsonb end
      when m.m->>'field' like 'description.%' then
        hub.workspace_context('brand', c.public_brand_id) || jsonb_build_object('field', 'brand.'||split_part(m.m->>'field', '.', 1), 'tab', 'identity')
        || jsonb_build_object('tab', 'narrative')
      else
        hub.workspace_context('brand', c.public_brand_id) || jsonb_build_object('field', 'brand.'||split_part(m.m->>'field', '.', 1), 'tab', 'identity')
      end as ctx
    from checks c join missing m on m.id = c.id
  )
  select c.public_brand_id,
    jsonb_build_object(
      'items', coalesce((select jsonb_agg(jsonb_build_object(
        'field_key', i.m->>'field',
        'label', coalesce(f.label, jsonb_build_object('th', i.m->>'message')),
        'complete', false, 'required', true, 'context', i.ctx) order by i.ord)
        from items i left join hub.field_catalog f on f.field_key = 'brand.'||split_part(i.m->>'field', '.', 1)
        where i.id = c.id), '[]'::jsonb),
      'required_missing', (select count(*) from missing m where m.id = c.id),
      'ready', not exists (select 1 from missing m where m.id = c.id),
      'mode', 'PRIVATE_DRAFT',
      'published', false
    )
  from checks c;
end $function$;

-- ============================================================================
-- C. hub.workspace_content_tasks: same candidates, guards, categories and
--    fields. Rows that provably yield no task are skipped before any per-row
--    content_workflow_source / content_workflow_version call; tab permission
--    bits are hoisted; the expensive publish descriptor is only built for
--    unpublished, publishable material.
-- ============================================================================
create or replace function hub.workspace_content_tasks(bud text default null::text, brand text default null::text)
returns setof jsonb
language plpgsql
stable security definer
set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  actor text := hub.workspace_require()::text;
  can_publish_web boolean := hub.can_special('knowledge', 'knowledge.publish_web');
  can_approve_content boolean := hub.can('projects', 'approve') or hub.can('brands', 'approve') or hub.can('knowledge', 'approve');
  can_review_tab boolean := null;
  filtered boolean := bud is not null or brand is not null;
  native_all jsonb;
  native_map jsonb := '{}'::jsonb;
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
begin
  return query select x from hub.publication_expiry_tasks(bud, brand) x where x->>'category' in ('expiring', 'review_due');
  select coalesce(jsonb_agg(n), '[]'::jsonb) into native_all from hub.workspace_native_rows() n;
  select coalesce(jsonb_object_agg(
    (case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end) || ':' || coalesce(n->>'item_id', ''),
    n || jsonb_build_object('kind', case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end)
  ), '{}'::jsonb) into native_map
  from jsonb_array_elements(native_all) n;

  can_review_tab := can_approve_content or hub.can('promotions', 'approve');
  if can_publish_web then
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
  end if;

  for r in
    select n || jsonb_build_object('kind', case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end,
        '_source', case when n->>'kind' = 'disclosure' then to_jsonb(d) end)
    from jsonb_array_elements(native_all) n
    left join hub.project_disclosures d on d.id = case when n->>'kind' = 'disclosure' then (n->>'item_id')::uuid end
    where n->>'kind' in ('section', 'faq', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'construction_progress', 'article', 'question', 'promotion')
      and (n->>'kind' = 'promotion' or n->>'state' not in ('DRAFT', 'PUBLISHED') or exists (
        select 1 from hub.content_review_versions cv
        where cv.kind = (case n->>'kind' when 'construction_progress' then 'progress' else n->>'kind' end)
          and cv.identity = (case when n->>'kind' = 'question' then jsonb_build_object('question_key', n->>'item_id') else jsonb_build_object('id', n->>'item_id') end)
      ))
    union all
    select jsonb_build_object('kind', v.kind, 'identity', v.identity, 'version', to_jsonb(v))
    from (select distinct on (cv.kind, cv.identity) cv.* from hub.content_review_versions cv order by cv.kind, cv.identity, cv.version_no desc) v
    where v.state <> 'DRAFT'
      and not (native_map ? (v.kind || ':' || coalesce(v.identity->>'id', v.identity->>'question_key', '')))
      and not (
        v.state = 'APPROVED'
        and (
          not can_approve_content
          or (
            v.staged_invalidated_at is null
            and v.kind not in ('project', 'brand', 'disclosure', 'fact', 'building')
            and coalesce(nullif(v.payload->'_staged_values', 'null'::jsonb), '{}'::jsonb) - '_disclosure_sources' = '{}'::jsonb
          )
        )
        and (
          not can_publish_web
          or v.approved_by::text = actor
          or actor::uuid = any(coalesce(v.editors, '{}'::uuid[]))
          or v.payload->>'ai_exposure' = 'internal'
          or published_version_ids ? (v.id::text)
        )
      )
    union all
    select jsonb_build_object('kind', 'selling_point', 'identity', hub.content_workflow_identity('selling_point', to_jsonb(p)), 'version', to_jsonb(p))
    from (select distinct on (project_id, point_key) * from hub.project_selling_points order by project_id, point_key, revision desc) p
    where p.state not in ('DRAFT', 'WITHDRAWN')
  loop
    begin
      kind := r->>'kind'; native := null;
      identity := case when r ? 'item_id' then case kind when 'question' then jsonb_build_object('question_key', r->>'item_id') else jsonb_build_object('id', r->>'item_id') end else r->'identity' end;
      -- Native rows already carry their version/state: a row that cannot produce
      -- a returned/approval/publish task is skipped before any source lookup.
      if kind <> 'promotion' then
        if r ? 'context' then
          native_state := upper(coalesce(r->>'state', ''));
          native_version := r->'version';
          if kind = 'question' then
            -- Registry questions have no standalone publication task and never drift.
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
        elsif kind = 'selling_point' and upper(coalesce(r->>'state', '')) = 'APPROVED' then
          -- Selling points never drift; an approved point only yields a publish task.
          if not can_publish_web then continue; end if;
          light_identity := r->'identity' || jsonb_build_object('revision', r->'version'->'revision');
          begin
            if published_set ? ('project_selling_points|' || light_identity::text || '||'
              || coalesce(hub.web_hash(hub.web_source_content(hub.web_source('project_selling_points', light_identity))), '')) then
              continue;
            end if;
          exception when insufficient_privilege or no_data_found then null;
          end;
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
            -- The frozen version is already published: no descriptor, author scan or
            -- dependency check is needed. Native material that cannot publish is
            -- skipped the same way.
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

-- ============================================================================
-- D1. Permission half of hub.content_workflow_source for an already loaded row.
--     Same tab resolution, object guards and content-scope checks as the live
--     dispatcher; only the row fetch is shared with the caller.
-- ============================================================================
create or replace function hub.content_workflow_guard_loaded(kind text, row_data jsonb, level text, materialize boolean default true)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  table_name text := hub.content_workflow_table(kind);
  tab text;
  scope text;
  project uuid;
  tabs text[];
begin
  if kind = 'asset' then
    raise exception 'Asset sources use hub.content_workflow_source' using errcode = '23514';
  end if;
  if row_data is null or row_data = 'null'::jsonb or row_data->>'deleted_at' is not null then
    raise exception 'Content not found' using errcode = 'P0002';
  end if;
  scope := case when kind = 'section' then hub.section_scope_kind(row_data->>'scope_type', row_data->>'section_key')
    else row_data->>'scope_type' end;
  tab := case
    when kind in ('faq', 'article', 'question', 'glossary', 'page_config') then 'knowledge'
    when kind in ('brand', 'brand_asset') or scope = 'brand' then 'brands'
    when kind = 'promotion' then 'promotions'
    when kind in ('article', 'question', 'glossary') or kind in ('faq', 'section', 'contact') and scope is distinct from 'project' then 'knowledge'
    else 'projects'
  end;
  perform hub.require_permission(tab, level);
  tabs := array[tab];
  if kind = 'promotion' then perform hub.promotion_scope_access((row_data->>'id')::uuid, level); end if;
  if kind in ('section', 'contact') then perform hub.content_scope_access(scope, row_data->>'scope_id', level); end if;
  project := case when kind = 'project' then (row_data->>'id')::uuid else (row_data->>'project_id')::uuid end;
  if project is not null and not exists (select 1 from hub.projects where id = project and deleted_at is null) then
    raise exception 'Content not found' using errcode = 'P0002';
  end if;
  if kind in ('project_asset', 'brand_asset', 'type_asset', 'asset_context') then
    perform hub.require_asset_access((row_data->>'asset_id')::uuid);
  end if;
  if kind in ('asset_context', 'media_target') and not hub.media_target(project, row_data->>'target_type', row_data->>'target_key', level) then
    raise exception 'Content target is unavailable' using errcode = '42501';
  end if;
  if kind in ('model', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'progress') then
    row_data := row_data || jsonb_build_object('_form_updated_at', (select updated_at from hub.projects where id = project));
  end if;
  perform hub.require_content_source(table_name, row_data, tab, level);
  return row_data || jsonb_build_object('_tab', tab, '_tabs', tabs,
    '_staged_values', case when materialize then hub.content_workflow_staged_values(kind, row_data) else '{}'::jsonb end);
exception
  when no_data_found or invalid_text_representation then
    raise exception 'Content not found' using errcode = 'P0002';
end $function$;

-- Materialized source for kinds whose guards reduce to a per-call grant.
create or replace function hub.content_workflow_source_fast(kind text, row_data jsonb, tab text)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  material jsonb := row_data;
begin
  if kind in ('model', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'progress') then
    material := material || jsonb_build_object('_form_updated_at', (select p.updated_at from hub.projects p where p.id = (row_data->>'project_id')::uuid));
  end if;
  return material || jsonb_build_object('_tab', tab, '_tabs', array[tab],
    '_staged_values', case when kind in ('project', 'fact', 'building', 'disclosure') then hub.content_workflow_staged_values(kind, material) else '{}'::jsonb end);
end $function$;

-- ============================================================================
-- D2. One-pass inventory item: hub.content_workflow_read_core(include_history
--     => false) + the label/target of hub.publication_workflow_descriptor, with
--     a single loaded source, a single version lookup and a single history
--     context lookup. Returns null when the item is not included.
-- ============================================================================
create or replace function hub.content_workflow_inventory_item(kind text, identity jsonb, value jsonb, level text, ref text, scope_phase text,
  grants jsonb, latest_reviews jsonb, in_review_set jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  source jsonb;
  version jsonb;
  state text;
  old_values jsonb;
  new_values jsonb;
  drift boolean;
  may_approve boolean := false;
  may_edit boolean := false;
  may_submit boolean := false;
  authors uuid[] := '{}';
  current_actor uuid := hub.permission_actor();
  fast boolean := false;
  tab text;
  scope text;
  exposure jsonb;
  ev text;
  c jsonb;
  context jsonb;
  target jsonb;
  exp_target jsonb;
  label jsonb;
begin
  if value is null or value = 'null'::jsonb or value->>'deleted_at' is not null then return null; end if;
  scope := case when kind = 'section' then hub.section_scope_kind(value->>'scope_type', value->>'section_key') else value->>'scope_type' end;
  tab := case
    when kind in ('faq', 'article', 'question', 'glossary', 'page_config') then 'knowledge'
    when kind in ('brand', 'brand_asset') or scope = 'brand' then 'brands'
    when kind = 'promotion' then 'promotions'
    when kind in ('article', 'question', 'glossary') or kind in ('faq', 'section', 'contact') and scope is distinct from 'project' then 'knowledge'
    else 'projects'
  end;
  -- For project-scoped kinds every view/edit/approve guard reduces to the caller's
  -- tab bit plus the phase project's scope (hub.content_project_allowed), which the
  -- caller resolved once per call. Everything else runs the real dispatcher.
  fast := tab in ('projects', 'brands') and grants ? tab and (
    kind in ('project', 'model', 'fact', 'building', 'facility', 'feature', 'place', 'selling_point', 'unit_type', 'price',
      'disclosure', 'sales_term', 'programme', 'progress', 'solar', 'media_link', 'brand')
    or kind = 'contact' and scope = 'project'
    or kind = 'section' and scope = 'project' and (value->>'section_key' is not null or value->>'candidate_id' is null));
  if fast then
    if not coalesce((grants->tab->>'view')::boolean, false) then return null; end if;
    source := hub.content_workflow_source_fast(kind, value, tab);
  elsif kind = 'faq' and coalesce((grants->'knowledge'->>'view')::boolean, false) then
    source := hub.content_workflow_source_fast(kind, value, tab);
  else
    begin
      if kind = 'asset' then source := hub.content_workflow_source(kind, identity, 'view');
      else source := hub.content_workflow_guard_loaded(kind, value, 'view', true); end if;
    exception when insufficient_privilege or no_data_found then return null;
    end;
  end if;
  if kind in ('faq', 'section', 'article', 'selling_point', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'progress', 'question', 'promotion') then
    version := hub.content_workflow_version(kind, identity, source);
  else
    version := latest_reviews->(kind || ':' || identity::text);
  end if;
  old_values := coalesce(nullif(version#>'{payload,_staged_values}', 'null'), nullif(version->'staged_evidence', 'null'), '{}') - '_disclosure_sources';
  new_values := case
    when kind = 'disclosure' and version is not null then
      hub.content_workflow_staged_values(kind, source || jsonb_build_object('_disclosure_sources', version#>'{staged_evidence,_disclosure_sources}'))
    else coalesce(source->'_staged_values', '{}')
  end - '_disclosure_sources';
  drift := old_values is distinct from new_values or version->>'staged_invalidated_at' is not null;
  state := upper(coalesce(
    case when kind = 'question' and source->>'review_state' in ('IN_REVIEW', 'RETURNED') then source->>'review_state' end,
    version->>'state',
    case when kind = 'question' then case source->>'status' when 'approved' then 'APPROVED' when 'retired' then 'WITHDRAWN' else 'DRAFT' end end,
    'DRAFT'
  ));
  if upper(coalesce(version->>'state', '')) <> 'IN_REVIEW' and version ? 'source_hash'
     and version->>'source_hash' is distinct from hub.web_hash(hub.content_workflow_payload(kind, source - '_tab')) then
    state := 'DRAFT';
  end if;

  if state = 'IN_REVIEW' and kind <> 'promotion' and not drift then
    if fast then
      may_approve := coalesce((grants->tab->>'approve')::boolean, false);
    elsif kind = 'faq' and coalesce((grants->'knowledge'->>'approve')::boolean, false) then
      may_approve := true;
    else
      begin
        if kind = 'asset' then perform hub.content_workflow_source(kind, identity, 'approve');
        else perform hub.content_workflow_guard_loaded(kind, value, 'approve', false); end if;
        may_approve := true;
      exception when insufficient_privilege or no_data_found then may_approve := false;
      end;
    end if;
    if may_approve then
      authors := case
        when kind = 'selling_point' then hub.content_workflow_authors(kind, identity, source)
        when version ? 'editors' then array(select jsonb_array_elements_text(version->'editors')::uuid)
        else hub.content_workflow_authors(kind, identity, source)
      end;
    end if;
  end if;
  if kind = 'promotion' or not (state = 'DRAFT' or (version is not null and drift) or may_approve) then return null; end if;
  if fast then
    may_edit := coalesce((grants->tab->>'edit')::boolean, false);
  elsif kind = 'faq' and coalesce((grants->'knowledge'->>'edit')::boolean, false) then
    may_edit := true;
  else
    begin
      if kind = 'asset' then perform hub.content_workflow_source(kind, identity, 'edit');
      else perform hub.content_workflow_guard_loaded(kind, value, 'edit', false); end if;
      may_edit := true;
    exception when insufficient_privilege or no_data_found then may_edit := false;
    end;
  end if;
  may_submit := may_edit and case
    when kind in ('faq', 'section', 'article', 'selling_point') then state = 'DRAFT'
    when kind = 'question' then source->>'status' = 'proposed' and source->>'review_state' <> 'IN_REVIEW'
    when kind = 'unit_type' then source->>'status' = 'draft'
    when kind in ('price', 'disclosure', 'sales_term', 'programme', 'progress') then source->>'state' = 'draft'
    else (state <> 'APPROVED' or drift) and not (in_review_set ? (kind || ':' || identity::text))
  end;
  if not coalesce(may_submit, false) and not may_approve then return null; end if;
  if not may_approve and not (may_submit and (state = 'DRAFT' or drift)) then return null; end if;

  if kind in ('project_asset', 'brand_asset', 'type_asset', 'media_target', 'asset', 'asset_context', 'media_link') then
    exposure := hub.content_exposure(kind, source, case when kind in ('faq', 'section', 'article') then version end);
  else
    ev := coalesce(version->>'ai_exposure', version#>>'{metadata,ai_exposure}', version#>>'{payload,ai_exposure}', source->>'ai_exposure');
    exposure := jsonb_build_object('ai_exposure', case when ev in ('open', 'web_only', 'internal') then ev end,
      'exposure_policy', case when ev in ('open', 'web_only', 'internal') then 'stored' else 'source' end, 'exposure_editor', null);
  end if;

  -- hub.publication_workflow_descriptor with the source/version already in hand.
  label := null; target := null;
  begin
    select x into c from hub.workspace_history_contexts('hub' || hub.content_workflow_table(kind), source) x limit 1;
    context := hub.publication_task_context_for(c, kind, source);
    target := c->'target';
    if target is not null then
      target := target || coalesce(context, '{}') || jsonb_build_object('tab', case
        when kind = 'faq' then 'faq' when kind in ('unit_type', 'price', 'model') then 'unit-types'
        when kind in ('asset', 'project_asset', 'brand_asset', 'type_asset', 'asset_context', 'media_link', 'media_target') then 'media'
        else 'data' end);
    end if;
    target := target || jsonb_strip_nulls(jsonb_build_object('version', coalesce(version->>'id', version->>'revision'),
      'unit_type', case when kind = 'unit_type' then source->>'public_commercial_type_id' else context->>'unit_type' end,
      'article', case when kind = 'article' then source->>'id' end, 'promotion', case when kind = 'promotion' then source->>'id' end));
    if kind = 'faq' then
      select question_template into label from hub.faq_questions where question_key = source->>'question_key';
    elsif kind = 'question' then label := source->'question_template';
    elsif kind = 'glossary' then label := source->'term';
    elsif kind = 'facility' then select jsonb_build_object('th', name_th, 'en', name_en) into label from hub.facility_taxonomy where code = source->>'facility_code';
    elsif kind = 'feature' then select f.label into label from hub.feature_catalog f where code = source->>'feature_code';
    elsif kind = 'price' then label := source->'display_text';
    elsif kind in ('project_asset', 'brand_asset', 'type_asset', 'asset_context') then
      select jsonb_build_object('th', a.original_filename) into label from hub.assets a where id = (source->>'asset_id')::uuid;
    elsif kind = 'media_target' then select m.title into label from hub.media_links m where id = (source->>'media_link_id')::uuid;
    elsif kind = 'fact' then select f.label into label from hub.field_catalog f where f.field_key = source->>'fact_key';
    elsif kind = 'section' then select f.label into label from hub.field_catalog f where f.field_key = source->>'section_key';
    end if;
    label := coalesce(nullif(label, 'null'), nullif(source->'public_name', 'null'), nullif(source->'label', 'null'), nullif(source->'title', 'null'), nullif(source->'name', 'null'), nullif(version->'title', 'null'));
    if jsonb_typeof(label) = 'string' then label := jsonb_build_object('th', label#>>'{}'); end if;
    if jsonb_typeof(label) is distinct from 'object' or coalesce(nullif(label->>'th', ''), nullif(label->>'en', '')) is null then
      label := jsonb_build_object('th', coalesce(source->>'original_filename', source->>'url', source->>'public_project_id', source->>'public_brand_id', source->>'public_commercial_type_id',
        source->>'question_key', source->>'term_key', source->>'field_key', source->>'fact_key', source->>'facility_code', source->>'section_key', source->>'code', c#>>'{name,th}', c#>>'{name,en}', kind));
    end if;
  exception when insufficient_privilege or no_data_found then
    label := null; target := null;
  end;
  exp_target := nullif(target, 'null'::jsonb) - 'version' || jsonb_build_object('field', 'ai_exposure');
  if target is not null and target <> 'null'::jsonb then
    target := target || jsonb_build_object('level', level, 'id', ref, 'phase', scope_phase);
  end if;

  return exposure || jsonb_build_object(
    'kind', kind, 'identity', identity,
    'expected_hash', hub.content_workflow_hash(source),
    'source_revision', case kind when 'asset' then source->'media_revision' when 'promotion' then source->'draft_revision' else source->'revision' end,
    'source_updated_at', case when kind in ('model', 'unit_type', 'price', 'disclosure', 'sales_term', 'programme', 'progress') then source->'_form_updated_at' else source->'updated_at' end,
    'ai_exposure', exposure->'ai_exposure', 'exposure_policy', exposure->'exposure_policy', 'exposure_editor', exposure->'exposure_editor',
    'exposure_target', exp_target,
    'state', state, 'can_submit', not may_approve and coalesce(may_submit, false), 'can_edit', may_edit,
    'source_tab', source->>'_tab', 'source_tabs', source->'_tabs',
    'can_approve', may_approve, 'approval_requires_reason', may_approve and coalesce(current_actor = any(authors), false),
    'self_approval', coalesce(version->'self_approval', 'false'::jsonb),
    'label', label, 'target', target, 'href', null
  );
end $function$;

-- ============================================================================
-- D3. hub.publication_task_context split: the first history context is resolved
--     by the caller, the projection stays byte-for-byte the same.
-- ============================================================================
create or replace function hub.publication_task_context_for(c jsonb, kind text, source jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare context jsonb;tab text;field text;begin
  if c is null then return null; end if;
  context := hub.workspace_context(c->>'kind', c->>'ref');
  tab := case kind when 'question' then 'bank' when 'glossary' then 'glossary' when 'section' then 'narrative'
   when 'selling_point' then 'narrative' when 'contact' then 'contacts' when 'fact' then 'facts' when 'building' then 'buildings'
   when 'facility' then 'facilities' when 'feature' then 'features' when 'solar' then 'features' when 'place' then 'nearby'
   when 'asset' then 'media' when 'project_asset' then 'media' when 'brand_asset' then 'media' when 'type_asset' then 'media'
   when 'asset_context' then 'media' when 'media_link' then 'media' when 'media_target' then 'media'
   when 'model' then 'unit-types' when 'page_config' then 'publication' else 'overview' end;
  field := case kind when 'question' then 'faq_question.question_template' when 'glossary' then 'glossary.term'
   when 'section' then source->>'section_key' when 'selling_point' then 'selling_point.title'
   when 'contact' then 'contact.value' when 'fact' then source->>'fact_key' when 'building' then 'building.name'
   when 'facility' then 'facility.display_name' when 'feature' then 'feature.description' when 'solar' then 'solar_estimate.usage_profile'
   when 'place' then 'place.name' when 'asset' then 'asset.'||coalesce(source->>'media_category','metadata')
   when 'page_config' then 'page.url' when 'model' then 'model.public_name' when 'project' then 'project.public_name' when 'brand' then 'brand.public_name' end;
  return context || jsonb_strip_nulls(jsonb_build_object('tab', tab, 'field', field, 'kind', kind,
   'item', coalesce(source->>'id', source->>'point_key', source->>'question_key', source->>'term_key', source->>'building_key', source->>'facility_code'),
   'section', case when kind in ('asset', 'asset_context') then 'upload'
    when kind in ('project_asset', 'brand_asset', 'type_asset') then 'canonical'
    when kind in ('media_link', 'media_target') then 'clips' else source->>'section_key' end,
   'asset_id', case when kind = 'asset' then source->>'id' when kind in ('asset_context', 'project_asset', 'brand_asset', 'type_asset') then source->>'asset_id' end,
   'media_role', case when kind in ('project_asset', 'brand_asset', 'type_asset') then source->>'asset_role' end,
   'question', source->>'question_key', 'term', source->>'term_key', 'building', source->>'building_key',
   'grain', source->>'grain', 'facility', source->>'facility_code', 'media_category', source->>'media_category', 'usage', coalesce(source->>'usage', source->>'asset_role'),
   'target_type', source->>'target_type', 'target_key', source->>'target_key', 'floor_from', source->'floor_from', 'floor_to', source->'floor_to',
   'binding', case when kind in ('project_asset', 'brand_asset', 'type_asset', 'asset_context', 'media_target') then source->>'id' end,
   'unit_type', (select public_commercial_type_id from hub.commercial_types where id = (source->>'commercial_type_id')::uuid and deleted_at is null),
   'page', source->>'page_key'));
end $function$;

create or replace function hub.publication_task_context(kind text, source jsonb)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare c jsonb;begin
  select value into c from hub.workspace_history_contexts('hub' || hub.content_workflow_table(kind), source) value limit 1;
  return hub.publication_task_context_for(c, kind, source);
end $function$;

-- ============================================================================
-- D4. hub.content_workflow_items: same validation, candidates, cursor and item
--     fields (0104); every item is resolved in one pass.
-- ============================================================================
create or replace function hub.content_workflow_items(level text, ref text, phase text default null::text, after_key text default null::text, page_size integer default 50)
returns jsonb
language plpgsql
stable security definer
set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  p hub.projects;
  brand uuid;
  unit_id uuid;
  source_view boolean := false;
  project_view boolean := false;
  faq_scope jsonb;
  scope_phase text;
  scope_ref text := ref;
  item record;
  entry jsonb;
  items jsonb := '[]';
  cursor jsonb;
  after_item text;
  last_item text;
  has_more boolean := false;
  grants jsonb;
  latest_reviews jsonb;
  in_review_set jsonb;
begin
  if level is null or level not in ('corporate', 'business', 'brand', 'project', 'programme', 'project_group', 'unit_type')
     or ref is null or length(ref) not between 1 and 200 or page_size is null or page_size not between 1 and 100
     or length(coalesce(phase, '')) > 200 or length(coalesce(after_key, '')) > 8192
     or phase is not null and level not in ('project', 'unit_type') then
    raise exception 'Invalid saved-item query' using errcode = '23514';
  end if;
  source_view := hub.content_scope_allowed(level, ref, 'view');
  if source_view and level in ('project', 'unit_type') then p := hub.workspace_phase(level, ref, phase); end if;
  begin
    faq_scope := hub.workspace_faq_scope_access(level, ref, phase, 'view');
  exception when insufficient_privilege or no_data_found then faq_scope := null;
  end;
  if not source_view and faq_scope is null then perform hub.content_scope_access(level, ref, 'view'); end if;
  if p.id is null and level in ('project', 'unit_type') and faq_scope is not null then
    select * into p from hub.projects where id = (faq_scope#>>'{selected,id}')::uuid;
  end if;
  if level in ('project', 'unit_type') then
    if p.id is null then raise exception 'Saved-item phase not found' using errcode = 'P0002'; end if;
    scope_phase := p.rem_project_id;
    project_view := hub.content_scope_allowed('project', p.public_project_id, 'view');
  end if;
  if level = 'project' then scope_ref := p.public_project_id;
  elsif level = 'brand' then select id into brand from hub.brands where public_brand_id = ref and deleted_at is null;
  elsif level = 'unit_type' then select id into unit_id from hub.commercial_types where id::text = ref and project_id = p.id and deleted_at is null;
  end if;
  if after_key is not null then
    begin
      cursor := convert_from(decode(after_key, 'hex'), 'UTF8')::jsonb;
    exception when data_exception then raise exception 'Invalid saved-item cursor' using errcode = '23514';
    end;
    if jsonb_typeof(cursor) is distinct from 'object' or cursor - array['level', 'ref', 'phase', 'key'] <> '{}'
       or cursor->>'level' is distinct from level or cursor->>'ref' is distinct from ref
       or cursor->>'phase' is distinct from scope_phase or jsonb_typeof(cursor->'key') is distinct from 'string'
       or length(cursor->>'key') not between 1 and 800 then
      raise exception 'Saved-item cursor belongs to another scope' using errcode = '23514';
    end if;
    after_item := cursor->>'key';
  end if;

  -- Per-call grants (hub.can + the exact hub.content_project_allowed /
  -- hub.content_project_set_allowed predicates the per-row guards would run).
  perform hub.content_scope_lock();
  grants := jsonb_build_object('knowledge', jsonb_build_object(
    'view', hub.content_unrestricted('knowledge', 'view'), 'edit', hub.content_unrestricted('knowledge', 'edit'), 'approve', hub.content_unrestricted('knowledge', 'approve')));
  if level in ('project', 'unit_type') then
    grants := grants || jsonb_build_object('projects', jsonb_build_object(
      'view', hub.can('projects', 'view') and hub.content_project_allowed('projects', 'view', p.rem_project_id),
      'edit', hub.can('projects', 'edit') and hub.content_project_allowed('projects', 'edit', p.rem_project_id),
      'approve', hub.can('projects', 'approve') and hub.content_project_allowed('projects', 'approve', p.rem_project_id)));
  elsif level = 'brand' then
    grants := grants || jsonb_build_object('brands', jsonb_build_object(
      'view', hub.can('brands', 'view') and hub.content_project_set_allowed('brands', 'view', hub.content_scope_projects('brand', ref), false),
      'edit', hub.can('brands', 'edit') and hub.content_project_set_allowed('brands', 'edit', hub.content_scope_projects('brand', ref), false),
      'approve', hub.can('brands', 'approve') and hub.content_project_set_allowed('brands', 'approve', hub.content_scope_projects('brand', ref), false)));
  end if;
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) into latest_reviews from (
    select distinct on (cv.kind, cv.identity) cv.kind || ':' || cv.identity::text as k, to_jsonb(cv) as v
    from hub.content_review_versions cv order by cv.kind, cv.identity, cv.version_no desc
  ) x;
  select coalesce(jsonb_object_agg(cv.kind || ':' || cv.identity::text, true), '{}'::jsonb) into in_review_set
  from hub.content_review_versions cv where cv.state = 'IN_REVIEW';

  for item in
    with own_bindings as materialized (
      select 'project_asset'::text kind, to_jsonb(a) value, a.asset_id from hub.entity_assets a
      where project_view and level = 'project' and a.project_id = p.id and a.deleted_at is null
      union all select 'type_asset', to_jsonb(a), a.asset_id from hub.commercial_type_assets a
      where project_view and a.project_id = p.id and a.deleted_at is null and (level = 'project' or level = 'unit_type' and a.commercial_type_id = unit_id)
      union all select 'asset_context', to_jsonb(a), a.asset_id from hub.asset_links a
      where project_view and a.project_id = p.id and a.deleted_at is null and (level = 'project' or level = 'unit_type' and a.target_type = 'commercial_type' and a.target_key = unit_id::text)
      union all select 'brand_asset', to_jsonb(a), a.asset_id from hub.brand_assets a
      where source_view and level = 'brand' and a.brand_id = brand and a.deleted_at is null
    ), own_clips as materialized (
      select m.* from hub.media_links m
      where project_view and m.project_id = p.id and m.state <> 'WITHDRAWN'
        and (level = 'project' or level = 'unit_type' and exists (
          select 1 from hub.media_link_targets t where t.media_link_id = m.id and t.target_type = 'commercial_type' and t.target_key = unit_id::text
        ))
    ), own_asset_ids as (
      select asset_id from own_bindings where asset_id is not null
      union
      select thumbnail_asset_id as asset_id from own_clips where thumbnail_asset_id is not null
    ), candidates as (
      select 'project'::text kind, to_jsonb(x) value from hub.projects x where project_view and level = 'project' and x.id = p.id and x.deleted_at is null
      union all select 'brand', to_jsonb(x) from hub.brands x where source_view and level = 'brand' and x.id = brand and x.deleted_at is null
      union all select 'model', to_jsonb(x) from hub.model_types x where project_view and level = 'project' and x.project_id = p.id and x.deleted_at is null and x.match_status <> 'REJECTED'
      union all select 'section', to_jsonb(x) from hub.content_sections x where source_view
        and (x.scope_type = level or level = 'project_group' and x.scope_type = 'rem_project_group') and x.scope_id = scope_ref
      union all select 'contact', to_jsonb(x) from hub.contacts x where source_view and x.scope_type = level and x.scope_id = scope_ref
      union all select 'faq', to_jsonb(x) from hub.faqs x where faq_scope is not null
        and (x.scope_type = level or level = 'project_group' and x.scope_type = 'rem_project_group')
        and x.scope_id = case when level = 'project' then p.rem_project_id else ref end
      union all select 'selling_point', to_jsonb(x) from (
        select distinct on (point_key) * from hub.project_selling_points
        where project_view and level = 'project' and project_id = p.id order by point_key, revision desc
      ) x
      union all select 'fact', to_jsonb(x) from hub.project_facts x where project_view and level = 'project' and x.project_id = p.id
      union all select 'building', to_jsonb(x) from hub.project_buildings x where project_view and level = 'project' and x.project_id = p.id
      union all select 'facility', to_jsonb(x) from hub.project_facilities x where project_view and level = 'project' and x.project_id = p.id
      union all select 'feature', to_jsonb(x) from hub.project_features x where project_view and level = 'project' and x.project_id = p.id
      union all select 'place', to_jsonb(x) from hub.project_places x where project_view and level = 'project' and x.project_id = p.id
      union all select 'solar', to_jsonb(x) from hub.solar_estimates x where project_view and level = 'project' and x.project_id = p.id and x.state <> 'withdrawn'
      union all select 'unit_type', to_jsonb(x) from hub.commercial_types x where project_view and x.project_id = p.id and x.deleted_at is null
        and (level = 'project' or level = 'unit_type' and x.id = unit_id)
      union all select 'price', to_jsonb(x) from hub.project_prices x where project_view and x.project_id = p.id
        and (level = 'project' or level = 'unit_type' and x.commercial_type_id = unit_id)
      union all select 'disclosure', to_jsonb(x) from hub.project_disclosures x where project_view and level = 'project' and x.project_id = p.id
      union all select 'sales_term', to_jsonb(x) from hub.project_sales_terms x where project_view and level = 'project' and x.project_id = p.id
      union all select 'programme', to_jsonb(x) from hub.project_programmes x where project_view and level = 'project' and x.project_id = p.id
      union all select 'progress', to_jsonb(x) from hub.project_progress x where project_view and level = 'project' and x.project_id = p.id
      union all select kind, value from own_bindings
      union all select 'asset', to_jsonb(x) from own_asset_ids ids join hub.assets x on x.id = ids.asset_id where x.deleted_at is null
      union all select 'media_link', to_jsonb(x) from own_clips x
      union all select 'media_target', to_jsonb(x) from hub.media_link_targets x join own_clips m on m.id = x.media_link_id
        where level = 'project' or level = 'unit_type' and x.target_type = 'commercial_type' and x.target_key = unit_id::text
    ), identified as (
      select kind, hub.content_workflow_identity(kind, value) identity, value from candidates
    ) select kind, identity, value, kind || ':' || identity::text key from identified order by key
  loop
    if after_item is not null and item.key <= after_item then continue; end if;
    begin
      entry := hub.content_workflow_inventory_item(item.kind, item.identity, item.value, level, ref, scope_phase, grants, latest_reviews, in_review_set);
    exception when insufficient_privilege or no_data_found then entry := null;
    end;
    if entry is null then continue; end if;
    if jsonb_array_length(items) = page_size then has_more := true; exit; end if;
    items := items || jsonb_build_array(entry);
    last_item := item.key;
  end loop;

  return jsonb_build_object(
    'scope', jsonb_build_object('level', level, 'id', ref, 'phase', scope_phase),
    'items', items,
    'next_cursor', case when has_more then encode(convert_to(jsonb_build_object('level', level, 'ref', ref, 'phase', scope_phase, 'key', last_item)::text, 'UTF8'), 'hex') end
  );
end $function$;

-- ============================================================================
-- E1. hub.workspace_page's commercial records: same records, order, states and
--     readiness items as hub.project_commercial_workspace, without building
--     version histories and translation lists the page never reads.
-- ============================================================================
create or replace function hub.project_commercial_records_set(public_id text)
returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  p hub.projects;
  today date := (current_timestamp at time zone 'Asia/Bangkok')::date;
  items jsonb := '{}';
  rows jsonb;
begin
  perform hub.content_scope_access('project', public_id, 'view');
  perform hub.require_permission('projects', 'view');
  select * into p from hub.projects where public_project_id = public_id and deleted_at is null;
  if not found then raise exception 'Project not found' using errcode = 'P0002'; end if;

  execute $sql$
    with rec as (
      select c.id, c.state, c.created_at, to_jsonb(c) as row_data from hub.project_disclosures c where c.project_id = $1
    ), snap as (
      select r.*, (select jsonb_object_agg(e.key, e.value) from jsonb_each(r.row_data) e
        where e.key = any(hub.project_commercial_fields('disclosures') || array['public_content_id'])) as body
      from rec r
    ), cmp as (
      select hub.project_disclosure_comparison($1) as v
    ), field_items as (
      select s.id, f.field_key, f.label,
        (f.required_for->>'all' = 'required' or nullif(btrim(s.body#>>array[split_part(f.field_key, '.', 2), 'th']), '') is not null) as required,
        hub.translation_complete('disclosure', s.id::text, f.field_key, s.body->split_part(f.field_key, '.', 2)) as complete
      from snap s cross join hub.field_catalog f
      where f.entity = 'disclosure' and f.status = 'active' and 'en' = any(f.locales_required)
    ), comparison_items as (
      select s.id, k.key, s.body, c.v as cmp
      from snap s cross join cmp c cross join lateral (values ('land_area_sqwah'), ('unit_total'), ('building_count')) k(key)
    ), comparison_ready as (
      select ci.id, ci.key, ci.body,
        (ci.body->>ci.key is not null and ci.cmp->>ci.key is not null and (ci.body->>ci.key)::numeric = (ci.cmp->>ci.key)::numeric
          and (ci.key <> 'unit_total' or ci.cmp->>'building_units' is null or (ci.body->>ci.key)::numeric = (ci.cmp->>'building_units')::numeric)) as complete
      from comparison_items ci
    ), all_items as (
      select id, 0 as ord, row_number() over () as seq,
        jsonb_build_object('field_key', field_key, 'label', label, 'complete', coalesce(not required or complete, false)) as item
      from field_items
      union all
      select id, 1, 1, jsonb_build_object('field_key', 'disclosure.'||key,
        'label', jsonb_build_object('th', case key when 'land_area_sqwah' then 'พื้นที่ตรงกับข้อเท็จจริง' when 'unit_total' then 'จำนวนยูนิตตรงกับข้อเท็จจริงและอาคาร' else 'จำนวนอาคารตรงกับทะเบียนอาคาร' end),
        'complete', body->>key is not null and (coalesce(complete, false) or nullif(btrim(body->>'override_reason'), '') is not null),
        'mismatch', not coalesce(complete, false))
      from comparison_ready
      union all
      select id, 2, 1, jsonb_build_object('field_key', 'disclosure.details', 'label', '{"th":"ข้อมูลตามกฎหมายครบถ้วน"}'::jsonb, 'complete', coalesce(
        body->>'registered_capital' is not null and body->>'paid_capital' is not null and jsonb_array_length(body->'title_deeds') > 0 and jsonb_array_length(body->'land_numbers') > 0
        and body->>'encumbrance' is not null and (body->>'encumbrance' <> 'mortgage' or nullif(btrim(body#>>'{bank,th}'), '') is not null)
        and body->>'eia_status' is not null and (body->>'eia_status' <> 'approved' or body->>'eia_approval_date' is not null)
        and body->>'construction_start_year' is not null and body->>'construction_completion_year' is not null, false))
      from snap
      union all
      select id, 3, 1, jsonb_build_object('field_key', 'disclosure.evidence', 'label', '{"th":"หลักฐานและการตรวจด้านกฎหมาย"}'::jsonb, 'complete', coalesce(
        (body->>'basis' = 'mkt_entered' or (body->>'legal_document_asset_id' is not null and nullif(btrim(body->>'legal_doc_ref'), '') is not null and body->>'legal_doc_date' is not null))
        and (body->>'basis' <> 'legal_approved' or (nullif(btrim(body->>'legal_reviewed_by'), '') is not null and body->>'legal_reviewed_at' is not null))
        and (body->>'legal_document_asset_id' is null or exists (select 1 from hub.assets a where a.id = (body->>'legal_document_asset_id')::uuid
          and a.media_category = 'legal_document' and a.deleted_at is null and a.ai_exposure = 'internal' and not a.marketing_publication)), false))
      from snap
    ), per_record as (
      select s.id, s.state, s.created_at,
        coalesce((select jsonb_agg(a.item order by a.ord, a.seq) from all_items a where a.id = s.id), '[]'::jsonb) as items
      from snap s
    )
    select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'state', pr.state, 'readiness', jsonb_build_object('items', pr.items,
      'ready', not exists (select 1 from jsonb_array_elements(pr.items) i where not coalesce((i->>'complete')::boolean, false))))
      order by pr.created_at, pr.id), '[]'::jsonb)
    from per_record pr
  $sql$ into rows using p.id;
  items := items || jsonb_build_object('disclosures', rows);

  execute $sql$
    with rec as (
      select c.id, c.state, c.created_at, to_jsonb(c) as row_data from hub.project_sales_terms c where c.project_id = $1
    ), snap as (
      select r.*, (select jsonb_object_agg(e.key, e.value) from jsonb_each(r.row_data) e
        where e.key = any(hub.project_commercial_fields('sales-terms') || array['public_content_id'])) as body
      from rec r
    ), field_items as (
      select s.id, f.field_key, f.label,
        (f.required_for->>'all' = 'required' or nullif(btrim(s.body#>>array[split_part(f.field_key, '.', 2), 'th']), '') is not null) as required,
        hub.translation_complete('sales_term', s.id::text, f.field_key, s.body->split_part(f.field_key, '.', 2)) as complete
      from snap s cross join hub.field_catalog f
      where f.entity = 'sales_term' and f.status = 'active' and 'en' = any(f.locales_required)
    ), all_items as (
      select id, 0 as ord, row_number() over () as seq,
        jsonb_build_object('field_key', field_key, 'label', label, 'complete', coalesce(not required or complete, false)) as item
      from field_items
      union all
      select id, 1, 1, jsonb_build_object('field_key', 'sales_term.validity', 'label', '{"th":"เงื่อนไขยังมีผลและระบุฐานค่างวด/อัตราดอกเบี้ย"}'::jsonb, 'complete', coalesce(
        coalesce(body->>'booking_fee', body->>'contract_fee', body->>'down_payment', body->>'installment_from', body->>'interest_rate') is not null
        and (body->>'valid_to')::date >= (current_timestamp at time zone 'Asia/Bangkok')::date
        and (body->>'installment_from' is null or nullif(btrim(body#>>'{installment_basis,th}'), '') is not null)
        and (body->>'interest_rate' is null or (nullif(btrim(body#>>'{rate_period,th}'), '') is not null and nullif(btrim(body#>>'{lender,th}'), '') is not null)), false))
      from snap
    ), per_record as (
      select s.id, s.state, s.created_at,
        coalesce((select jsonb_agg(a.item order by a.ord, a.seq) from all_items a where a.id = s.id), '[]'::jsonb) as items
      from snap s
    )
    select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'state', pr.state, 'readiness', jsonb_build_object('items', pr.items,
      'ready', not exists (select 1 from jsonb_array_elements(pr.items) i where not coalesce((i->>'complete')::boolean, false))))
      order by pr.created_at, pr.id), '[]'::jsonb)
    from per_record pr
  $sql$ into rows using p.id;
  items := items || jsonb_build_object('sales-terms', rows);

  execute $sql$
    with rec as (
      select c.id, c.state, c.created_at, to_jsonb(c) as row_data from hub.project_programmes c where c.project_id = $1
    ), snap as (
      select r.*, (select jsonb_object_agg(e.key, e.value) from jsonb_each(r.row_data) e
        where e.key = any(hub.project_commercial_fields('programmes') || array['public_content_id'])) as body
      from rec r
    ), field_items as (
      select s.id, f.field_key, f.label,
        (f.required_for->>'all' = 'required' or nullif(btrim(s.body#>>array[split_part(f.field_key, '.', 2), 'th']), '') is not null) as required,
        hub.translation_complete('programme', s.id::text, f.field_key, s.body->split_part(f.field_key, '.', 2)) as complete
      from snap s cross join hub.field_catalog f
      where f.entity = 'programme' and f.status = 'active' and 'en' = any(f.locales_required)
    ), all_items as (
      select id, 0 as ord, row_number() over () as seq,
        jsonb_build_object('field_key', field_key, 'label', label, 'complete', coalesce(not required or complete, false)) as item
      from field_items
      union all
      select id, 1, 1, jsonb_build_object('field_key', 'programme.as_of', 'label', '{"th":"ยืนยันการเข้าร่วมและวันที่ข้อมูล"}'::jsonb, 'complete', coalesce(
        body->>'participating' is not null and (body->>'as_of')::date <= (current_timestamp at time zone 'Asia/Bangkok')::date
        and (body->>'monthly_from' is null or ((body->>'participating')::boolean and nullif(btrim(body#>>'{basis,th}'), '') is not null)), false))
      from snap
    ), per_record as (
      select s.id, s.state, s.created_at,
        coalesce((select jsonb_agg(a.item order by a.ord, a.seq) from all_items a where a.id = s.id), '[]'::jsonb) as items
      from snap s
    )
    select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'state', pr.state, 'readiness', jsonb_build_object('items', pr.items,
      'ready', not exists (select 1 from jsonb_array_elements(pr.items) i where not coalesce((i->>'complete')::boolean, false))))
      order by pr.created_at, pr.id), '[]'::jsonb)
    from per_record pr
  $sql$ into rows using p.id;
  items := items || jsonb_build_object('programmes', rows);

  execute $sql$
    with rec as (
      select c.id, c.state, c.created_at, to_jsonb(c) as row_data from hub.project_progress c where c.project_id = $1
    ), snap as (
      select r.*, (select jsonb_object_agg(e.key, e.value) from jsonb_each(r.row_data) e
        where e.key = any(hub.project_commercial_fields('construction') || array['public_content_id'])) as body
      from rec r
    ), all_items as (
      select s.id, jsonb_build_object('field_key', 'construction_progress.as_of', 'label', '{"th":"วันที่ข้อมูลไม่อยู่ในอนาคต"}'::jsonb,
        'complete', (s.body->>'as_of')::date <= (current_timestamp at time zone 'Asia/Bangkok')::date) as item
      from snap s
    ), per_record as (
      select s.id, s.state, s.created_at, coalesce((select jsonb_agg(a.item) from all_items a where a.id = s.id), '[]'::jsonb) as items from snap s
    )
    select coalesce(jsonb_agg(jsonb_build_object('id', pr.id, 'state', pr.state, 'readiness', jsonb_build_object('items', pr.items,
      'ready', not exists (select 1 from jsonb_array_elements(pr.items) i where not coalesce((i->>'complete')::boolean, false))))
      order by pr.created_at, pr.id), '[]'::jsonb)
    from per_record pr
  $sql$ into rows using p.id;
  items := items || jsonb_build_object('construction', rows);

  return jsonb_build_object('project', jsonb_build_object('public_project_id', p.public_project_id, 'public_name', p.public_name, 'updated_at', p.updated_at),
    'records', items);
end $function$;

do $$ declare d text;begin
  d := replace(pg_get_functiondef('hub.workspace_page(text,text,text)'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d, 'jsonb_each(hub.project_commercial_workspace(p.public_project_id)->''records'')',
    'jsonb_each(hub.project_commercial_records_set(p.public_project_id))');
  execute d;
end $$;

-- ============================================================================
-- E2. hub.content_history: each candidate branch is read newest-first with a
--     bounded window (page_size * 4); the window deepens only while a truncated
--     branch could still hide a visible event above the page, so pages and
--     cursors match the unbounded scan.
-- ============================================================================
create or replace function hub.content_history(kind text, ref text, before_id bigint default null::bigint, page_size integer default 50)
returns jsonb
language plpgsql
stable security definer
set search_path to 'pg_catalog', 'pg_temp'
as $function$
declare
  rows jsonb := '[]'::jsonb;
  cand_ids bigint[] := '{}';
  stats jsonb := '{}'::jsonb;
  truncated boolean := false;
  cap integer;
  v_min bigint;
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

    cap := greatest(page_size * 4, 8);
    <<deepen_project>> loop
      with candidate_ids as (
        (select 1 as b, a.id from audit.change_log a
        where a.table_name = 'hub.projects' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_project_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 2, a.id from audit.change_log a
        where a.table_name = 'hub.projects' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_project_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 3, a.id from audit.change_log a
        where a.table_name = any(project_tables || array['hub.entity_versions'])
          and a.after_row ? 'project_id' and (a.after_row->>'project_id') = any(target_project_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 4, a.id from audit.change_log a
        where a.table_name = any(project_tables || array['hub.entity_versions'])
          and a.before_row ? 'project_id' and (a.before_row->>'project_id') = any(target_project_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 5, a.id from audit.change_log a
        where a.table_name = 'hub.entity_versions' and a.after_row @> '{"entity_type":"web_page"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 6, a.id from audit.change_log a
        where a.table_name = 'hub.entity_versions' and a.before_row @> '{"entity_type":"web_page"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 7, a.id from audit.change_log a
        where a.table_name = 'hub.assets' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 8, a.id from audit.change_log a
        where a.table_name = 'hub.assets' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 9, a.id from audit.change_log a
        where a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
          and a.after_row ? 'asset_id' and (a.after_row->>'asset_id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 10, a.id from audit.change_log a
        where a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
          and a.before_row ? 'asset_id' and (a.before_row->>'asset_id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 11, a.id from audit.change_log a
        where target_brand_id is not null and a.table_name = 'hub.brands'
          and a.after_row ? 'id' and (a.after_row->>'id') = target_brand_id::text
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 12, a.id from audit.change_log a
        where target_brand_id is not null and a.table_name = 'hub.brands'
          and a.before_row ? 'id' and (a.before_row->>'id') = target_brand_id::text
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 13, a.id from audit.change_log a
        where target_brand_id is not null and a.table_name in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
          and a.after_row @> jsonb_build_object('brand_id', target_brand_id::text)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 14, a.id from audit.change_log a
        where target_brand_id is not null and a.table_name in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
          and a.before_row @> jsonb_build_object('brand_id', target_brand_id::text)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 15, a.id from audit.change_log a
        where a.table_name = 'hub.contacts' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = any(target_public_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 16, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on a.table_name || '' = 'hub.contacts' and a.before_row @> jsonb_build_object('scope_id', pub_id)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 17, a.id from audit.change_log a
        where a.table_name = 'hub.content_sections' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_section_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 18, a.id from audit.change_log a
        where a.table_name = 'hub.content_sections' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_section_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 19, a.id from unnest(target_section_ids) sid
        join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.after_row @> jsonb_build_object('section_id', sid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 20, a.id from unnest(target_section_ids) sid
        join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.before_row @> jsonb_build_object('section_id', sid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 21, a.id from audit.change_log a
        where a.table_name = 'hub.faqs' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 22, a.id from audit.change_log a
        where a.table_name = 'hub.faqs' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 23, a.id from unnest(target_faq_ids) fid
        join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.after_row @> jsonb_build_object('faq_id', fid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 24, a.id from unnest(target_faq_ids) fid
        join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.before_row @> jsonb_build_object('faq_id', fid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 25, a.id from audit.change_log a
        where a.table_name = 'hub.content_gaps' and a.after_row ? 'project_id' and (a.after_row->>'project_id') = any(target_rem_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 26, a.id from audit.change_log a
        where a.table_name = 'hub.content_gaps' and a.before_row ? 'project_id' and (a.before_row->>'project_id') = any(target_rem_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 27, a.id from audit.change_log a
        where a.table_name = 'hub.content_translations' and a.after_row ? 'scope_id'
          and ((a.after_row->>'scope_id') = any(target_public_ids) or (target_brand_ref is not null and (a.after_row->>'scope_id') = target_brand_ref))
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 28, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('scope_id', pub_id)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 29, a.id from audit.change_log a
        where target_brand_ref is not null and a.table_name || '' = 'hub.content_translations'
          and a.before_row @> jsonb_build_object('scope_id', target_brand_ref)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 30, a.id from audit.change_log a
        where a.table_name = 'hub.content_translations' and a.after_row ? 'owner_key'
          and (a.after_row->>'owner_key') = any(target_section_ids || target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 31, a.id from unnest(target_section_ids || target_faq_ids) ok
        join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('owner_key', ok)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 32, a.id from audit.change_log a
        where a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"article"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 33, a.id from audit.change_log a
        where a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"article"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 34, a.id from unnest(target_review_item_ids) rid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.after_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 35, a.id from unnest(target_review_item_ids) rid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.before_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 36, a.id from unnest(target_project_ids) pid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.after_row @> jsonb_build_object('identity', jsonb_build_object('project_id', pid::text))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 37, a.id from unnest(target_project_ids) pid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.before_row @> jsonb_build_object('identity', jsonb_build_object('project_id', pid::text))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 38, a.id from audit.change_log a
        where has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and (a.after_row @> '{"kind":"page_config"}'::jsonb or a.after_row @> '{"kind":"article"}'::jsonb)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 39, a.id from audit.change_log a
        where cardinality(target_promo_ids) > 0
          and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.after_row ? 'id' and (a.after_row->>'id') = any(target_promo_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 40, a.id from audit.change_log a
        where cardinality(target_promo_ids) > 0
          and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.before_row ? 'id' and (a.before_row->>'id') = any(target_promo_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 41, a.id from unnest(target_promo_ids) prid
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.after_row @> jsonb_build_object('promotion_id', prid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 42, a.id from unnest(target_promo_ids) prid
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.before_row @> jsonb_build_object('promotion_id', prid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 43, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
          and a.after_row @> jsonb_build_object('payload', jsonb_build_object('target_project_ids', jsonb_build_array(pub_id)))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 44, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
          and a.before_row @> jsonb_build_object('payload', jsonb_build_object('target_project_ids', jsonb_build_array(pub_id)))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 45, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
          and a.after_row @> jsonb_build_object('resolved_project_ids', jsonb_build_array(pub_id))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 46, a.id from unnest(target_public_ids) pub_id
        join audit.change_log a on (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_versions')
          and a.before_row @> jsonb_build_object('resolved_project_ids', jsonb_build_array(pub_id))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 47, a.id from unnest(target_rem_ids) rem_id
        join audit.change_log a on (a.table_name || '') in ('hub.content_sections', 'hub.content_section_versions', 'hub.faqs', 'hub.faq_versions', 'hub.faq_sources')
          and a.after_row @> jsonb_build_object('applies_to_project_ids', jsonb_build_array(rem_id))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 48, a.id from unnest(target_rem_ids) rem_id
        join audit.change_log a on (a.table_name || '') in ('hub.content_sections', 'hub.content_section_versions', 'hub.faqs', 'hub.faq_versions', 'hub.faq_sources')
          and a.before_row @> jsonb_build_object('applies_to_project_ids', jsonb_build_array(rem_id))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 49, a.id from unnest(small_shared_tables) st(tname)
        join audit.change_log a on a.table_name = st.tname
        where before_id is null or a.id < before_id order by a.id desc limit cap)
      )
      select coalesce(array_agg(distinct c.id order by c.id desc), '{}'),
        coalesce(jsonb_object_agg(c.b::text, jsonb_build_object('n', c.n, 'min', c.min_id)), '{}')
      into cand_ids, stats
      from (select b, id, count(*) over (partition by b) as n, min(id) over (partition by b) as min_id from candidate_ids) c;

      rows := '[]'::jsonb;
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

      truncated := exists (select 1 from jsonb_each(stats) s where (s.value->>'n')::integer >= cap);
      exit deepen_project when not truncated or cap > 4096;
      if jsonb_array_length(rows) > page_size then
        v_min := (rows->(page_size - 1)->>'audit_id')::bigint;
        -- A truncated branch whose window stays above the page cannot hide anything.
        exit deepen_project when not exists (select 1 from jsonb_each(stats) s where (s.value->>'n')::integer >= cap and (s.value->>'min')::bigint >= v_min);
      end if;
      cap := cap * 4;
    end loop;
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

    cap := greatest(page_size * 4, 8);
    <<deepen_scope>> loop
      with candidate_ids as (
        (select 1 as b, a.id from audit.change_log a
        where kind = 'brand' and target_brand_id is not null and a.table_name = 'hub.brands'
          and a.after_row ? 'id' and (a.after_row->>'id') = target_brand_id::text
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 2, a.id from audit.change_log a
        where kind = 'brand' and target_brand_id is not null and a.table_name = 'hub.brands'
          and a.before_row ? 'id' and (a.before_row->>'id') = target_brand_id::text
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 3, a.id from audit.change_log a
        where kind = 'brand' and target_brand_id is not null and (a.table_name || '') in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
          and a.after_row @> jsonb_build_object('brand_id', target_brand_id::text)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 4, a.id from audit.change_log a
        where kind = 'brand' and target_brand_id is not null and (a.table_name || '') in ('hub.brand_versions', 'hub.brand_assets', 'hub.brand_business')
          and a.before_row @> jsonb_build_object('brand_id', target_brand_id::text)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 5, a.id from audit.change_log a
        where kind = 'brand' and a.table_name = 'hub.assets' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 6, a.id from audit.change_log a
        where kind = 'brand' and a.table_name = 'hub.assets' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 7, a.id from audit.change_log a
        where kind = 'brand' and a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
          and a.after_row ? 'asset_id' and (a.after_row->>'asset_id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 8, a.id from audit.change_log a
        where kind = 'brand' and a.table_name in ('hub.asset_media_tags', 'hub.knowledge_asset_links')
          and a.before_row ? 'asset_id' and (a.before_row->>'asset_id') = any(target_asset_id_texts)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 9, a.id from audit.change_log a
        where kind = 'business' and a.table_name in ('hub.businesses', 'hub.brand_business')
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 10, a.id from audit.change_log a
        where a.table_name = 'hub.contacts' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
          and (a.after_row->>'scope_type') = kind
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 11, a.id from audit.change_log a
        where a.table_name || '' = 'hub.contacts' and a.before_row @> jsonb_build_object('scope_type', kind, 'scope_id', ref)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 12, a.id from audit.change_log a
        where a.table_name = 'hub.content_sections' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_section_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 13, a.id from audit.change_log a
        where a.table_name = 'hub.content_sections' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_section_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 14, a.id from unnest(target_section_ids) sid
        join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.after_row @> jsonb_build_object('section_id', sid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 15, a.id from unnest(target_section_ids) sid
        join audit.change_log a on a.table_name || '' = 'hub.content_section_versions' and a.before_row @> jsonb_build_object('section_id', sid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 16, a.id from audit.change_log a
        where a.table_name = 'hub.content_sections' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 17, a.id from audit.change_log a
        where a.table_name || '' = 'hub.content_sections' and a.before_row @> jsonb_build_object('scope_id', ref)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 18, a.id from audit.change_log a
        where a.table_name = 'hub.faqs' and a.after_row ? 'id' and (a.after_row->>'id') = any(target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 19, a.id from audit.change_log a
        where a.table_name = 'hub.faqs' and a.before_row ? 'id' and (a.before_row->>'id') = any(target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 20, a.id from unnest(target_faq_ids) fid
        join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.after_row @> jsonb_build_object('faq_id', fid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 21, a.id from unnest(target_faq_ids) fid
        join audit.change_log a on (a.table_name || '') in ('hub.faq_versions', 'hub.faq_sources') and a.before_row @> jsonb_build_object('faq_id', fid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 22, a.id from audit.change_log a
        where a.table_name = 'hub.faqs' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 23, a.id from audit.change_log a
        where a.table_name || '' = 'hub.faqs' and a.before_row @> jsonb_build_object('scope_id', ref)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 24, a.id from audit.change_log a
        where kind = 'corporate' and a.table_name in ('hub.faq_questions', 'hub.faq_question_versions', 'hub.translation_glossary')
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 25, a.id from audit.change_log a
        where a.table_name = 'hub.content_translations' and a.after_row ? 'scope_id' and (a.after_row->>'scope_id') = ref
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 26, a.id from audit.change_log a
        where a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('scope_id', ref)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 27, a.id from audit.change_log a
        where a.table_name = 'hub.content_translations' and a.after_row ? 'owner_key'
          and (a.after_row->>'owner_key') = any(target_section_ids || target_faq_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 28, a.id from unnest(target_section_ids || target_faq_ids) ok
        join audit.change_log a on a.table_name || '' = 'hub.content_translations' and a.before_row @> jsonb_build_object('owner_key', ok)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 29, a.id from audit.change_log a
        where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"article"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 30, a.id from audit.change_log a
        where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"article"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 31, a.id from audit.change_log a
        where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.after_row @> '{"owner_type":"question"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 32, a.id from audit.change_log a
        where kind = 'corporate' and a.table_name || '' = 'hub.content_translations' and a.before_row @> '{"owner_type":"question"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 33, a.id from unnest(target_review_item_ids) rid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.after_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 34, a.id from unnest(target_review_item_ids) rid
        join audit.change_log a on has_review_audit and a.table_name || '' = 'hub.content_review_versions'
          and a.before_row @> jsonb_build_object('identity', jsonb_build_object('id', rid))
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 35, a.id from audit.change_log a
        where has_review_audit and kind = 'corporate' and a.table_name || '' = 'hub.content_review_versions'
          and (a.after_row @> '{"kind":"question"}'::jsonb or a.after_row @> '{"kind":"glossary"}'::jsonb
               or a.after_row @> '{"kind":"article"}'::jsonb or a.after_row @> '{"kind":"page_config"}'::jsonb)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 36, a.id from audit.change_log a
        where has_review_audit and kind <> 'corporate' and a.table_name || '' = 'hub.content_review_versions'
          and a.after_row @> '{"kind":"page_config"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 37, a.id from audit.change_log a
        where a.table_name || '' = 'hub.entity_versions' and a.after_row @> '{"entity_type":"web_page"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 38, a.id from audit.change_log a
        where a.table_name || '' = 'hub.entity_versions' and a.before_row @> '{"entity_type":"web_page"}'::jsonb
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 39, a.id from audit.change_log a
        where kind = 'brand' and cardinality(target_promo_ids) > 0
          and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.after_row ? 'id' and (a.after_row->>'id') = any(target_promo_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 40, a.id from audit.change_log a
        where kind = 'brand' and cardinality(target_promo_ids) > 0
          and a.table_name in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.before_row ? 'id' and (a.before_row->>'id') = any(target_promo_ids)
          and (before_id is null or a.id < before_id) order by a.id desc limit cap)
        union all (select 41, a.id from unnest(target_promo_ids) prid
        join audit.change_log a on kind = 'brand' and (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.after_row @> jsonb_build_object('promotion_id', prid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 42, a.id from unnest(target_promo_ids) prid
        join audit.change_log a on kind = 'brand' and (a.table_name || '') in ('hub.public_promotions', 'hub.promotion_reviews', 'hub.promotion_versions')
          and a.before_row @> jsonb_build_object('promotion_id', prid)
        where before_id is null or a.id < before_id order by a.id desc limit cap)
        union all (select 43, a.id from unnest(small_shared_tables) st(tname)
        join audit.change_log a on a.table_name = st.tname
        where before_id is null or a.id < before_id order by a.id desc limit cap)
      )
      select coalesce(array_agg(distinct c.id order by c.id desc), '{}'),
        coalesce(jsonb_object_agg(c.b::text, jsonb_build_object('n', c.n, 'min', c.min_id)), '{}')
      into cand_ids, stats
      from (select b, id, count(*) over (partition by b) as n, min(id) over (partition by b) as min_id from candidate_ids) c;

      rows := '[]'::jsonb;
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

      truncated := exists (select 1 from jsonb_each(stats) s where (s.value->>'n')::integer >= cap);
      exit deepen_scope when not truncated or cap > 4096;
      if jsonb_array_length(rows) > page_size then
        v_min := (rows->(page_size - 1)->>'audit_id')::bigint;
        exit deepen_scope when not exists (select 1 from jsonb_each(stats) s where (s.value->>'n')::integer >= cap and (s.value->>'min')::bigint >= v_min);
      end if;
      cap := cap * 4;
    end loop;
  end if;

  return jsonb_build_object(
    'items', case when jsonb_array_length(rows) > page_size then rows - (jsonb_array_length(rows) - 1) else rows end,
    'next_cursor', case when jsonb_array_length(rows) > page_size then rows->(page_size - 1)->>'audit_id' end
  );
end $function$;

-- ============================================================================
-- F. hub.workspace_home: same filters, payload, ordering and paging. The
--    per-project readiness, missing-fact, cover and brand loops become one
--    set-based call each; the project rows and task rows are unchanged.
-- ============================================================================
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
  visible jsonb;
  names jsonb := '{}'::jsonb;
  p record;
  r record;
  extras jsonb := '{}'::jsonb;
  e jsonb;
  item jsonb;
  readiness jsonb;
  readiness_map jsonb := '{}'::jsonb;
  content_map jsonb := '{}'::jsonb;
  media_map jsonb := '{}'::jsonb;
  brand_map jsonb := '{}'::jsonb;
  brand_list jsonb := '[]'::jsonb;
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
  project_uuids uuid[] := '{}';
  all_refs text[] := '{}';
  page_refs text[] := '{}';
  off_refs text[] := '{}';
  brand_refs text[] := '{}';
  cell_row record;
  cell record;
  key_row record;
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

  -- Every visible project (all pages), same join, filters and order as before.
  select coalesce(jsonb_agg(jsonb_build_object(
      'id', x.id, 'ref', x.public_project_id, 'name', x.public_name, 'rem_project_id', x.rem_project_id,
      'published', x.published_version_id is not null, 'brand_id', x.brand_id,
      'public_brand_id', b.public_brand_id, 'brand_name', b.public_name,
      'rem_bu_id', bu.rem_bu_id, 'rem_bu_code', bu.rem_bu_code, 'rem_bu_name', bu.rem_bu_name, 'source_snapshot_at', bu.source_snapshot_at)
      order by x.public_project_id), '[]'::jsonb)
  into visible
  from hub.content_project_rows('projects') x
  left join hub.content_brand_rows('brands') b on b.id = x.brand_id and (unr_brands or hub.content_scope_allowed('brand', b.public_brand_id, 'view'))
  left join hub.workspace_project_bu() bu on bu.project_id = x.id
  where x.deleted_at is null
    and (unr_projects or hub.content_scope_allowed('project', x.public_project_id, 'view'))
    and (bud is null or bu.rem_bu_id = bud)
    and (brand is null or b.public_brand_id = brand);

  total := jsonb_array_length(visible);
  select coalesce(array_agg(v.value->>'ref'), '{}'), coalesce(array_agg((v.value->>'id')::uuid), '{}'),
    coalesce(jsonb_object_agg(v.value->>'ref', v.value->'name'), '{}')
  into all_refs, project_uuids, names
  from jsonb_array_elements(visible) v(value);
  select coalesce(array_agg(v.value->>'ref') filter (where v.n - 1 >= page_offset and v.n - 1 < page_offset + page_size), '{}'),
    coalesce(array_agg(v.value->>'ref') filter (where v.n - 1 < page_offset or v.n - 1 >= page_offset + page_size), '{}')
  into page_refs, off_refs
  from jsonb_array_elements(visible) with ordinality v(value, n);

  -- Readiness: the page keeps the full Home projection (hub.workspace_project_readiness_set);
  -- off-page projects keep the required_missing summary of both former helpers.
  select coalesce(jsonb_object_agg(c.ref, c.readiness), '{}') into content_map from hub.project_content_readiness_set(all_refs) c;
  select coalesce(jsonb_object_agg(m.ref, m.required_missing), '{}') into media_map from hub.project_media_required_missing_set(off_refs) m;
  select coalesce(jsonb_object_agg(w.ref, w.readiness), '{}') into readiness_map from hub.workspace_project_readiness_set(page_refs) w;
  select coalesce(jsonb_object_agg(x.ref, x.extra), '{}') into extras from (
    select pr.public_project_id as ref, jsonb_build_object(
      'cover_image', (
        select jsonb_build_object('id', top_cand.id, 'public_url', top_cand.public_url)
        from (
          select cand.id, cand.public_url, row_number() over (order by cand.prio, cand.sec, cand.ord, cand.id) as rnk
          from (
            select a.id, a.public_url, case ea.asset_role when 'hero' then 1 else 2 end as prio, (not ea.is_primary)::int as sec, ea.display_order as ord
            from hub.entity_assets ea join hub.assets a on a.id = ea.asset_id
            where ea.project_id = pr.id and ea.model_id is null and ea.deleted_at is null and a.deleted_at is null
              and ea.asset_role in ('hero', 'thumbnail') and a.mime_type like 'image/%' and ea.media_category is distinct from 'legal_document'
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
            where al.project_id = pr.id and al.deleted_at is null and a.deleted_at is null
              and a.mime_type like 'image/%'
              and coalesce(a.media_category, '') not in ('floor_plan', 'unit_plan', 'map', 'master_plan', 'legal_document', 'promotion_ad')
          ) cand
          order by cand.prio, cand.sec, cand.ord, cand.id
          limit 3
        ) top_cand
        where hub.can_read_asset(top_cand.id)
        order by top_cand.rnk
        limit 1),
      'brand_logo', (
        select jsonb_build_object('id', a.id, 'public_url', a.public_url)
        from hub.brand_assets ba join hub.assets a on a.id = ba.asset_id
        where ba.brand_id = case when v.value->>'public_brand_id' is not null then (v.value->>'brand_id')::uuid end
          and ba.deleted_at is null and a.deleted_at is null and ba.asset_role = 'logo_primary' and ba.is_primary
          and a.mime_type like 'image/%' and hub.can_read_asset(a.id)
        limit 1),
      'unit_type_count', (select count(*) from hub.commercial_types ct where ct.project_id = pr.id and ct.deleted_at is null and ct.status <> 'withdrawn'),
      'faq_count', case when can_knowledge then (
        select count(*) from hub.faqs fq where fq.scope_type = 'project' and fq.scope_id = pr.rem_project_id and fq.state <> 'WITHDRAWN'
      ) else 0 end,
      'promotion_count', case when can_promotions then (
        select count(*) from hub.public_promotions pr2
        where (pr2.project_id = pr.id or pr2.owning_brand_id = pr.brand_id or pr2.all_active_projects)
          and pr2.ends_at > now() and hub.promotion_scope_visible(pr2.id)
      ) else 0 end) as extra
    from jsonb_array_elements(visible) with ordinality v(value, n)
    join hub.projects pr on pr.id = (v.value->>'id')::uuid
    where v.n - 1 >= page_offset and v.n - 1 < page_offset + page_size
  ) x;

  for p in select v.value, v.n from jsonb_array_elements(visible) with ordinality v(value, n) loop
    proj_idx := p.n - 1;
    e := extras->(p.value->>'ref');
    if proj_idx < page_offset or proj_idx >= page_offset + page_size then
      readiness := jsonb_build_object('required_missing',
        coalesce((content_map->(p.value->>'ref')->>'required_missing')::integer, 0) + coalesce((media_map->>(p.value->>'ref'))::integer, 0));
    else
      readiness := readiness_map->(p.value->>'ref');
    end if;

    if coalesce((readiness->>'required_missing')::integer, 0) > 0 then
      missing_projects := missing_projects + 1;
    end if;

    projects_arr := array_append(projects_arr, jsonb_build_object(
      'ref', p.value->>'ref',
      'name', p.value->'name',
      'rem_project_id', p.value->>'rem_project_id',
      'published', (p.value->>'published')::boolean,
      'cover_image', e->'cover_image',
      'brand_logo', e->'brand_logo',
      'unit_type_count', e->'unit_type_count',
      'faq_count', e->'faq_count',
      'promotion_count', e->'promotion_count',
      'brand', case when p.value->>'public_brand_id' is not null then jsonb_build_object('ref', p.value->>'public_brand_id', 'name', p.value->'brand_name') end,
      'bud', case when p.value->>'rem_bu_id' is not null then jsonb_build_object('id', p.value->>'rem_bu_id', 'code', p.value->>'rem_bu_code', 'name', p.value->>'rem_bu_name', 'as_of', p.value->'source_snapshot_at') end,
      'readiness', readiness
    ));
  end loop;

  if can_knowledge then
    -- One set-based pass replaces 82 x (1 + unit_types) hub.workspace_missing_fact_cells calls;
    -- project scope first, then units, so task de-duplication keeps the same winner.
    for cell_row in
      select c.* from hub.workspace_missing_fact_cells_set(project_uuids) c
      where c.cells <> '[]'::jsonb
      order by c.project_ref, c.scope_ord, c.unit_created_at, c.unit_uuid
    loop
      for cell in select value from jsonb_array_elements(cell_row.cells) loop
        for key_row in select value as field_key from jsonb_array_elements_text(coalesce(cell->'missing_fact_keys', '[]')) loop
          context := hub.workspace_context('project', cell_row.project_ref)
            || jsonb_build_object('tab', case when key_row.field_key = 'price.amount' then 'prices' else 'facts' end, 'field', key_row.field_key, 'question', cell->>'question_key')
            || jsonb_strip_nulls(jsonb_build_object('unit_type', cell_row.unit_public_id));
          select context || jsonb_strip_nulls(jsonb_build_object('grain', f.grain, 'item', f.id, 'phase', case when f.grain like 'phase:%' then substr(f.grain, 7) end)) into context
          from (select 1) seed
          left join lateral (
            select x.id, x.grain from hub.project_facts x
            where x.project_id = cell_row.project_id and x.fact_key = key_row.field_key and x.grain in ('project', 'phase:' || cell_row.rem_ref)
            order by (x.grain <> 'project') desc limit 1
          ) f on true;
          task_id := 'fact:' || cell_row.project_ref || ':' || (cell->>'question_key') || ':' || key_row.field_key || ':' || case when key_row.field_key = 'price.amount' then coalesce(cell_row.unit_uuid::text, 'project') else 'project' end;
          if not (seen_task_ids ? task_id) then
            seen_task_ids := seen_task_ids || jsonb_build_object(task_id, true);
            tasks_arr := array_append(tasks_arr, jsonb_build_object(
              'id', task_id,
              'category', 'fact_missing',
              'kind', case when key_row.field_key = 'price.amount' then 'price' else 'fact' end,
              'label', jsonb_build_object('th', cell->>'question_label'),
              'project', cell_row.project_ref,
              'project_name', names->(cell_row.project_ref),
              'context', context
            ));
          end if;
        end loop;
      end loop;
    end loop;
  end if;

  for r in
    select f.id, f.fact_key, f.grain, f.valid_to, f.as_of, c.review_every_days, c.label, pr.public_project_id, pr.rem_project_id
    from hub.projects pr
    join hub.project_facts f on f.project_id = pr.id
    join hub.field_catalog c on c.field_key = f.fact_key
    where pr.id = any(project_uuids)
    order by pr.public_project_id, f.id
  loop
    context := hub.workspace_context('project', r.public_project_id) || jsonb_strip_nulls(jsonb_build_object('tab', 'facts', 'field', r.fact_key, 'item', r.id, 'grain', r.grain,
      'phase', case when r.grain like 'phase:%' then substr(r.grain, 7) end, 'building', case when r.grain like 'building:%' then substr(r.grain, 10) end));
    for category, deadline in select 'expiring', r.valid_to union all select 'review_due', r.as_of + r.review_every_days loop
      if deadline <= today + 30 then
        tasks_arr := array_append(tasks_arr, jsonb_build_object(
          'id', category || ':fact:' || r.id, 'category', category, 'kind', 'fact', 'item_id', r.id,
          'label', r.label, 'project', r.public_project_id, 'project_name', names->(r.public_project_id),
          'due', deadline, 'overdue', deadline < today, 'context', context
        ));
      end if;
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

  select coalesce(jsonb_agg(jsonb_build_object('ref', b.public_brand_id, 'name', b.public_name) order by b.public_brand_id), '[]'::jsonb),
    coalesce(array_agg(b.public_brand_id), '{}')
  into brand_list, brand_refs
  from hub.content_brand_rows('brands') b
  where b.deleted_at is null and (unr_brands or hub.content_scope_allowed('brand', b.public_brand_id, 'view'))
    and (brand is null or b.public_brand_id = brand)
    and (bud is null or exists (select 1 from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = b.public_brand_id));
  select coalesce(jsonb_object_agg(w.ref, w.readiness), '{}') into brand_map from hub.workspace_brand_readiness_set(brand_refs) w;
  for r in select value from jsonb_array_elements(brand_list) loop
    readiness := brand_map->(r.value->>'ref');
    brand_groups := brand_groups || jsonb_build_array(jsonb_build_object(
      'ref', r.value->>'ref', 'name', r.value->'name', 'readiness', readiness,
      'required_missing', readiness->'required_missing',
      'projects', (select count(*) from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = r.value->>'ref'),
      'project_required_missing', (select coalesce(sum((x#>>'{readiness,required_missing}')::integer), 0) from jsonb_array_elements(projects) x where x#>>'{brand,ref}' = r.value->>'ref')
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

-- ============================================================================
-- Grants: new helpers are private (security definer, reachable only through
-- the existing hub_app entry points whose signatures and ACLs are unchanged).
-- ============================================================================
revoke all on function hub.workspace_missing_fact_cells_set(uuid[]),
  hub.project_content_readiness_set(text[]),
  hub.project_media_required_missing_set(text[]),
  hub.media_checklist_items_set(text[]),
  hub.workspace_project_readiness_set(text[]),
  hub.workspace_brand_readiness_set(text[]),
  hub.content_workflow_guard_loaded(text, jsonb, text, boolean),
  hub.content_workflow_source_fast(text, jsonb, text),
  hub.content_workflow_inventory_item(text, jsonb, jsonb, text, text, text, jsonb, jsonb, jsonb),
  hub.project_commercial_records_set(text)
from public, hub_app, admin, editor, publisher, viewer, online_staff, agency, service_consumer;
revoke all on function hub.publication_task_context_for(jsonb, text, jsonb) from public, hub_app, admin, editor, publisher, viewer, online_staff, agency, service_consumer;
commit;
