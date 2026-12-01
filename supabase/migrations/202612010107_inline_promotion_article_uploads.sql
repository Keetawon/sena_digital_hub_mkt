-- Allow promotion-owned banners and article-owned covers through supervised uploads.
begin;

alter table hub.asset_links alter column project_id drop not null;
alter table hub.asset_links add constraint asset_link_project_or_promotion_banner
  check (project_id is not null or (target_type = 'promotion' and usage = 'banner' and building_key is null));
create unique index asset_link_standalone_banner on hub.asset_links(target_key)
 where project_id is null and target_type = 'promotion' and usage = 'banner' and deleted_at is null;
create index article_cover_asset on hub.articles(cover_asset_id) where cover_asset_id is not null;
create index article_approved_cover_asset on hub.article_versions ((metadata->>'cover_asset_id')) where state = 'APPROVED';

-- Project media permissions still apply to owned projects and old bindings.
-- Standalone banners use the promotion's actual scope and need no project FK.
create function hub.require_promotion_banner_scope(promotion uuid, level text) returns void
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare p hub.public_promotions; begin
 perform hub.content_scope_lock();
 perform hub.promotion_scope_access(promotion,level);
 select * into strict p from hub.public_promotions where id=promotion;
 if p.project_id is not null then
  perform hub.require_content_project(p.project_id,'projects',level);
 else
  perform hub.require_content_project_set('projects',level,hub.content_source_projects('public_promotions',to_jsonb(p)));
 end if;
end $$;

create function hub.promotion_banner_scope_allowed(promotion uuid, level text) returns boolean
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
begin
 perform hub.require_promotion_banner_scope(promotion,level);return true;
exception when insufficient_privilege or no_data_found then return false;
end $$;

-- A pending inline cover is eligible only if this actor uploaded it through
-- this exact owning context and it is still unclaimed. Reused bytes keep rights.
create function hub.inline_media_upload_owned(asset hub.assets, kind text, owner_id uuid) returns boolean
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select (asset).provenance='upload' and (asset).owner_id=hub.permission_actor() and (asset).first_bound_at is null
  and exists(select 1 from hub.asset_upload_sources s join hub.asset_upload_evidence e on e.source_id=s.id
   where s.asset_id=(asset).id and s.processing_class='marketing_raster'
    and e.created_by=hub.permission_actor() and e.context->>'kind'=kind
    and e.context->>'owner_id' is not distinct from owner_id::text)
$$;

-- Editorial assignment confirms the slot and its Thai alternative text.
-- The existing metadata approval workflow and asset-rights review still apply.
create function hub.confirm_inline_media(asset uuid, category text, alternative text) returns void
language sql volatile security definer set search_path=pg_catalog,pg_temp as $$
 update hub.assets
 set media_category=category, alt_text=jsonb_build_object('th',left(alternative,1000)),
     metadata_state='confirmed', marketing_publication=true, ai_exposure='web_only', media_revision=media_revision+1
 where id=asset
$$;

create function hub.promotion_draft_banner(promotion uuid) returns jsonb
language sql stable security definer set search_path=pg_catalog,pg_temp as $$
 select jsonb_build_object('id',a.id,'original_filename',a.original_filename,'mime_type',a.mime_type,'public_url',a.public_url,
  'rights_status',a.rights_status,'effective_from',a.effective_from,'effective_to',a.effective_to,
  'alt',a.alt_text->>'th','media_revision',a.media_revision,'link_id',l.id,'link_revision',l.revision)
 from hub.asset_links l join hub.assets a on a.id=l.asset_id
 where l.target_type='promotion' and l.target_key=promotion::text and l.usage='banner'
  and l.deleted_at is null and hub.can_read_asset(a.id)
 order by l.sort,l.id limit 1
$$;

