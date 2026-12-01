-- Eliminate redundant hub.workspace_context() and hub.project_facts lookups inside
-- hub.workspace_home()'s missing-fact and expiring-fact loops.
begin;

do $$ declare d text; begin
  d := replace(pg_get_functiondef('hub.workspace_home(text,text,integer,integer,text,uuid)'::regprocedure), chr(13), '');

  -- 1. Add ctx_cache jsonb variable to cache hub.workspace_context('project', ref) per project_ref.
  d := hub.content_definition_replace(d,
    'names jsonb := ''{}''::jsonb;',
    'names jsonb := ''{}''::jsonb;' || chr(10) || '  ctx_cache jsonb := ''{}''::jsonb;' || chr(10) || '  base_ctx jsonb;'
  );

  -- 2. In the missing-fact triple loop: check seen_task_ids BEFORE workspace_context and project_facts lookup, and cache workspace_context per project_ref.
  d := hub.content_definition_replace(d,
$old$      for cell in select value from jsonb_array_elements(cell_row.cells) loop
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
      end loop;$old$,
$new$      if not (ctx_cache ? cell_row.project_ref) then
        ctx_cache := ctx_cache || jsonb_build_object(cell_row.project_ref, hub.workspace_context('project', cell_row.project_ref));
      end if;
      base_ctx := ctx_cache->(cell_row.project_ref);
      for cell in select value from jsonb_array_elements(cell_row.cells) loop
        for key_row in select value as field_key from jsonb_array_elements_text(coalesce(cell->'missing_fact_keys', '[]')) loop
          task_id := 'fact:' || cell_row.project_ref || ':' || (cell->>'question_key') || ':' || key_row.field_key || ':' || case when key_row.field_key = 'price.amount' then coalesce(cell_row.unit_uuid::text, 'project') else 'project' end;
          if not (seen_task_ids ? task_id) then
            seen_task_ids := seen_task_ids || jsonb_build_object(task_id, true);
            context := base_ctx
              || jsonb_build_object('tab', case when key_row.field_key = 'price.amount' then 'prices' else 'facts' end, 'field', key_row.field_key, 'question', cell->>'question_key')
              || jsonb_strip_nulls(jsonb_build_object('unit_type', cell_row.unit_public_id));
            select context || jsonb_strip_nulls(jsonb_build_object('grain', f.grain, 'item', f.id, 'phase', case when f.grain like 'phase:%' then substr(f.grain, 7) end)) into context
            from (select 1) seed
            left join lateral (
              select x.id, x.grain from hub.project_facts x
              where x.project_id = cell_row.project_id and x.fact_key = key_row.field_key and x.grain in ('project', 'phase:' || cell_row.rem_ref)
              order by (x.grain <> 'project') desc limit 1
            ) f on true;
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
      end loop;$new$
  );

  -- 3. In the expiring-facts loop: push the deadline <= today + 30 filter into WHERE and reuse ctx_cache.
  d := hub.content_definition_replace(d,
$old$    where pr.id = any(project_uuids)
    order by pr.public_project_id, f.id
  loop
    context := hub.workspace_context('project', r.public_project_id) || jsonb_strip_nulls(jsonb_build_object('tab', 'facts', 'field', r.fact_key, 'item', r.id, 'grain', r.grain,$old$,
$new$    where pr.id = any(project_uuids)
      and (f.valid_to <= today + 30 or f.as_of + c.review_every_days <= today + 30)
    order by pr.public_project_id, f.id
  loop
    if not (ctx_cache ? r.public_project_id) then
      ctx_cache := ctx_cache || jsonb_build_object(r.public_project_id, hub.workspace_context('project', r.public_project_id));
    end if;
    context := (ctx_cache->(r.public_project_id)) || jsonb_strip_nulls(jsonb_build_object('tab', 'facts', 'field', r.fact_key, 'item', r.id, 'grain', r.grain,$new$
  );

  execute d;
end $$;

commit;
