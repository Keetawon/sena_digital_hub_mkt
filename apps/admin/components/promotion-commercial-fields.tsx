"use client";
import { useEffect, useState } from "react";
import { ContentWorkflow } from "./content-workflow";
import { MediaRightsReview, MediaUploadField, type MediaUploadAsset } from "./media-upload-field";
import { contentScopeText } from "@/lib/content-scope-text";
import { useHubPermissions } from "./accounts";
import { request } from "./hub-request";
import { workspaceName } from "@/lib/unified-workspace";
import { TranslationReviewPanel, useFieldCatalog, type Locales, type Translation } from "./content-common";
import { promotionAudiences as audiences, promotionTiers, promotionReviewHint, promotionWindows as windows, tierOf, type BenefitItem, type PromotionReferences, type PromotionTier } from "./promotion-types";
import { PromotionScopeSummary } from "./promotion-scope-picker";

export type PromotionScope = { type: "project" | "brand" | "project_group" | "commercial_type"; id: string };
export type CommercialPromotion = { promotion_tier?: PromotionTier; owning_project_group_id?: string | null; programme_key?: string | null; all_active_projects?: boolean; campaign_name?: Locales; campaign_slug?: string | null; ads_campaign_code?: string | null; highlight_badge?: Locales; unit_scope_note?: Locales; benefit_items?: BenefitItem[]; banners?: { asset_id: string; caption?: Locales }[]; draft_banner?: (MediaUploadAsset & { media_revision: number; link_id: string; link_revision: number }) | null; id: string; project_id?: string | null; owning_brand_id?: string | null; public_project_id: string | null; applicability_complete?: boolean; excluded_project_ids?: string[]; applies_via?: { scope_level: string }; scope?: { applicability_complete?: boolean; scope_hash: string; count: number; items: { id: string; public_id: string; label: Locales }[] }; synthetic?: boolean; draft_revision: number; audience?: string; targets?: PromotionScope[]; booking_from?: string | null; booking_to?: string | null; transfer_from?: string | null; transfer_to?: string | null; translations?: Translation[] };

export function PromotionCommercialFields<T extends CommercialPromotion>({ row, initialReferences, onSaved, onDirty, disabled = false, draftBusy = false, integrated = false }: {
  row: T; initialReferences: PromotionReferences; onSaved: (row: T) => void; onDirty: (dirty: boolean) => void; disabled?: boolean; draftBusy?: boolean; integrated?: boolean;
}) {
  const permissions = useHubPermissions(), { catalog } = useFieldCatalog();
  const canEdit = integrated && permissions.can("promotions", "edit") && !disabled;
  const [active, setActive] = useState<Set<string>>(() => new Set());
  const banner = row.draft_banner;
  const dirty = active.size > 0;
  useEffect(() => { onDirty(dirty); return () => onDirty(false); }, [dirty, onDirty]);
  function editing(key: string, value: boolean) {
    setActive(previous => {
      if (previous.has(key) === value) return previous;
      const next = new Set(previous);
      if (value) next.add(key); else next.delete(key);
      return next;
    });
  }
  const otherActionActive = (key: string) => Array.from(active).some(owner => owner !== key);
  const independentReviewer = permissions.can("promotions", "approve");
  const bannerReviewBlocked = (key: string) => draftBusy || disabled && !independentReviewer || otherActionActive(key);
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
    {!integrated && banner && <MediaUploadField mode="single" label="ภาพแบนเนอร์โปรโมชัน"
      context={{ v: 1, kind: "promotion", ref: row.id }} assets={[banner]} readOnly />}
    {banner && <details>
      <summary>ตรวจข้อมูลและสิทธิ์ภาพแบนเนอร์</summary>
      {permissions.can("knowledge", "approve") && <MediaRightsReview assetId={banner.id} context={{ v: 1, kind: "promotion", ref: row.id }} disabled={bannerReviewBlocked("rights")}
        onEditingChange={value => editing("rights", value)} onChanged={reload} />}
      <ContentWorkflow target={{ kind: "asset", identity: { id: banner.id } }}
        label="ข้อมูลไฟล์แบนเนอร์" revision={banner.media_revision} disabled={bannerReviewBlocked("asset")}
        onEditingChange={value => editing("asset", value)} onReload={reload} />
      <ContentWorkflow target={{ kind: "asset_context", identity: { id: banner.link_id } }}
        label="การใช้ภาพเป็นแบนเนอร์" revision={banner.link_revision} disabled={bannerReviewBlocked("link")}
        onEditingChange={value => editing("link", value)} onReload={reload} />
    </details>}
    {permissions.can("projects", "view") && <p className="field-help"><a className="asset-file-link" href="/media">จัดการสื่อเพิ่มเติม</a></p>}
    {catalog && Boolean(row.translations?.length) && <details><summary>ตรวจและยืนยันคำแปลภาษาอังกฤษ</summary><TranslationReviewPanel items={row.translations ?? []} fields={catalog.items} canEdit={canEdit && !otherActionActive("translation")} onChanged={reload} onEditingChange={value => editing("translation", value)} /></details>}
  </section>;
}
