begin;

-- Share approved glossary text with staff editors on any content tab. Keep
-- glossary drafts, authors, and review metadata under the Knowledge boundary.
create function hub.inline_translation_glossary() returns jsonb
language plpgsql stable security definer
set search_path = pg_catalog, pg_temp as $$
begin
  if not exists (
    select 1 from unnest(array['projects','brands','knowledge','promotions','articles']) as content(tab)
    where hub.can(content.tab, 'edit')
  ) then
    raise exception 'Permission denied' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('th', term->>'th', 'en', term->>'en')
      order by char_length(term->>'th') desc, term_key)
    from hub.translation_glossary
    where status = 'active' and btrim(coalesce(term->>'th', '')) <> ''
      and btrim(coalesce(term->>'en', '')) <> ''
  ), '[]'::jsonb);
end $$;

revoke all on function hub.inline_translation_glossary() from public;
grant execute on function hub.inline_translation_glossary() to hub_app;

-- An ordinary article save can supply both locale documents. English may vary
-- only at text leaves. Thai-only callers retain their stored English by path.
do $article$
declare definition text;
begin
  definition := replace(pg_get_functiondef('hub.article_save_before_scopes(uuid,integer,jsonb)'::regprocedure), E'\r\n', E'\n');
  definition := hub.content_definition_replace(definition, 'doc jsonb;links jsonb;', 'doc jsonb;english_doc jsonb;links jsonb;');
  definition := hub.content_definition_replace(definition, $old$doc:=payload->'blocks';links:=$old$, $new$
    doc:=payload->'blocks';
    if doc ?| array['th','en'] then
      if jsonb_typeof(doc) <> 'object' or not (doc ?& array['th','en']) or doc-array['th','en'] <> '{}' then
        raise exception 'Invalid article locale documents' using errcode='23514';
      end if;
      english_doc:=doc->'en';
      doc:=doc->'th';
      if not hub.article_doc_valid(doc) or not hub.article_doc_valid(english_doc)
         or english_doc is distinct from hub.article_english_doc(doc,english_doc) then
        raise exception 'Article translations must match the Thai body structure' using errcode='23514';
      end if;
    end if;
    links:=$new$);
  definition := hub.content_definition_replace(definition, $old$'en',hub.article_english_doc(doc,v.blocks->'en')$old$,
    $new$'en',coalesce(english_doc,hub.article_english_doc(doc,v.blocks->'en'))$new$);
  execute definition;
end $article$;

commit;
