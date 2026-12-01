-- Fix asset alias typo (ea.media_category -> a.media_category) in hub.workspace_home.
begin;

do $$ declare d text; begin
  d := replace(pg_get_functiondef('hub.workspace_home(text,text,integer,integer,text,uuid)'::regprocedure), chr(13), '');
  d := hub.content_definition_replace(d, 'ea.media_category', 'a.media_category');
  execute d;
end $$;

commit;
