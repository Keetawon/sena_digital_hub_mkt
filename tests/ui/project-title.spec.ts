import { expect, test, type Page } from "@playwright/test";
import { emptyCapabilities, type HubAccount } from "../../apps/admin/lib/hub-permissions";
import { workspaceProjection } from "./unified-workspace-helpers";

// Every project heading leads with "(รหัสโครงการ) ชื่อโครงการ" (apps/admin/lib/project-display.ts).
const origin = "http://127.0.0.1:3000", publicId = "prj_title", groupName = "โครงการนำหน้าด้วยรหัส";
const phases = [
  { rem_project_id: "REM-A", public_project_id: publicId, name: { th: "เฟส 1" } },
  { rem_project_id: "REM-B", public_project_id: publicId, name: { th: "เฟส 2" } },
];

async function fixture(page: Page) {
  const account: HubAccount = { id: "88000000-0000-4000-8000-000000000002", status: "ACTIVE", hub_role: "viewer", display_name_th: "Title fixture caller", capabilities: { ...emptyCapabilities, published_consumer: true, can_manage_users: false, tabs: { knowledge: { view: true }, projects: { view: true } } } };
  const writes: string[] = [];
  await page.context().addCookies([{ name: "sena_local_persona", value: "viewer", url: origin }]);
  await page.route("**/api/hub/**", async route => {
    const url = new URL(route.request().url()), path = url.pathname.replace("/api/hub/v1/admin/", "");
    const done = (data: unknown) => route.fulfill({ json: { data } });
    if (url.pathname === "/api/hub/v1/me") return done(account);
    if (url.pathname.endsWith("/accounts/display-names")) return done([]);
    if (route.request().method() !== "GET") { writes.push(path); return route.fulfill({ status: 500, json: { error: { code: "unexpected_title_write" } } }); }
    if (path === "content/bu-notices") return done({ items: [], has_more: false });
    const entity = /^content\/workspace\/project\/([^/]+)(?:\/(faq|history))?$/.exec(path);
    if (entity) {
      const selected = url.searchParams.get("phase") === "REM-B" ? "REM-B" : "REM-A";
      if (entity[2] === "faq") return done({ page_scope: { type: "project", id: selected }, selected_phase: selected, items: [], next_cursor: null, unmatched_clusters: [], unmatched_next_cursor: null });
      if (entity[2] === "history") return done({ items: [], next_cursor: null });
      return done({ ...workspaceProjection({ public_project_id: publicId, public_name: { th: groupName }, source: { rem_project_id: "REM-A" } }),
        faq_only: true, tabs: ["faq", "history"], sections: [], phases, selected_phase: selected });
    }
    if (path === "content-workflow/items") return done({ scope: { level: "project", id: url.searchParams.get("id"), phase: url.searchParams.get("phase") }, items: [], next_cursor: null });
    if (path === "content/fields") return done({ items: [], can_manage: false });
    if (path === "faq/questions") return done({ items: [], topics: [], translations: [] });
    if (path === "faq/references") return done({ projects: [], brands: [], groups: [], unit_types: [], businesses: [] });
    if (path === "faq/corporate-contacts") return done([]);
    return done([]);
  });
  return writes;
}

test("project workspace heading and phase picker lead with the phase code", async ({ page }) => {
  const writes = await fixture(page);
  await page.goto(`/website/project/${publicId}?tab=faq&phase=REM-A`);
  const heading = page.locator(".unified-workspace > .workspace-heading");
  await expect(heading.locator("h1")).toHaveText(`(REM-A) ${groupName}`);
  await expect(heading.locator("h1 .project-code-prefix")).toHaveText("(REM-A)");
  // The separate "รหัสโครงการ …" badge is replaced by the code leading the heading.
  await expect(heading.locator(".km-code-badge")).toHaveCount(0);
  const picker = heading.locator("select");
  await expect(picker.locator("option")).toHaveText(["(REM-A) เฟส 1", "(REM-B) เฟส 2"]);
  await picker.selectOption("REM-B");
  await expect(heading.locator("h1")).toHaveText(`(REM-B) ${groupName}`);
  await expect(picker).toHaveValue("REM-B");
  expect(writes).toEqual([]);
});
