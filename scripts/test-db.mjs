import { readFile } from 'node:fs/promises';
import pg from 'pg';
import { provisionDwReader } from './provision-dw-reader.mjs';
import { assertDisposableTestDatabase } from './disposable-test-guard.mjs';

// Only the fixed local TEST login; never print or pass its password to a command.
await assertDisposableTestDatabase();
await provisionDwReader();
const config = JSON.parse(await readFile(new URL('../.local/development.json', import.meta.url), 'utf8'));
const connection = new pg.Client({ host: '127.0.0.1', user: 'postgres', password: config.adminPassword, port: 55432, database: 'sena_hub_local' });
try {
  await connection.connect();
  // Synthetic personas are installed only after the existing disposable guard.
  // Temporary INVOKER helpers use ordinary content commands; no forged approvals.
  await connection.query(await readFile(new URL('../supabase/tests/fixtures/content_workflow.sql', import.meta.url), 'utf8'));
  await connection.query("select set_config('app.w4_fixture_scope','SYNTHETIC-W4-DISPOSABLE',false)");
  await connection.query('select pg_temp.w4_setup()');
  // Fixture-only translation for the legacy UUID-based setup. Assertions below
  // exercise the real consumer text-ID endpoint with its unchanged rights gate.
  await connection.query(`create function pg_temp.public_asset_id(asset_uuid uuid) returns text
    language sql stable security definer set search_path=pg_catalog,pg_temp as $$
    select 'ast_'||coalesce(checksum,encode(sha256(convert_to(id::text,'UTF8')),'hex')) from hub.assets where id=asset_uuid $$;
    grant execute on function pg_temp.public_asset_id(uuid) to hub_app,service_consumer,editor,publisher,viewer,admin,online_staff,agency`);

  await connection.query(await readFile(new URL('../supabase/tests/accounts.sql', import.meta.url), 'utf8'));
  console.log('PASS: account RLS, decisions, append-only audit and retention');
  await connection.query(await readFile(new URL('../supabase/tests/account_invitations.sql', import.meta.url), 'utf8'));
  console.log('PASS: invitation grants, confirmation proof, normalized email, lifetime and one-use acceptance');
  await connection.query(await readFile(new URL('../supabase/tests/test_account_self_profile.sql', import.meta.url), 'utf8'));
  console.log('PASS: account self-profile update, agency lock, private avatar metadata and purge cleanup');
  await connection.query(await readFile(new URL('../supabase/tests/test_phase_a_speed_and_links.sql', import.meta.url), 'utf8'));
  console.log('PASS: Phase A project summaries, direct edit action links and optimized workspace/readiness/history projections');
  await connection.query(await readFile(new URL('../supabase/tests/km_dashboard_and_fast_workspace.sql', import.meta.url), 'utf8'));
  console.log('PASS: KM dashboard task/scope summaries, cover-image fallbacks, programme/group data tabs and fast history/task queries');
  await connection.query(await readFile(new URL('../supabase/tests/workspace_scope_and_speed.sql', import.meta.url), 'utf8'));
  console.log('PASS: workspace FAQ scope, overview isolation and representative FAQ volume');
  await connection.query(await readFile(new URL('../supabase/tests/faq_scope_hierarchy.sql', import.meta.url), 'utf8'));
  console.log('PASS: FAQ scope hierarchy - owned questions per tab, cluster classification, folded duplicates and preserved evidence');
  await connection.query(await readFile(new URL('../supabase/tests/event_hub.sql', import.meta.url), 'utf8'));
  console.log('PASS: Event Hub FORCE RLS, 2-tier R2 attachment visibility, co-join workflow and critical change read-receipts');
  // Reuse the existing real publication fixture inside the same rollback as the
  // five-tier test. Snapshot inserts still pass every publication trigger.
  const promotionPublicationFixture = (await readFile(new URL('../supabase/tests/residential_demo.sql', import.meta.url), 'utf8')).split('-- Every new table')[0];
  const secondPromotionPublicationFixture = promotionPublicationFixture.replace('begin;', '')
    .replaceAll('SQL-RESIDENTIAL-21', 'SQL-RESIDENTIAL-21-B')
    .replaceAll('sql-residential', 'sql-residential-b')
    .replaceAll('SYNTHETIC:SQL:000021', 'SYNTHETIC:SQL:000021B');
  const multiTierPromotions = await readFile(new URL('../supabase/tests/test_multi_tier_promotions.sql', import.meta.url), 'utf8');
  await connection.query(promotionPublicationFixture
    + "select set_config('test.multi_other_published_project',current_setting('test.residential_project'),true);"
    + secondPromotionPublicationFixture + multiTierPromotions.replace('begin;', ''));
  console.log('PASS: five promotion tiers, packages, immutable ownership, programme/group scope, exclusions, scope authorization and frozen snapshots');
  connection.on('notice', (notice) => console.log(notice.message));
  await connection.query(await readFile(new URL('../supabase/tests/knowledge_review.sql', import.meta.url), 'utf8'));
  console.log('PASS: knowledge immutable evidence, role isolation, phase review, stale writes and rights flags');
  await connection.query(await readFile(new URL('../supabase/tests/knowledge_followup.sql', import.meta.url), 'utf8'));
  console.log('PASS: knowledge question labels, exactly one hero and private immutable preview releases');
  await connection.query(await readFile(new URL('../supabase/tests/public_content_boundary.sql', import.meta.url), 'utf8'));
  console.log('PASS: public field allowlists, exact previews, bilingual values, legacy media, readiness roles and private-view denial');
  await connection.query(await readFile(new URL('../supabase/tests/project_content_core.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/workspace_home.sql', import.meta.url), 'utf8'));
  console.log('PASS: private read-only workspace helpers and external-principal denial');
  await connection.query(await readFile(new URL('../supabase/tests/content_workspace.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/unified_content_workflow.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/unified_publication.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/business_level.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/content_scopes.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/bu_membership.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/writing_aid.sql', import.meta.url), 'utf8'));
  console.log('PASS: stub writing opt-in, zero default budget and closed metadata storage');
  console.log('PASS: object scopes, BU snapshot acceptance and exact grace expiry');
  console.log('PASS: business catalog, scope precedence and closed business authority');
  console.log('PASS: exact-item content review, independent publication and closed helper ACLs');
  console.log('PASS: entity workspace source authority, immutable evidence and N7 legacy FAQ closure');
  console.log('PASS: project content FORCE RLS/audit, closed workers, REM building prefill, stale facts, private readiness and immediate revocation');
  await connection.query(await readFile(new URL('../supabase/tests/project_media.sql', import.meta.url), 'utf8'));
  console.log('PASS: media FORCE RLS/audit, closed workers, unknown floors, facility covers, rights-aware coverage and immediate revocation');
  await connection.query(await readFile(new URL('../supabase/tests/media_worker_heartbeat.sql', import.meta.url), 'utf8'));
  console.log('PASS: 100 idle heartbeats add zero audit rows; configuration flip adds one; status is owner-only FORCE RLS');
  await connection.query(await readFile(new URL('../supabase/tests/unit_types_and_prices.sql', import.meta.url), 'utf8'));
  console.log('PASS: unit source grain, room plans, four-eyes versions, E2/E3 prices, expiry and hidden-price filtering');
  await connection.query(await readFile(new URL('../supabase/tests/faq_intake.sql', import.meta.url), 'utf8'));
  await connection.query(await readFile(new URL('../supabase/tests/faq_coverage.sql', import.meta.url), 'utf8'));
  console.log('PASS: FAQ precedence, applicability drift, unknown/false/zero facts and private composition ACLs');
  await connection.query(await readFile(new URL('../supabase/tests/articles.sql', import.meta.url), 'utf8'));
  console.log('PASS: article FORCE RLS, closed blocks, frozen translations and links, separate content approval and withdrawal');
  await connection.query(await readFile(new URL('../supabase/tests/web_publication.sql', import.meta.url), 'utf8'));
  console.log('PASS: web snapshot isolation, reviewed zero facts, live gap deduplication, AI filtering and frozen expiry');
  console.log('PASS: FAQ intake FORCE RLS/audit, operator-only regeneration, frozen decisions and Knowledge V/E entry points');
  await connection.query(await readFile(new URL('../supabase/tests/project_amenities.sql', import.meta.url), 'utf8'));
  console.log('PASS: facilities/features/places FORCE RLS and audit, atomic covers, shared media coverage and real target references');
  await connection.query(await readFile(new URL('../supabase/tests/core_slice.sql', import.meta.url), 'utf8'));
  console.log('PASS: PostgreSQL role isolation, publication, rollback and validity checks');
  await connection.query(await readFile(new URL('../supabase/tests/thailand_coordinates.sql', import.meta.url), 'utf8'));
  console.log('PASS: inclusive Thailand coordinate bounds and unchanged remaining readiness rules');
  await connection.query(await readFile(new URL('../supabase/tests/source_selection.sql', import.meta.url), 'utf8'));
  console.log('PASS: source selection, human model review and stale-edit protection');
  await connection.query(await readFile(new URL('../supabase/tests/project_progress.sql', import.meta.url), 'utf8'));
  console.log('PASS: project progress receipt dates, existing staff ACL and private intake isolation');
  await connection.query(await readFile(new URL('../supabase/tests/project_progress_cache.sql', import.meta.url), 'utf8'));
  console.log('PASS: cached project progress refresh, expiry, source summaries and staff boundary');
  await connection.query(await readFile(new URL('../supabase/tests/asset_library.sql', import.meta.url), 'utf8'));
  console.log('PASS: asset rights, binding isolation and published file eligibility');
  await connection.query(await readFile(new URL('../supabase/tests/upload_optimization.sql', import.meta.url), 'utf8'));
  console.log('PASS: W9 private provenance, current-context evidence, denied collisions and unchanged legacy identity');
  await connection.query(await readFile(new URL('../supabase/tests/brands.sql', import.meta.url), 'utf8'));
  console.log('PASS: brand/company identity, requests, immutable brand publication and dependent project eligibility');
  await connection.query(await readFile(new URL('../supabase/tests/brand_logo_svg.sql', import.meta.url), 'utf8'));
  console.log('PASS: SVG registry rights, binding history and individual batch-review audit records');
  await connection.query(await readFile(new URL('../supabase/tests/hosted_h1.sql', import.meta.url), 'utf8'));
  console.log('PASS: local H1 compatibility, immutable issuance guard and hosted-storage rejection');
  await connection.query(await readFile(new URL('../supabase/tests/r2_test_content.sql', import.meta.url), 'utf8'));
  console.log('PASS: R2 metadata, local/hosted boundary, deduplication, unbound ownership and immediate suspension');
  await connection.query(await readFile(new URL('../supabase/tests/project_prefill.sql', import.meta.url), 'utf8'));
  console.log('PASS: Gold defaults, bilingual fields, source revisions and preservation of edited values');
  await connection.query(await readFile(new URL('../supabase/tests/model_media.sql', import.meta.url), 'utf8'));
  console.log('PASS: model media scope, publication isolation, multiple plans and rights withdrawal');
  await connection.query(await readFile(new URL('../supabase/tests/project_media_collections.sql', import.meta.url), 'utf8'));
  console.log('PASS: multiple project media per role, idempotent append, primary removal and publication rights');
  await connection.query(await readFile(new URL('../supabase/tests/marketing_unit_types.sql', import.meta.url), 'utf8'));
  console.log('PASS: commercial types, shared source references, atomic intake and private scoped media');
  await connection.query(await readFile(new URL('../supabase/tests/project_facilities.sql', import.meta.url), 'utf8'));
  console.log('PASS: facility taxonomy, known absence, stale writes and private draft collection');
  await connection.query(await readFile(new URL('../supabase/tests/ads_registry.sql', import.meta.url), 'utf8'));
  console.log('PASS: ads registry agency isolation, frozen names, native binding and DW export permissions');
  await connection.query(await readFile(new URL('../supabase/tests/ads_media_lines.sql', import.meta.url), 'utf8'));
  console.log('PASS: ads finance role isolation, revisions, memos, assignments, imports and private exports');
  await connection.query(await readFile(new URL('../supabase/tests/ads_actuals.sql', import.meta.url), 'utf8'));
  console.log('PASS: TEST actuals snapshots, staff isolation, finding workflow and document follow-ups');
  await connection.query(await readFile(new URL('../supabase/tests/residential_demo.sql', import.meta.url), 'utf8'));
  console.log('PASS: promotion reviews and expiry, synthetic provenance, atomic releases and guarded rollback');
  await connection.query(await readFile(new URL('../supabase/tests/project_commercial.sql', import.meta.url), 'utf8'));
  console.log('PASS: C5 frozen construction reviews, Legal output exclusion, FORCE RLS and AI boundary');
  await connection.query(await readFile(new URL('../supabase/tests/document_archive.sql', import.meta.url), 'utf8'));
  console.log('PASS: private synthetic archive, worker leases, source provenance, confirmation and separate P2 handoff');
  await connection.query(await readFile(new URL('../supabase/tests/assistant.sql', import.meta.url), 'utf8'));
  console.log('PASS: assistant actor ownership, private citations and explicit once-only synthetic draft proposals');
  await connection.query(await readFile(new URL('../supabase/tests/dw_reader.sql', import.meta.url), 'utf8'));
  console.log('PASS: local DW login, fifteen ads and two published-content views, private-table isolation and read-only enforcement');
} finally {
  await connection.end();
}
