import { uploadText } from '../../apps/admin/lib/upload-text';
import { workflowText } from './content-workflow-fixtures';
import { fulfilWorkspaceProjection } from './unified-workspace-helpers';
import { openWorkspaceTab } from './unified-workspace-helpers';
import { progressFixture } from './progress-fixture';
import { expect, test, type Page } from '@playwright/test';
import { projectGroupReviewText as review } from '../../apps/admin/lib/project-group-review-copy';

const stamp = '2026-10-05T00:00:00Z';
const base = '/api/hub/v1/admin/';
const nativeProjectIds: Record<string, string> = { P01: '66000000-0000-4000-8000-000000000002', P11: '66000000-0000-4000-8000-000000000012' };
const gap = { field: 'latitude', message: 'ระบุพิกัดโครงการ' };
const source = { status_raw: '2', status_label: 'พร้อมอยู่', default_scope: true, is_deleted: false, flags: [], exceptions: [] };
const item = (id: string, extra: Record<string, unknown> = {}) => ({
  public_project_id: id, rem_project_id: id, name: `โครงการ ${id}`, brand_name: 'แบรนด์จำลอง', rem_brand_id: '00025',
  rem_project_group_id: 'G', marketing_project_group_id: 'MARKETING-G', marketing_group_name_th: 'กลุ่มจำลอง', group_mismatch: true, group_status: 'marketing_reference',
  new_from_rem: false, filling: true, awaiting_publisher: true, published: false, needs_attention: false,
  has_unpublished_changes: true, withdrawn: false, attention: [], gaps: { core: [gap], media: [], models: [], brand: [] },
  confirmed_models: 0, total_models: 1, amenities: null, waiting_on: ['editor', 'publisher'], updated_at: stamp,
  first_seen_at: stamp, age_days: 0, age_basis: 'first_import', source_review: source, ...extra,
});