create function hub.set_promotion_draft_banner(promotion uuid, expected integer, asset uuid) returns jsonb
language plpgsql volatile security definer set search_path=pg_catalog,pg_temp as $$
declare p hub.public_promotions;a hub.assets;old_link hub.asset_links;active_count integer;begin
 perform hub.require_promotion_banner_scope(promotion,'edit');
 select * into strict p from hub.public_promotions where id=promotion for update;
 perform hub.require_promotion_banner_scope(promotion,'edit');
 select count(*) into active_count from hub.asset_links
  where target_type='promotion' and target_key=promotion::text and usage='banner' and deleted_at is null;
 -- The same request may be retried after a lost response.
 if (asset is null and active_count=0) or (asset is not null and active_count=1 and exists(
  select 1 from hub.asset_links where target_type='promotion' and target_key=promotion::text
   and usage='banner' and deleted_at is null and asset_id=asset and ai_exposure<>'internal'
   and (project_id is not distinct from p.project_id or project_id is null)
 )) then return hub.promotion_read(promotion);end if;
 if p.draft_revision is distinct from expected then
  raise exception 'ฉบับโปรโมชันเปลี่ยนแล้ว กรุณาโหลดข้อมูลล่าสุด' using errcode='40001';end if;
 if asset is not null then
  perform hub.require_asset_access(asset);
  select * into strict a from hub.assets where id=asset and deleted_at is null for update;
  if a.mime_type not in ('image/png','image/jpeg','image/webp','image/gif','image/avif') or a.media_category='legal_document'
   then raise exception 'เลือกไฟล์ภาพแบนเนอร์ที่รองรับ' using errcode='23514';end if;
  if a.media_revision=0 and a.media_category is null and hub.inline_media_upload_owned(a,'promotion',promotion) then
   perform hub.confirm_inline_media(a.id,'promotion_ad',coalesce(nullif(btrim(p.title->>'th'),''),'แบนเนอร์โปรโมชัน '||p.code));
  elsif a.media_category is distinct from 'promotion_ad' or a.metadata_state<>'confirmed'
   or a.ai_exposure='internal' or not a.marketing_publication then
   raise exception 'กรุณาเลือกภาพแบนเนอร์ที่ยืนยันข้อมูลและอนุญาตให้ใช้บนเว็บไซต์แล้ว' using errcode='23514';
  end if;
 end if;
 for old_link in select * from hub.asset_links
  where target_type='promotion' and target_key=promotion::text and usage='banner' and deleted_at is null
  order by id for update
 loop
  if old_link.project_id is not null then perform hub.require_content_project(old_link.project_id,'projects','edit');end if;
  update hub.asset_links set deleted_at=clock_timestamp(),revision=revision+1 where id=old_link.id;
 end loop;
 if asset is not null then
  insert into hub.asset_links(project_id,asset_id,target_type,target_key,usage,ai_exposure)
   values(p.project_id,asset,'promotion',promotion::text,'banner','web_only');
 end if;
 -- The existing promotion_banner_changed trigger invalidates the draft review.
 return hub.promotion_read(promotion);
end $$;

