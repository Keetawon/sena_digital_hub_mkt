"use client";
import { useState } from "react";
import { contentScopeText } from "@/lib/content-scope-text";
import { useHubPermissions } from "./accounts";
import { request } from "./hub-request";
import { workspaceName, workspaceText as text } from "@/lib/unified-workspace";
import { TranslationReviewPanel, useFieldCatalog, type Locales, type Translation } from "./content-common";
import { promotionAudiences as audiences, promotionTiers, promotionReviewHint, promotionWindows as windows, tierOf, type BenefitItem, type PromotionReferences, type PromotionTier } from "./promotion-types";
import { PromotionScopeSummary } from "./promotion-scope-picker";

export type PromotionScope = { type: "project" | "brand" | "project_group" | "commercial_type"; id: string };
export type CommercialPromotion = { promotion_tier?: PromotionTier; owning_project_group_id?: string | null; programme_key?: string | null; all_active_projects?: boolean; campaign_name?: Locales; campaign_slug?: string | null; ads_campaign_code?: string | null; highlight_badge?: Locales; unit_scope_note?: Locales; benefit_items?: BenefitItem[]; banners?: { asset_id: string; caption?: Locales }[]; id: string; project_id?: string | null; owning_brand_id?: string | null; public_project_id: string | null; applicability_complete?: boolean; excluded_project_ids?: string[]; applies_via?: { scope_level: string }; scope?: { applicability_complete?: boolean; scope_hash: string; count: number; items: { id: string; public_id: string; label: Locales }[] }; synthetic?: boolean; draft_revision: number; audience?: string; targets?: PromotionScope[]; booking_from?: string | null; booking_to?: string | null; transfer_from?: string | null; transfer_to?: string | null; translations?: Translation[] };

export function PromotionCommercialFields<T extends CommercialPromotion>({ row, initialReferences, onSaved, onDirty, disabled = false, integrated = false }: {
  row: T; initialReferences: PromotionReferences; onSaved: (row: T) => void; onDirty: (dirty: boolean) => void; disabled?: boolean; integrated?: boolean;
}) {
  const permissions = useHubPermissions(), { catalog } = useFieldCatalog();
  const canEdit = integrated && permissions.can("promotions", "edit") && !disabled;
  const [bannerProject, setBannerProject] = useState(row.public_project_id ?? "");
  const sources = { project: initialReferences.projects, brand: initialReferences.brands, project_group: initialReferences.project_groups, commercial_type: initialReferences.commercial_types };
  async function reload() { onSaved(await request<T>(`v1/admin/promotions/${row.id}`)); }

  return <section className="registry-panel promo-section-card">
    {!integrated && <>
      <h3>กลุ่มเป้าหมายและขอบเขตโครงการ</h3>
      <p className="content-muted">{row.synthetic === false ? promotionReviewHint : "ข้อมูลตัวอย่างสำหรับทดสอบ"}</p>
      <dl className="registry-detail-list">
        <div><dt>กลุ่มเป้าหมาย</dt><dd>{audiences[row.audience ?? "general"] ?? "ยังไม่ระบุ"}</dd></div>
        <div><dt>ระดับโปรโมชัน</dt><dd>{promotionTiers[tierOf(row)]}</dd></div>
        {Object.entries(windows).map(([key, label]) => <div key={key}><dt>{label}</dt><dd>{row[key as keyof typeof windows] || "ยังไม่ระบุ"}</dd></div>)}
      </dl>
      <PromotionScopeSummary projects={row.scope?.items ?? []} count={row.scope?.count} excludedCount={row.excluded_project_ids?.length ?? 0} readOnly />
      {(row.applicability_complete === false || row.scope?.applicability_complete === false) && <p className="notice">{contentScopeText.scope_references_partial}</p>}
      {Boolean(row.targets?.length || row.excluded_project_ids?.length) && <details className="promo-exclusions">
        <summary>ดูเงื่อนไขขอบเขตที่บันทึกไว้</summary>
        {Boolean(row.targets?.length) && <ul>{row.targets?.map(target => {
          const selected = sources[target.type]?.find(item => item.id === target.id);
          return <li key={`${target.type}-${target.id}`}>{selected ? workspaceName(selected.label) : "รายการในขอบเขตที่บันทึกไว้"}</li>;
        })}</ul>}
        {Boolean(row.excluded_project_ids?.length) && <><h4>โครงการที่ยกเว้น</h4><ul>{row.excluded_project_ids?.map(id => {
          const project = initialReferences.projects?.find(item => item.id === id);
          return <li key={id}>{project ? workspaceName(project.label) : "โครงการที่บันทึกไว้"}</li>;
        })}</ul></>}
      </details>}
    </>}
    {permissions.can("projects", "edit") && canEdit && <div className="promo-banner-box">
      <strong>ภาพแบนเนอร์โปรโมชัน</strong>
      {!row.public_project_id && <label className="content-input" style={{ marginTop: 8 }}>{text.project}<select className="registry-input" value={bannerProject} onChange={event => setBannerProject(event.target.value)}><option value="">{text.project}</option>{row.scope?.items.map(project => <option key={project.id} value={project.public_id}>{workspaceName(project.label)}</option>)}</select></label>}
      {bannerProject && <p style={{ margin: "10px 0 0" }}><a className="button secondary" href={`/media?project=${encodeURIComponent(bannerProject)}&tab=upload&target_type=promotion&target_key=${row.id}&category=promotion_ad&usage=banner`}>อัปโหลดหรือเลือกแบนเนอร์โปรโมชัน</a></p>}
      <p className="field-help" style={{ marginBottom: 0 }}>ตรวจสอบสิทธิ์การใช้ภาพและยืนยันข้อมูลภาพก่อนแสดงแบนเนอร์ หากเปลี่ยนภาพ ต้องตรวจข้อมูลและข้อกฎหมายของร่างรุ่นใหม่ แบนเนอร์จะแสดงได้ถึงวันสิ้นสุดโปรโมชัน</p>
    </div>}
    {catalog && Boolean(row.translations?.length) && <details><summary>ตรวจและยืนยันคำแปลภาษาอังกฤษ</summary><TranslationReviewPanel items={row.translations ?? []} fields={catalog.items} canEdit={canEdit} onChanged={reload} onEditingChange={onDirty} /></details>}
  </section>;
}