async function fixture(page: Page, role = 'publisher') {
  const rows = [...Array.from({ length: 12 }, (_, index) => item(`P${String(index + 1).padStart(2, '0')}`)),
    item('SPACE', { marketing_project_group_id: 'MARKETING-G ' }), item('OTHER-BRAND', { rem_brand_id: '25' }),
    item('CONFLICT', { group_status: 'conflict' }), item('MISSING', { group_status: 'missing', marketing_project_group_id: null }),
    item('CLOSED', { source_review: { ...source, status_raw: '3', default_scope: false } }),
    item('NEW', { public_project_id: null, new_from_rem: true, filling: false })];
  const asset = { id: 'synthetic-image', original_filename: 'synthetic.png', mime_type: 'image/png', public_url: '/demo-assets/brand-logo.svg', rights_status: 'pending', rights_notes: null, updated_at: stamp, effective_from: null, effective_to: null };
  const project = (id: string) => ({ id: nativeProjectIds[id], public_project_id: id, public_name: { th: `โครงการ ${id}` }, slug: id, updated_at: stamp,
    published_version_id: null, publication_available: false, readiness: { ready: false, percent: 0, missing: [gap] },
    source: { rem_project_id: id, project_name_rem: id }, models: [],
    assets: [{ ...asset, binding_id: 'bound', asset_role: 'hero', alt_text: { th: 'ภาพจำลอง' }, display_order: 0 }] });
  const writes: { path: string; body: Record<string, unknown> }[] = [];
  await page.context().addCookies([{ name: 'sena_local_persona', value: role, url: 'http://127.0.0.1:3000' }]);
  await page.route('**/api/hub/**', async route => {
    if (route.request().method() === 'GET' && new URL(route.request().url()).pathname === '/api/hub/v1/admin/content/fields') return route.continue();
    if (await fulfilWorkspaceProjection(route, project)) return;
    if(new URL(route.request().url()).pathname==='/api/hub/v1/me')return route.continue();
    const path = new URL(route.request().url()).pathname.replace(base, '');
    // Only the two saved projects opened by these tests, and their shared synthetic file/binding.
    if (route.request().method() === 'GET') {
      const url = new URL(route.request().url()), publicId = url.searchParams.get('id');
      if (path === 'content-workflow/items' && url.searchParams.get('level') === 'project' && publicId && Object.hasOwn(nativeProjectIds, publicId)
        && (!url.searchParams.has('phase') || url.searchParams.get('phase') === publicId)) {
        return route.fulfill({ json: { data: { scope: { level: 'project', id: publicId, phase: publicId }, items: [], next_cursor: null } } });
      }
      const targets = [...Object.values(nativeProjectIds).map(id => ({ kind: 'project', id })), { kind: 'asset', id: asset.id }, { kind: 'project_asset', id: 'bound' }];
      const target = targets.find(item => item.kind === url.searchParams.get('kind') && JSON.stringify({ id: item.id }) === url.searchParams.get('identity'));
      if (path === 'content-workflow' && target) {
        return route.fulfill({ json: { data: {
          kind: target.kind, identity: { id: target.id }, source_tab: 'projects', source_tabs: ['projects'], state: 'DRAFT', expected_hash: 'a'.repeat(64),
          source_revision: null, source_updated_at: stamp, version_id: null, version_no: null, approved_by: null, approved_at: null,
          decision_reason: null, self_approval: false, needs_reapproval: false, can_edit: false, can_submit: false,
          can_approve: false, can_return: false, can_withdraw: false, can_save_approve: false, approval_requires_reason: true, history: [],
        } } });
      }
    }
    // The outer Media tab reads this workspace before canonical media is selected.
    // Keep this exact fixture projection separate from the existing native writers.
    if (route.request().method() === 'GET' && ['projects/P01/media', 'projects/P01/media/jobs', 'projects/P01/media/ai-state'].includes(path)) {
      const owner = project('P01');
      const data = path.endsWith('/jobs') ? [] : path.endsWith('/ai-state')
        ? { cap_usd: 0, spent_usd: 0, remaining_usd: 0, ceiling_usd: 0, provider_configured: false, budget_exhausted: false }
        : { project: { id: '66000000-0000-4000-8000-000000000002', public_project_id: owner.public_project_id, name: owner.public_name, updated_at: owner.updated_at },
          assets: owner.assets.map(asset => ({ ...asset, media_category: ['master_plan', 'floor_plan'].includes(asset.asset_role) ? asset.asset_role : 'exterior',
            caption: {}, image_kind: null, taken_at: null, people: 'unknown', third_party_marks: 'unknown', credit: {}, tags: [],
            metadata_state: 'needs_review', ai_exposure: 'internal', marketing_publication: false, media_revision: 1, ai_suggestion: null })),
          links: [], clips: [], context: { facilities: [], commercial_types: [], buildings: [], promotions: [], selling_points: [], features: [], places: [] },
          tags: [], requirements: [], checklist: { items: [], recommended_score: 0, required_missing: 0, broken_links: [], unknown_coverage: [] } };
      return route.fulfill({ json: { data } });
    }
    if (route.request().method() !== 'GET') {
      writes.push({ path, body: route.request().postDataJSON() });
      if (path === 'assets/synthetic-image/review') { asset.rights_status = 'approved'; return route.fulfill({ json: { data: asset } }); }
      return route.fulfill({ status: 403, json: { error: { message: 'ชุดทดสอบไม่อนุญาต' } } });
    }
    const data = path === 'projects/progress' ? progressFixture(route.request().url(), rows) : path === 'brands/completeness' ? {
      rows: [{ public_brand_id: 'BRAND', rem_brand_id: '00025', name_th: 'แบรนด์จำลอง', name_en: '', residential_project_count: 17,
        status: 'missing_data', reason_codes: [], readiness: { ready: false, percent: 0, missing: [] }, checks: {}, optional_logos: [], updated_at: stamp, updated_by: null }], counts: { total: 1 },
    } : path === 'assets/synthetic-image' ? asset : path === 'assets' ? [asset] : path === 'sources/projects' ? [{ rem_project_id: 'NEW', project_name_rem: 'โครงการ NEW', model_count: 0, public_project_id: null, source_record: null }] :
      /^projects\/[^/]+$/.test(path) ? project(path.split('/')[1]) : [];
    await route.fulfill({ json: { data } });
  });
  return { rows, writes };
}