do $$ declare d text; begin
 d:=replace(pg_get_functiondef('hub.asset_upload_resolve_context(jsonb,text,text)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$when 'knowledge' then array['v','kind','candidate_id'] end;$old$,
  $new$when 'knowledge' then array['v','kind','candidate_id']
  when 'promotion' then array['v','kind','ref']
  when 'article' then array['v','kind','ref'] end;$new$);
 d:=hub.content_definition_replace(d,$old$kind='disclosure' and item.key='ref'$old$,
  $new$kind in ('disclosure','article') and item.key='ref'$new$);
 d:=hub.content_definition_replace(d,$old$elsif kind='knowledge' then$old$,
  $new$elsif kind in ('promotion','article') then
  if mime not in ('image/png','image/jpeg','image/webp') then
   raise exception 'invalid_upload_purpose' using errcode='23514';end if;
  subject:=(context->>'ref')::uuid;
  perform hub.content_scope_lock();
  if kind='promotion' then
   perform 1 from hub.public_promotions where id=subject for share;
   if not found then raise exception 'upload_context_unavailable' using errcode='P0002';end if;
   perform hub.require_promotion_banner_scope(subject,required_level);
   category:='promotion_ad';purpose:='banner';
  else
   perform hub.require_permission('knowledge',required_level);
   if subject is not null then
    perform 1 from hub.articles where id=subject for share;
    if not found then raise exception 'upload_context_unavailable' using errcode='P0002';end if;
    perform hub.require_content_source('articles',(select to_jsonb(a) from hub.articles a where a.id=subject),'knowledge',required_level);
   end if;
   purpose:='hero';
  end if;
  canonical:=jsonb_build_object('v',1,'kind',kind,'owner_id',subject,'purpose',purpose,'category',category,
   'actor_id',case when subject is null then actor end);
 elsif kind='knowledge' then$new$);
 d:=hub.content_definition_replace(d,$old$kind<>'brand' and category is null$old$,
  $new$kind not in ('brand','article') and category is null$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.asset_upload_evidence(uuid,jsonb)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$elsif resolved#>>'{context,kind}'='knowledge' then$old$,
  $new$elsif resolved#>>'{context,kind}' in ('promotion','article') then
   if e.context->>'kind' is distinct from resolved#>>'{context,kind}' then continue;end if;
   if e.context->>'owner_id' is distinct from resolved#>>'{context,owner_id}' then
    -- New-article uploads are identified by the saved cover, once attached.
    if e.context->>'kind'<>'article' or e.context?'owner_id' or not exists(
     select 1 from hub.articles ar where ar.id=(resolved#>>'{context,owner_id}')::uuid and ar.cover_asset_id=a.id
    ) then continue;end if;
   elsif not(e.context?'owner_id') and e.context->>'actor_id' is distinct from resolved#>>'{context,actor_id}' then
    continue;
   end if;
  elsif resolved#>>'{context,kind}'='knowledge' then$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.media_target(uuid,text,text,text)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$if not hub.can('projects',level) or not hub.content_project_allowed$old$,
  $new$if project_uuid is null and kind='promotion' then
   return exists(select 1 from hub.public_promotions promo where id::text=key and promo.project_id is null
    and hub.promotion_banner_scope_allowed(promo.id,level));
  end if;
  if not hub.can('projects',level) or not hub.content_project_allowed$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.content_source_projects(text,jsonb)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$if table_name in ('model_types','entity_assets'$old$,
  $new$if table_name='asset_links' and row_data->>'project_id' is null and row_data->>'target_type'='promotion' then
   return hub.content_source_projects('public_promotions',(select to_jsonb(p) from hub.public_promotions p where p.id::text=row_data->>'target_key'));
  end if;
  if table_name in ('model_types','entity_assets'$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.require_content_source(text,jsonb,text,text)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$if table_name = 'assets' then$old$,
  $new$if table_name='asset_links' and row_data->>'project_id' is null and row_data->>'target_type'='promotion' then
  perform hub.require_promotion_banner_scope((row_data->>'target_key')::uuid,level);return;
 end if;
 if table_name = 'assets' then$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.content_asset_bindings(uuid)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$  select 'knowledge', coalesce(r.applies_to_project_ids, c.project_ids)$old$,
  $new$  select 'promotions', hub.content_source_projects('public_promotions',to_jsonb(p))
  from hub.asset_links l join hub.public_promotions p on p.id::text=l.target_key
  where l.asset_id=asset and l.project_id is null and l.target_type='promotion' and l.usage='banner' and l.deleted_at is null
  union all
  select 'knowledge',hub.content_article_projects(a.id) from hub.articles a where a.cover_asset_id=asset
  union all
  select 'knowledge',hub.content_article_projects(v.article_id,v.id)
  from hub.article_versions v join hub.articles a on a.approved_version_id=v.id
  where v.state='APPROVED' and v.metadata->>'cover_asset_id'=asset::text
  union all
  select 'knowledge', coalesce(r.applies_to_project_ids, c.project_ids)$new$);
 execute d;

 -- Extend the existing predicate behind Events' visibility wrapper. Event
 -- attachments keep their current authorization and private intake ceiling.
 d:=replace(pg_get_functiondef('hub.can_read_asset_before_events(uuid)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$        or (hub.can('projects', 'view') and exists ($old$,
  $new$        or (not exists(select 1 from hub.asset_upload_sources where asset_id=a.id and processing_class='private_exact')
          and (exists(select 1 from hub.asset_links l where l.asset_id=a.id and l.project_id is null
             and l.target_type='promotion' and l.usage='banner' and l.deleted_at is null
             and hub.media_target(null,l.target_type,l.target_key,'view'))
            or (a.media_category is distinct from 'legal_document' and (
             exists(select 1 from hub.articles ar where ar.cover_asset_id=a.id
               and hub.content_source_allowed('articles',to_jsonb(ar),'knowledge'))
             or exists(select 1 from hub.article_versions v join hub.articles ar on ar.approved_version_id=v.id
               where v.state='APPROVED' and v.metadata->>'cover_asset_id'=a.id::text
                and hub.content_source_allowed('article_versions',to_jsonb(v),'knowledge'))))))
        or (hub.can('projects', 'view') and exists ($new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.content_workflow_source(text,jsonb,text)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$('knowledge', exists (select 1 from hub.knowledge_asset_links where asset_id = (row_data->>'id')::uuid)),$old$,
  $new$('knowledge', exists (select 1 from hub.content_asset_bindings((row_data->>'id')::uuid) b where b.tab='knowledge')),$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.promotion_read(uuid,jsonb)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$hub.promotion_payload(p.id)||jsonb_build_object('scope',$old$,
  $new$hub.promotion_payload(p.id)||jsonb_build_object('draft_banner',hub.promotion_draft_banner(p.id),'scope',$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.article_references()'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$select id,original_filename,alt_text,caption from hub.assets$old$,
  $new$select id,original_filename,alt_text,caption,mime_type,public_url from hub.assets$new$);
 execute d;

 d:=replace(pg_get_functiondef('hub.article_save_before_scopes(uuid,integer,jsonb)'::regprocedure),chr(13),'');
 d:=hub.content_definition_replace(d,$old$links jsonb;item jsonb;begin$old$,
  $new$links jsonb;item jsonb;cover uuid;cover_row hub.assets;inline_cover boolean:=false;begin$new$);
 d:=hub.content_definition_replace(d,$old$update hub.articles set slug=meta->>'slug'$old$,
  $new$cover:=(meta->>'cover_asset_id')::uuid;
 if cover is not null and cover is distinct from a.cover_asset_id then
  perform hub.require_asset_access(cover);
  select * into strict cover_row from hub.assets where id=cover and deleted_at is null for update;
  inline_cover:=cover_row.media_revision=0 and cover_row.media_category is null and
   hub.inline_media_upload_owned(cover_row,'article',case when expected=0 then null else article end);
  perform hub.require_asset_upload_use(cover,'binding',null,true);
  if inline_cover then
   perform hub.confirm_inline_media(cover,null,coalesce(nullif(btrim(payload#>>'{title,th}'),''),'ภาพปกบทความ'));
  elsif not hub.article_image_allowed(cover) then
   raise exception 'Article reference unavailable or rights not approved' using errcode='42501';
  end if;
 end if;
 update hub.articles set slug=meta->>'slug'$new$);
 d:=hub.content_definition_replace(d,$old$if hub.article_reference_issues(version)<>'[]' then$old$,
  $new$if exists(select 1 from jsonb_array_elements(hub.article_reference_issues(version)) issue
   where not (inline_cover and issue->>'code'='cover_unavailable')) then$new$);
 d:=hub.content_definition_replace(d,$old$return jsonb_build_object('id',article,$old$,
  $new$if cover is not null and cover is distinct from a.cover_asset_id then
  update hub.assets set first_bound_at=clock_timestamp() where id=cover and first_bound_at is null;
 end if;
 return jsonb_build_object('id',article,$new$);
 execute d;
end $$;

revoke all on function hub.require_promotion_banner_scope(uuid,text),hub.promotion_banner_scope_allowed(uuid,text),
 hub.inline_media_upload_owned(hub.assets,text,uuid),hub.confirm_inline_media(uuid,text,text),
 hub.promotion_draft_banner(uuid),hub.set_promotion_draft_banner(uuid,integer,uuid) from public;
grant execute on function hub.set_promotion_draft_banner(uuid,integer,uuid) to hub_app;
commit;
