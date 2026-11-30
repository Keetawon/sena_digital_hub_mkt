import { expect, test } from '@playwright/test';
import { persona } from './content-workflow-fixtures';

const translate = '**/api/hub/v1/admin/content/translate-inline';

test('project translation uses unsaved Thai and leaves a newer English edit intact', async ({ page }) => {
  await persona(page, 'editor');
  const response = await page.request.get('/api/hub/v1/admin/projects');
  expect(response.ok()).toBeTruthy();
  const { data } = await response.json();
  await page.goto(`/website/project/${data[0].public_project_id}?tab=data`);
  const thai = page.locator('#public_name');
  const english = page.locator('#public_name_en');
  const field = english.locator('..');
  const button = field.getByRole('button', { name: 'แปลเป็นภาษาอังกฤษ', exact: true });
  await expect(thai).toBeEditable();
  await thai.fill('โครงการทดสอบ {project} เฟส 2');
  await english.fill('Previous draft');

  let release: () => void = () => {};
  const providerResponse = new Promise<void>(resolve => { release = resolve; });
  await page.route(translate, async route => {
    expect(route.request().postDataJSON()).toMatchObject({
      text_th: 'โครงการทดสอบ {project} เฟส 2', field_key: 'project.public_name',
    });
    await providerResponse;
    await route.fulfill({ json: { data: { english: 'Test development {project} phase 2', model: 'test', glossary_applied: 0 } } });
  });
  await button.click();
  await expect(field.getByRole('button', { name: 'กำลังแปล…', exact: true })).toBeDisabled();
  try { await english.fill('My newer edit'); } finally { release(); }
  await expect(field.getByRole('alert')).toContainText('ข้อความเปลี่ยนระหว่างแปล');
  await expect(english).toHaveValue('My newer edit');

  await page.unroute(translate);
  await page.route(translate, route => route.fulfill({ status: 503, json: { error: { message: 'ยังไม่ได้ตั้งค่าบริการแปลภาษา กรุณากรอกคำแปลภาษาอังกฤษด้วยตนเอง' } } }));
  await button.click();
  await expect(field.getByRole('alert')).toContainText('กรุณากรอกคำแปลภาษาอังกฤษด้วยตนเอง');
  await expect(english).toHaveValue('My newer edit');
  await expect(thai).toHaveValue('โครงการทดสอบ {project} เฟส 2');
});

test('brand description translation fills the English input beside its Thai source', async ({ page }) => {
  await persona(page, 'editor');
  const response = await page.request.get('/api/hub/v1/admin/brands');
  expect(response.ok()).toBeTruthy();
  const { data } = await response.json();
  await page.goto(`/website/brand/${data[0].public_brand_id}?tab=data`);
  const thai = page.locator('#brand-description');
  const english = page.locator('#brand-description-en');
  const text = 'ออกแบบบ้านให้อยู่สบาย';
  await thai.fill(text);
  await page.route(translate, route => {
    expect(route.request().postDataJSON()).toMatchObject({ text_th: text, field_key: 'brand.description' });
    return route.fulfill({ json: { data: { english: 'Designed for comfortable living', model: 'test', glossary_applied: 0 } } });
  });
  await english.locator('..').getByRole('button', { name: 'แปลเป็นภาษาอังกฤษ', exact: true }).click();
  await expect(english).toHaveValue('Designed for comfortable living');
});