test('brand cards keep the project count and direct project lists preserve exact group identifiers', async ({ page }) => {
  const { writes } = await fixture(page);
  await page.goto('/website?view=brands&bq=แบรนด์');
  await expect(page.locator('[data-brand-card="00025"]')).toContainText('17 โครงการ');
  await expect(page.locator('.brand-group-toggle')).toHaveCount(0);
  await page.goto('/website?view=projects&group_state=marketing_reference&group=MARKETING-G&rem_brand=00025&playout=table');
  expect(new URL(page.url()).searchParams.get('rem_brand')).toBe('00025');
  expect(new URL(page.url()).searchParams.get('group')).toBe('MARKETING-G');
  await expect(page.locator('.project-dashboard tbody tr')).toHaveCount(12);
  await expect(page.locator('.project-dashboard')).not.toContainText('OTHER-BRAND');
  await page.locator('#projects-top-page').selectOption('2');
  await expect(page.locator('.project-dashboard tbody tr')).toHaveCount(1);
  await page.locator('#projects-top-page').selectOption('1');
  await expect(page.locator('.project-dashboard tbody tr')).toHaveCount(12);
  await page.screenshot({ path: 'artifacts/group-project-list.png', fullPage: true });
  // The row title leads with the project code: (รหัสโครงการ) ชื่อโครงการ.
  const rowTitle = page.locator('.project-summary-row').filter({ hasText: 'P11' }).first();
  await expect(rowTitle.locator('.project-code-prefix').first()).toHaveText('(P11)');
  await page.getByRole('link', { name: '(P11) โครงการ P11', exact: true }).click();
  await expect(page.locator('#workspace-tab-data')).toBeVisible();
  // The workspace heading leads with the phase code; the separate code badge is gone.
  await expect(page.locator('.unified-workspace > .workspace-heading h1')).toHaveText('(P11) โครงการ P11');
  await expect(page.locator('.workspace-meta-strip .km-code-badge')).toHaveCount(0);
  await expect(page.getByLabel('ชื่อคอมเมอเชียลที่ใช้สื่อสาร (ไทย)')).toBeDisabled();
  await page.getByRole('link', { name: 'กลับรายการก่อนหน้า', exact: true }).click();
  await expect(page.locator('#projects-top-page')).toHaveValue('1');
  expect(writes).toEqual([]);
});

test('out-of-scope group selection keeps the toggle and source action stays read-only for viewers', async ({ page }) => {
  const { writes } = await fixture(page, 'viewer');
  await page.goto('/website?view=projects&group_state=marketing_reference&group=MARKETING-G&rem_brand=00025&pother=1');
  await expect(page.getByRole('checkbox', { name: 'แสดงโครงการปิด ถูกลบ และไม่ทราบสถานะ' })).toBeChecked();
  await page.getByLabel('ค้นหาโครงการ แบรนด์ หรือรหัส REM').fill('NEW');
  await page.getByRole('button', { name: 'ดูต้นทาง', exact: true }).click();
  await expect(page.getByLabel('ค้นหาชื่อหรือรหัสโครงการต้นทาง')).toHaveValue('NEW');
  await expect(page.getByRole('button', { name: 'เลือกโครงการนี้' })).toHaveCount(0);
  expect(writes).toEqual([]);
});

test('publisher approves an attached project file while content is incomplete, without publishing', async ({ page }) => {
  const { writes } = await fixture(page);
  await page.goto('/?project=P01');
  await openWorkspaceTab(page, 'media');
  await page.getByRole('button', { name: 'อนุมัติใช้ไฟล์', exact: true }).click();
  const dialog = page.getByRole('dialog', { name: 'อนุมัติใช้ไฟล์', exact: true });
  await expect(dialog.getByLabel('หมายเหตุเพิ่มเติม (ไม่บังคับ)')).toBeVisible();
  await expect(dialog.getByRole('button', { name: 'ยืนยันอนุมัติ 1 ไฟล์', exact: true })).toBeDisabled();
  await dialog.getByRole('button', { name: uploadText.evidence_load, exact: true }).click();
  await expect(dialog.getByRole('button', { name: 'ยืนยันอนุมัติ 1 ไฟล์', exact: true })).toBeEnabled();
  await dialog.getByRole('button', { name: 'ยืนยันอนุมัติ 1 ไฟล์' }).click();
  await expect(dialog.getByText('อนุมัติใช้ไฟล์แล้ว', { exact: true })).toBeVisible();
  expect(writes).toHaveLength(1);
  expect(writes[0]).toMatchObject({ path: 'assets/synthetic-image/review', body: { decision: 'approved', updated_at: stamp, change_reason: 'อนุมัติใช้ไฟล์โดยผู้เผยแพร่' } });
  await dialog.getByRole('button', { name: 'ปิด', exact: true }).click();
  await openWorkspaceTab(page, 'history');
  // N6 centralizes publication; source history links to its filtered queue.
  const queue = page.locator('.publication-actions').getByRole('link', { name: workflowText.queue, exact: true });
  await expect(queue).toHaveAttribute('href', '/publish?source=project&id=P01');
  expect(writes).toHaveLength(1);
});

