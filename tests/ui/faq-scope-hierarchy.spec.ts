import { expect, test, type Page } from '@playwright/test';
import { faqScopeOwnership, workspaceText as text, type WorkspaceEntity } from '../../apps/admin/lib/unified-workspace';
import { persona } from './content-workflow-fixtures';

test.beforeEach(async ({ page }) => {
  await persona(page, 'admin');
});

// FAQ scope hierarchy (migration 0103): a tab lists the questions its own level owns,
// shows inherited answers apart, and explains an empty level instead of listing
// questions that belong to another level or business.
const group = 'FSH-SCOPE-GROUP';
const origin = 'http://127.0.0.1:3000';

function projection(): WorkspaceEntity {
  return {
    entity: { kind: 'project_group', ref: group, name: { th: 'Synthetic scope group' }, scope_type: 'project_group', scope_id: group, grouping: null },
    phases: [], selected_phase: null, tabs: ['overview', 'data', 'faq', 'history'], sections: [],
    overview: { readiness: { required: [], recommended: [] }, tasks: [], changes_since_publication: [], preview_target: null },
  };
}

type Item = Record<string, unknown>;
function inherited(key: string, label: string, sourceLevel: string, sourceName: string, answer: string): Item {
  const source = { scope_type: sourceLevel, scope_id: sourceLevel === 'corporate' ? 'sena' : 'brd_scope', name: { th: sourceName },
    target: { level: sourceLevel, id: sourceLevel === 'corporate' ? 'sena' : 'brd_scope', tab: 'faq' }, affected_project_count: 2, affected_count_complete: true };
  return { question_key: key, label: { th: label }, is_core: false, answer_kind: 'text', display_state: 'inherited', content_state: 'APPROVED',
    own_level: false, own_answer: null, effective_answer: { id: 'faq-' + key, revision: 1, version_id: 'version-' + key, state: 'APPROVED', question: label, short_answer: answer, detail: '',
      source, author: null, approver: null }, facts: [], legacy_clusters: [], applicability: { state: 'applicable' }, targets: {} };
}
function own(key: string, label: string, state = 'missing'): Item {
  return { question_key: key, label: { th: label }, is_core: true, answer_kind: 'text', display_state: state, content_state: null, own_level: true,
    own_answer: null, effective_answer: null, facts: [], legacy_clusters: [], applicability: { state: 'applicable' }, targets: {} };
}

async function openGroupFaq(page: Page, items: Item[]) {
  await page.route(new RegExp(`/content/workspace/project_group/${group}(\\?.*)?$`), route => route.fulfill({ json: { data: projection() } }));
  await page.route(new RegExp(`/content/workspace/project_group/${group}/faq\\?.*$`), route => route.fulfill({ json: { data: {
    page_scope: { type: 'project_group', id: group }, selected_phase: null, items, next_cursor: null, unmatched_clusters: [], unmatched_next_cursor: null } } }));
  await page.route('**/content-workflow/items?**', route => route.fulfill({ json: { data: { scope: { level: 'project_group', id: group, phase: null }, items: [], next_cursor: null } } }));
  await page.goto(`/website/project_group/${group}?tab=faq`);
  return page.locator('.workspace-faq');
}

test('a project group FAQ names its scope, keeps inherited answers apart and never lists a sub-business question', async ({ page }) => {
  const faq = await openGroupFaq(page, [
    inherited('corp_credit', 'ติดบูโรกู้ได้ไหม', 'corporate', 'SENA', 'SENA ประเมินเคสต่อเคส'),
    inherited('brand_signature', 'แบรนด์นี้มีจุดเด่นอะไร', 'brand', 'Synthetic brand', 'จุดเด่นระดับแบรนด์'),
  ]);
  await expect(faq.locator('[data-workspace-faq-scope]')).toHaveText('กลุ่มโครงการ');
  await expect(faq.locator('.workspace-faq-scope')).toContainText('Synthetic scope group');
  await expect(faq.locator('.workspace-faq-scope')).toContainText(faqScopeOwnership.project_group);
  // Nothing is owned at group level yet: say so instead of filling the tab with other levels' questions.
  await expect(faq.locator('[data-workspace-faq-section="own"]')).toHaveCount(0);
  await expect(faq.locator('[data-workspace-faq-inherited-only]')).toHaveText(text.faq_scope_inherited_only.replace('{level}', 'กลุ่มโครงการ'));
  const inheritedSection = faq.locator('[data-workspace-faq-section="inherited"]');
  await expect(inheritedSection.getByRole('heading', { name: text.faq_scope_inherited, exact: true })).toBeVisible();
  await expect(inheritedSection.locator('.workspace-faq-card')).toHaveCount(2);
  await expect(inheritedSection.locator('[data-workspace-question="corp_credit"]')).toContainText(text.inheritedFrom + 'องค์กร');
  await expect(inheritedSection.locator('[data-workspace-question="brand_signature"]')).toContainText(text.inheritedFrom + 'แบรนด์');
  await expect(faq.getByText(/โซลาร์|SenX|เงินสดใจดี/)).toHaveCount(0);
  // Inherited answers never offer a "new answer here" shortcut on a group tab.
  await expect(inheritedSection.getByRole('button', { name: text.newFaq, exact: true })).toHaveCount(0);
});

test('an empty project group FAQ explains how to add a question shared by every phase', async ({ page }) => {
  const faq = await openGroupFaq(page, []);
  await expect(faq.locator('[data-workspace-faq-scope]')).toHaveText('กลุ่มโครงการ');
  await expect(faq.locator('[data-workspace-faq-empty] p')).toHaveText(text.faq_scope_empty_group);
  await expect(faq.locator('[data-workspace-faq-empty] a')).toHaveAttribute('href', '/settings?section=bank');
  await expect(faq).not.toContainText(text.faq_empty);
  await expect(faq.locator('.workspace-faq-card')).toHaveCount(0);
  await expect(faq.getByText(/โซลาร์|SenX|เงินสดใจดี/)).toHaveCount(0);
});

