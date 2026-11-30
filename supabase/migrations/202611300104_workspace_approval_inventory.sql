begin;

-- Extend the existing bounded inventory in place. Keep the same scoped
-- candidates, pagination and per-item review command.
do $migration$
declare
  definition text := replace(pg_get_functiondef('hub.content_workflow_read_core(text,jsonb,boolean)'::regprocedure), chr(13), '');
  approve_block text := $part$  begin
    perform hub.content_workflow_source(kind, identity, 'approve');
    may_approve := true;
  exception when insufficient_privilege or no_data_found then null;
  end;$part$;
  authors_block text := $part$  authors := case
    when kind = 'selling_point' then hub.content_workflow_authors(kind, identity, source)
    when version ? 'editors' then array(select jsonb_array_elements_text(version->'editors')::uuid)
    else hub.content_workflow_authors(kind, identity, source)
  end;$part$;
begin
  definition := hub.content_definition_replace(definition, approve_block, '');
  definition := hub.content_definition_replace(definition, authors_block, '');
  definition := hub.content_definition_replace(definition, $part$  if not include_history then
    if kind = 'promotion' or not (state = 'DRAFT' or (version is not null and drift)) then$part$,
    $part$  -- Share the object-aware approval and authorship checks, without loading
  -- audit history for inventory rows.
  if include_history or (state = 'IN_REVIEW' and kind <> 'promotion' and not drift) then
  $part$ || approve_block || $part$
    if include_history or may_approve then
    $part$ || authors_block || $part$
    end if;
  end if;

  if not include_history then
    if kind = 'promotion' or not (state = 'DRAFT' or (version is not null and drift) or may_approve) then$part$);
  definition := hub.content_definition_replace(definition, 'if not coalesce(may_submit, false) then', 'if not coalesce(may_submit, false) and not may_approve then');
  definition := hub.content_definition_replace(definition, $part$'can_edit', may_edit, 'can_submit', true, 'source_tabs', source->'_tabs'$part$,
    $part$'can_edit', may_edit, 'can_submit', not may_approve and coalesce(may_submit, false), 'source_tabs', source->'_tabs',
      'can_approve', may_approve, 'self_approval', coalesce(version->'self_approval', 'false'),
      'approval_requires_reason', may_approve and coalesce(current_actor = any(authors), false)$part$);
  execute definition;
end $migration$;

do $migration$
declare
  definition text := replace(pg_get_functiondef('hub.content_workflow_items(text,text,text,text,integer)'::regprocedure), chr(13), '');
begin
  definition := hub.content_definition_replace(definition, $part$      if not coalesce((metadata->>'can_submit')::boolean, false)
         or not (metadata->>'state' = 'DRAFT' or coalesce((metadata->>'needs_reapproval')::boolean, false)) then$part$,
    $part$      if not coalesce((metadata->>'can_approve')::boolean, false)
         and not (coalesce((metadata->>'can_submit')::boolean, false)
           and (metadata->>'state' = 'DRAFT' or coalesce((metadata->>'needs_reapproval')::boolean, false))) then$part$);
  definition := hub.content_definition_replace(definition, $part$        'source_tab', metadata->'source_tab', 'source_tabs', metadata->'source_tabs',$part$,
    $part$        'source_tab', metadata->'source_tab', 'source_tabs', metadata->'source_tabs',
        'can_approve', coalesce(metadata->'can_approve', 'false'),
        'approval_requires_reason', coalesce(metadata->'approval_requires_reason', 'false'),
        'self_approval', coalesce(metadata->'self_approval', 'false'),$part$);
  execute definition;
end $migration$;

commit;