test('project table has a sticky header, pagination and no mobile document overflow', async ({ page }) => {
  await page.setViewportSize({ width: 1280, height: 1000 });
  await fixture(page, 'viewer');
  await page.goto('/website?view=projects&playout=table');
  await expect(page.locator('.project-dashboard tbody tr')).toHaveCount(12);
  const header = page.locator('.project-progress-table th').first();
  expect(await header.evaluate(element => getComputedStyle(element).position)).toBe('sticky');
  await page.setViewportSize({ width: 390, height: 844 });
  await expect(page.locator('#projects-top-page')).toBeVisible();
  expect(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBeTruthy();
  await page.screenshot({ path: 'artifacts/group-project-mobile.png', fullPage: true });
  await page.goto('/?project=P01&return_to=https%3A%2F%2Fexample.com');
  await expect(page.locator('a.back-link')).toHaveAttribute('href', '/website');
});

test('marketing names are shown in rows and filters while REM differences are flagged', async ({ page }) => {
  await fixture(page, 'viewer');
  await page.goto('/website?view=projects');
  await expect(page.locator('#project-group-filter option[value="MARKETING-G"]')).toHaveText('MARKETING-G · กลุ่มจำลอง');
  const row = page.locator('.project-summary-row').first();
  await expect(row).toContainText('กลุ่มการตลาด: MARKETING-G · กลุ่มจำลอง');
  await expect(row).toContainText('รหัสกลุ่มไม่ตรงกัน · REM: G');
  // The project code leads the card title; the group block stays in the row as quiet secondary metadata.
  await expect(row.locator('h3 .project-code-prefix')).toHaveText(/^\(.+\)$/);
  await expect(row.locator('h3')).toHaveText(/^\(.+\) .+/);
  await expect(row.locator('.project-group-summary.is-compact')).toContainText('กลุ่มการตลาด: MARKETING-G · กลุ่มจำลอง');
  await expect(row.locator('.project-group-summary.is-compact')).toContainText('รหัสกลุ่มไม่ตรงกัน · REM: G');
  await expect(row.locator('.km-card-top .km-code-badge')).toHaveCount(0);
  await expect(row.locator('.project-group-summary:not(.is-compact)')).toHaveCount(0);
  await page.getByLabel('กลุ่มการตลาด', {exact:true}).selectOption('MARKETING-G ');
  await expect(page.locator('.project-summary-row')).toHaveCount(1);
  await expect(page.locator('.project-summary-row')).toContainText('SPACE');
});

test('group review preserves filtered counts, exact phase links and read-only requests', async ({ page }) => {
  const { rows, writes } = await fixture(page, 'editor');
  const publicId = 'PUB + 01', phase = '  REM+001  ', group = 'MARKETING-G ';
  rows.splice(0, rows.length,
    item(publicId, { rem_project_id: phase, name: 'Review phase', marketing_project_group_id: group,
      knowledge: { reviewed: 2, staged: 5 }, group_provenance: { source_snapshot_at: stamp, first_seen_at: stamp, manifest_sha256: 'synthetic-group-evidence' } }),
    item('ONLY-REM', { public_project_id: null, name: 'Review source', new_from_rem: true, marketing_project_group_id: group }),
    item('HIDDEN', { name: 'Other phase', marketing_project_group_id: group }));
  const reads: string[] = [];
  page.on('request', request => { if (request.method() === 'GET' && request.url().includes('/api/hub/v1/admin/')) reads.push(request.url()); });
  const query = new URLSearchParams({ view: 'groups', group_state: 'marketing_reference', group, rem_brand: '00025', prem_status: '2', pq: 'Review' });
  await page.goto('/website?' + query);
  await expect(page.locator('.project-summary-row')).toHaveCount(2);
  await expect(page.getByRole('status').filter({ hasText: review.filtered_projects })).toContainText('2 ' + review.filtered_projects);
  await expect(page.locator('.project-group-context')).toContainText(review.count_hint);
  const row = page.locator('.project-summary-row').filter({ hasText: 'Review phase' });
  await expect(row).toContainText(review.phase_id);
  await expect(row).toContainText(publicId);
  await expect(row).toContainText(review.rem_group);
  await expect(row).toContainText(review.intake_reviewed + ' 2');
  await expect(row).toContainText(review.intake_staged + ' 5');
  await expect(row.locator('a[href^="/knowledge"]')).toHaveCount(0);
  const unmapped = page.locator('.project-summary-row').filter({ hasText: 'Review source' });
  await expect(unmapped).toContainText(review.hub_unmapped);
  await expect(unmapped.locator('a[href^="/website/project/"]')).toHaveCount(0);
  expect(reads.filter(url => new URL(url).searchParams.has('detail'))).toHaveLength(0);
  await row.getByRole('button', { name: 'รายการตรวจ Review phase', exact: true }).click();
  const details = page.locator('.project-detail-row');
  await expect(details).toContainText(review.group_snapshot);
  await expect(details).toContainText(stamp);
  const links = details.getByRole('navigation', { name: review.phase_review, exact: true });
  for (const [label, tab, section] of [[review.identity, 'data', 'identity'], [review.facts, 'data', 'facts'], [review.buildings, 'data', 'buildings'], [review.faq, 'faq', null], [review.media, 'media', 'library']] as const) {
    const destination = new URL((await links.getByRole('link', { name: label, exact: true }).getAttribute('href'))!, 'http://127.0.0.1:3000');
    expect(decodeURIComponent(destination.pathname)).toBe('/website/project/' + publicId);
    expect(destination.searchParams.get('phase')).toBe(phase);
    expect(destination.searchParams.get('tab')).toBe(tab);
    expect(destination.searchParams.get('section')).toBe(section);
  }
  await expect(details.locator('a[href^="/knowledge"]')).toHaveCount(0);
  expect(new URL(page.url()).searchParams.toString()).toBe(query.toString());
  expect(reads.filter(url => new URL(url).searchParams.has('detail'))).toHaveLength(1);
  expect(reads.filter(url => /\/(?:faq-coverage|faq-composition|sources\/projects)(?:[/?]|$)|\/projects\/[^/?]+\/(?:content|media)/.test(url))).toEqual([]);
  expect(writes).toEqual([]);
});

test('group cards label their filtered member count without inventing a REM denominator', async ({ page }) => {
  const { writes } = await fixture(page, 'viewer');
  await page.goto('/website?view=groups&pq=P01&prem_status=2');
  const groups = page.locator('.project-group-list');
  await expect(groups.locator('li')).toHaveCount(1);
  await expect(groups).toContainText('1 ' + review.filtered_members);
  await expect(page.locator('.project-groups')).toContainText(review.count_hint);
  expect(writes).toEqual([]);
});

test('group review does not expose FAQ or intake links without Knowledge view', async ({ page }) => {
  const { rows, writes } = await fixture(page, 'editor');
  Object.assign(rows[0], { knowledge: { reviewed: 7, staged: 9 }, checklist: { required: [{ field: 'knowledge', message: 'Synthetic intake gap', passed: false }], recommended: [], passed: 0, total: 1, percent: 0, ready: false } });
  const account = (await (await page.request.get('/api/hub/v1/me')).json()).data;
  account.capabilities.tabs.knowledge = { view: false, edit: false, approve: false };
  await page.route('**/api/hub/v1/me', route => route.fulfill({ json: { data: account } }));
  await page.goto('/website?view=groups&group_state=marketing_reference&group=MARKETING-G&pq=P01');
  const row = page.locator('.project-summary-row');
  await expect(row).not.toContainText(review.intake_reviewed + ' 7');
  await row.getByRole('button', { name: 'รายการตรวจ โครงการ P01', exact: true }).click();
  const details = page.locator('.project-detail-row');
  await expect(details).toContainText('Synthetic intake gap');
  await expect(details.getByRole('link', { name: review.faq, exact: true })).toHaveCount(0);
  await expect(details.locator('a[href*="tab=faq"], a[href^="/knowledge"]')).toHaveCount(0);
  await expect(details.getByRole('link', { name: review.identity, exact: true })).toBeVisible();
  expect(writes).toEqual([]);
});

test('actual administrators retain the permitted raw intake review link', async ({ page }) => {
  const { rows } = await fixture(page, 'admin');
  Object.assign(rows[0], { knowledge: { reviewed: 2, staged: 5 } });
  await page.goto('/website?view=projects&pq=P01');
  await expect(page.locator('.project-summary-row a[href="/knowledge?project=P01"]')).toContainText(review.intake_reviewed + ' 2');
});