test('a project FAQ lists its own level first and keeps ancestor answers in a separate section', async ({ page }) => {
  const id = 'prj_scope_phase';
  await page.route(new RegExp(`/content/workspace/project/${id}(\\?.*)?$`), route => {
    const level = 'project';
    route.fulfill({ json: { data: { ...projection(), entity: { kind: level, ref: id, name: { th: 'Synthetic scope project' }, scope_type: 'project', scope_id: id, grouping: null },
      phases: [], selected_phase: null } } });
  });
  await page.route(new RegExp(`/content/workspace/project/${id}/faq\\?.*$`), route => route.fulfill({ json: { data: {
    page_scope: { type: 'project', id }, selected_phase: null, next_cursor: null, unmatched_clusters: [], items: [
      own('project_location', 'Synthetic project ตั้งอยู่ที่ไหน'),
      { ...inherited('brand_promise', 'แบรนด์รับประกันคุณภาพอย่างไร', 'brand', 'Synthetic brand', 'แบรนด์รับประกัน 5 ปี'), own_level: true },
      inherited('corp_credit', 'ติดบูโรกู้ได้ไหม', 'corporate', 'SENA', 'SENA ประเมินเคสต่อเคส'),
    ] } } }));
  await page.route('**/content-workflow/items?**', route => route.fulfill({ json: { data: { scope: { level: 'project', id, phase: null }, items: [], next_cursor: null } } }));
  await page.goto(`/website/project/${id}?tab=faq`);
  const faq = page.locator('.workspace-faq');
  await expect(faq.locator('[data-workspace-faq-scope]')).toHaveText('โครงการ / เฟส');
  await expect(faq.locator('[data-workspace-faq-inherited-only]')).toHaveCount(0);
  const ownSection = faq.locator('[data-workspace-faq-section="own"]'), inheritedSection = faq.locator('[data-workspace-faq-section="inherited"]');
  await expect(ownSection.locator('.workspace-faq-card')).toHaveCount(2);
  // A question owned by this level stays here even when its current answer comes from above.
  await expect(ownSection.locator('[data-workspace-question="brand_promise"]')).toContainText(text.inheritedFrom + 'แบรนด์');
  await expect(inheritedSection.locator('.workspace-faq-card')).toHaveCount(1);
  await expect(inheritedSection.locator('[data-workspace-question="corp_credit"]')).toBeVisible();
  await expect(faq.locator('.workspace-faq-card').first()).toHaveAttribute('data-workspace-question', 'project_location');
});

test('a business standard question takes one owning business and submits it with the proposal', async ({ page }) => {
  const puts: { path: string; body: { changes: Record<string, unknown> } }[] = [];
  const question = (key: string) => ({ question_key: key, topic: 'identity', default_level: 'business', owner_scope_id: null, question_template: { th: key }, alt_questions: {}, answer_kind: 'text', fact_keys: [], property_types: [], is_core: false, show_on_project_pages: false, web_sort: 0, status: 'approved', revision: 1, version_author: null, ai_exposure: 'open' });
  const bank = { items: [{ ...question('solar_benefit'), owner_scope_id: 'solar', question_template: { th: 'โซลาร์ประหยัดค่าไฟได้อย่างไร' } }], topics: [{ code: 'identity', label: { th: 'Identity' } }], translations: [],
    scope_owners: { businesses: [{ id: 'residential', name: { th: 'ที่อยู่อาศัย' } }, { id: 'solar', name: { th: 'เสนา โซลาร์ เอนเนอร์ยี่' } }, { id: 'senx', name: { th: 'เซ็น เอกซ์' } }, { id: 'ngernsod_jaidee', name: { th: 'เงินสดใจดี' } }] } };
  await page.route('**/faq/questions', route => route.fulfill({ json: { data: bank } }));
  await page.route('**/faq/questions/solar_owner_ui', async route => {
    if (route.request().method() !== 'PUT') return route.fallback();
    puts.push({ path: new URL(route.request().url()).pathname, body: route.request().postDataJSON() });
    await route.fulfill({ json: { data: { ...question('solar_owner_ui'), status: 'proposed' } } });
  });
  await page.goto('/settings?section=bank');
  const bankSection = page.locator('.content-section').filter({ has: page.getByRole('heading', { name: text.bank, exact: true }) });
  await expect(bankSection.locator('.content-card')).toContainText('ธุรกิจ · เสนา โซลาร์ เอนเนอร์ยี่');
  await bankSection.locator('.content-toolbar button').click();
  await page.locator('#bank-key').fill('solar_owner_ui');
  const level = bankSection.locator('form select').filter({ has: page.locator('option[value="business"]') });
  await level.selectOption('business');
  const owner = bankSection.getByLabel('หน่วยธุรกิจที่เป็นเจ้าของคำถาม');
  await expect(owner).toBeVisible();
  await owner.selectOption('solar');
  await page.locator('#bank-question-th').fill('โซลาร์ช่วยประหยัดค่าไฟได้อย่างไร');
  await bankSection.locator('form button.primary').click();
  await expect.poll(() => puts.length).toBe(1);
  expect(puts[0].path.endsWith('/faq/questions/solar_owner_ui')).toBe(true);
  expect(puts[0].body.changes).toMatchObject({ default_level: 'business', owner_scope_id: 'solar' });
  expect(new URL(page.url(), origin).pathname).toBe('/settings');
});
