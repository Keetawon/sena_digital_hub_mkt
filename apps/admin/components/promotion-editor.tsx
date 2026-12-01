"use client";
import { useEffect, useRef, useState, type FormEvent } from "react";
import { useHubPermissions } from "./accounts";
import { AssetImage } from "./private-assets";
import { LocalMediaPreview, MediaUploadField, rasterUploadTypes, type MediaUploadAsset } from "./media-upload-field";
import { uploadAsset, type Asset } from "./project-assets";
import { UploadResult } from "./upload-evidence";
import type { UploadEvidence, UploadFileContext } from "../lib/upload-context";
import { request } from "./hub-request";
import { InlineTranslateButton } from "./content-common";
import { bangkokISO, dateTime, ErrorSummary, Field, localBangkok } from "./content-operations-shared";
import { workspaceName, workspaceText as text } from "@/lib/unified-workspace";
import { contentScopeText } from "@/lib/content-scope-text";
import { benefitLabels, benefitText, benefitUnits, promotionAudiences, promotionCodePrefixes, promotionReviewHint, promotionTextFields as textFields, promotionTiers, promotionWindows as windows, tierOf, type BenefitItem, type PromotionReferences, type PromotionTier } from "./promotion-types";
import { PromotionExclusions, PromotionTargetPicker, PromotionScopeSummary } from "./promotion-scope-picker";
import type { Promotion, Project, Brand, SuggestionInput } from "./promotions-workspace";
import type { CommercialPromotion, PromotionScope } from "./promotion-commercial-fields";

const examples: Record<PromotionTier, string> = { campaign: "เสนาซื้อง่าย จ่าย 0 บาท* · 11.11", corporate: "LivNex เช่าออมบ้าน · SENA Solar", brand: "เสนาคิทท์ ผ่อนล้านละ 2,500 บ./ด.*", project_group: "เฟล็กซี่ สาทร - เจริญนคร ทุกเฟส", project: "เฉพาะแปลงมุม โซนหน้าสวน 5 ยูนิตสุดท้าย" };
const presets = [
  ["discount_amount", "ส่วนลดเงินสด", "THB"], ["free_transfer_fee", "ฟรีค่าโอน", ""],
  ["free_common_fee", "ฟรีค่าส่วนกลาง", "months"], ["furniture", "ฟรีเฟอร์นิเจอร์", ""],
  ["gift", "บัตรกำนัล", "THB"], ["rate_subsidy", "ดอกเบี้ยพิเศษ", "percent"],
] as const;

function PromotionTextPair({ id, label, thaiLabel, th, en, onThai, onEnglish, fieldKey, maxLength,
  singleLine = false, required = false, invalid, disabled }: {
  id: string; label: string; thaiLabel?: string; th: string; en: string; onThai: (value: string) => void;
  onEnglish: (value: string) => void; fieldKey?: string; maxLength: number; singleLine?: boolean;
  required?: boolean; invalid?: boolean; disabled: boolean;
}) {
  const normalize = (input: string) => singleLine ? input.replace(/[\r\n]+/g, " ") : input;
  return <div className="content-bilingual">
    <div className="content-field">
      <div className="bilingual-label-header">
        <label htmlFor={id}>{thaiLabel ?? `${label} (ภาษาไทย)`}</label>
      </div>
      <textarea id={id} className="registry-input promo-autogrow" rows={singleLine ? 2 : 3} lang="th"
        value={th} maxLength={maxLength} required={required} aria-invalid={invalid} onChange={event => onThai(normalize(event.target.value))} />
    </div>
    <div className="content-field">
      <div className="bilingual-english-header">
        <label htmlFor={`${id}-en`}>{`${label} (ภาษาอังกฤษ)`}</label>
        <InlineTranslateButton thaiText={th} englishText={en} fieldKey={fieldKey} maxLength={maxLength}
          disabled={disabled} singleLine={singleLine} onTranslated={onEnglish} />
      </div>
      <textarea id={`${id}-en`} className="registry-input promo-autogrow" rows={singleLine ? 2 : 3} lang="en"
        value={en} maxLength={maxLength} onChange={event => onEnglish(normalize(event.target.value))} />
    </div>
  </div>;
}

type BannerSelection = File | MediaUploadAsset | null;

export function PromotionEditor({ promotion: initialPromotion, projects, brands, references, defaultProject, defaultBrand = "", defaultGroup = "", defaultTier, contextLocked = false, excludeProject, suggestion, onSaved, onDirty, disabled = false }: {
  promotion?: Promotion; projects: Project[]; brands: Brand[]; references: PromotionReferences; defaultProject: string; defaultBrand?: string; defaultGroup?: string;
  defaultTier?: PromotionTier; contextLocked?: boolean; excludeProject?: string | null; suggestion?: SuggestionInput | null;
  onSaved: (row: Promotion) => void; onDirty: (dirty: boolean) => void; disabled?: boolean;
}) {
  const permissions = useHubPermissions();
  const [savedDraft, setSavedDraft] = useState<Promotion>();
  const promotion = savedDraft ?? initialPromotion;
  const [bannerSelection, setBannerSelection] = useState<BannerSelection>();
  const [bannerError, setBannerError] = useState("");
  const [bannerBusy, setBannerBusy] = useState(false), [bannerWaiting, setBannerWaiting] = useState(false);
  const [bannerUpload, setBannerUpload] = useState<UploadEvidence | null>(null);
  const canEditBanner = permissions.can("projects", "edit");
  const bannerContext: UploadFileContext = { v: 1, kind: "promotion", ref: promotion?.id ?? null };
  const [tier, setTier] = useState<PromotionTier>(promotion ? tierOf(promotion) : defaultTier ?? (defaultBrand ? "brand" : defaultGroup ? "project_group" : "project"));
  const [projectId, setProjectId] = useState(promotion?.project_id ?? defaultProject);
  const [brandId, setBrandId] = useState(promotion?.owning_brand_id ?? defaultBrand);
  const [groupId, setGroupId] = useState(promotion?.owning_project_group_id ?? defaultGroup);
  const [programme, setProgramme] = useState(promotion?.programme_key ?? "");
  const [allProjects, setAllProjects] = useState(promotion?.all_active_projects ?? false);
  const [targets, setTargets] = useState<PromotionScope[]>(promotion?.targets ?? []);
  const [excluded, setExcluded] = useState([...new Set([...(promotion?.excluded_project_ids ?? []), ...(excludeProject ? [excludeProject] : [])])]);
  const [audience, setAudience] = useState(promotion?.audience ?? "general");
  const [scopeOpen, setScopeOpen] = useState(!promotion || Boolean(excludeProject));
  const [scopeDirty, setScopeDirty] = useState(Boolean(excludeProject));
  const [copyDirty, setCopyDirty] = useState(false);
  const [scope, setScope] = useState(promotion?.scope), [scopeError, setScopeError] = useState("");
  const [inclusionChanged, setInclusionChanged] = useState(false);
  const [includedProjects, setIncludedProjects] = useState<NonNullable<CommercialPromotion["scope"]>["items"]>([]);
  const previousInclusion = useRef("");
  const [scopePending, setScopePending] = useState(false);
  const [customCode, setCustomCode] = useState(false);
  const [dates, setDates] = useState<Record<keyof typeof windows, string>>({ booking_from: promotion?.booking_from ?? "", booking_to: promotion?.booking_to ?? "", transfer_from: promotion?.transfer_from ?? "", transfer_to: promotion?.transfer_to ?? "" });
  const [items, setItems] = useState<BenefitItem[]>(promotion?.benefit_items?.length ? promotion.benefit_items : [{ benefit_type: promotion?.benefit_type ?? "other", benefit_value: promotion?.benefit_value ?? null, benefit_unit: promotion?.benefit_unit ?? null, label: {} }]);
  const [english, setEnglish] = useState<Record<string, string>>(() => ({
    ...Object.fromEntries(Object.keys(textFields).map(key => [key, promotion?.[key as keyof typeof textFields]?.en ?? ""])),
    campaignName: promotion?.campaign_name?.en ?? "", highlight: promotion?.highlight_badge?.en ?? "", unitNote: promotion?.unit_scope_note?.en ?? "",
  }));
  const [value, setValue] = useState(() => ({ code: promotion?.code ?? "", title: promotion?.title?.th ?? suggestion?.text.title ?? "", summary: promotion?.summary?.th ?? suggestion?.text.summary ?? "", conditions_public: promotion?.conditions_public?.th ?? suggestion?.text.conditions_public ?? "", legal_terms: promotion?.legal_terms?.th ?? "", disclaimer: promotion?.disclaimer?.th ?? "", highlight: promotion?.highlight_badge?.th ?? "", unitNote: promotion?.unit_scope_note?.th ?? "", campaignName: promotion?.campaign_name?.th ?? "", campaignSlug: promotion?.campaign_slug ?? "", adsCode: promotion?.ads_campaign_code ?? "", starts_at: localBangkok(promotion?.starts_at), ends_at: localBangkok(promotion?.ends_at), priority: String(promotion?.priority ?? 0), source_offer_key: promotion?.source_offer_key ?? "" }));
  const [stackable, setStackable] = useState(promotion?.stackable ?? false), [synthetic, setSynthetic] = useState(promotion?.synthetic ?? false);
  const [busy, setBusy] = useState(false), [error, setError] = useState(""), [invalid, setInvalid] = useState<{ id: string; label: string }[]>([]);
  const locked = Boolean(promotion || suggestion || contextLocked);
  const globalTier = tier === "campaign" || tier === "corporate";
  const programmeScope = tier === "corporate" && Boolean(programme);
  function changed() { setCopyDirty(true); onDirty(true); }
  function update(key: keyof typeof value, next: string) { setValue(previous => ({ ...previous, [key]: next })); changed(); }
  function updateEnglish(key: string, next: string) { setEnglish(previous => ({ ...previous, [key]: next })); changed(); }
  function scopeChanged() { setScopeDirty(true); onDirty(true); }
  function inclusionEdited() { setInclusionChanged(true); scopeChanged(); }
  function chooseTier(next: PromotionTier) { setTier(next); setTargets([]); setExcluded([]); setProgramme(""); setAllProjects(false); inclusionEdited(); }
  function benefit(index: number, patch: Partial<BenefitItem>) { setItems(previous => previous.map((item, i) => i === index ? { ...item, ...patch } : item)); changed(); }
  function addBenefit(type = "other", label = "", unit = "") {
    const preset = type !== "other" || Boolean(label) || Boolean(unit);
    const nextItem: BenefitItem = { benefit_type: type, benefit_value: null, benefit_unit: unit || null, label: label ? { th: label } : {} };
    const first = items[0];
    const firstEmpty = items.length === 1 && first.benefit_type === "other" && (first.benefit_value == null || first.benefit_value === "") && !first.benefit_unit && !first.label?.th?.trim() && !first.label?.en?.trim();
    if (preset && firstEmpty) { setItems([nextItem]); changed(); return; }
    if (items.length < 20) { setItems(previous => [...previous, nextItem]); changed(); }
  }
  useEffect(() => { if (excludeProject) onDirty(true); }, [excludeProject, onDirty]);
  useEffect(() => {
    if (promotion && !scopeOpen) { setScope(promotion.scope); setScopeError(""); setScopePending(false); return; }
    let active = true; setScopeError(""); setScope(undefined);
    // Excluding a project leaves it eligible to be checked again. Keep the
    // options mounted so keyboard focus stays on the checkbox during preview.
    const inclusion = JSON.stringify([tier, projectId, brandId, groupId, programme, allProjects, targets]);
    if (previousInclusion.current !== inclusion) {
      previousInclusion.current = inclusion;
      setIncludedProjects([]);
    }
    if (!promotion && (tier === "project" && !projectId || tier === "brand" && !brandId || tier === "project_group" && !groupId) ||
      tier === "campaign" && !allProjects && targets.length === 0) { setScopePending(false); return; }
    const body = promotion ? { promotion_id: promotion.id, expected_revision: promotion.draft_revision, targets, excluded_project_ids: excluded,
      ...(tier === "corporate" ? { programme_key: programme || null } : {}), ...(["campaign", "corporate"].includes(tier) ? { all_active_projects: allProjects } : {}) } : {
      promotion_tier: tier, project_id: tier === "project" ? projectId : null, owning_brand_id: tier === "brand" ? brandId : null,
      owning_project_group_id: tier === "project_group" ? groupId : null, programme_key: tier === "corporate" ? programme || null : null,
      all_active_projects: ["campaign", "corporate"].includes(tier) && allProjects, targets, excluded_project_ids: excluded,
    };
    setScopePending(true);
    const resolve = (input: typeof body) => request<NonNullable<CommercialPromotion["scope"]>>("v1/admin/promotions/resolve", "POST", input);
    const effective = resolve(body);
    // With exclusions, resolve the selectable projects independently under the
    // caller's permissions. Only the effective response drives the preview.
    const candidates = excluded.length ? resolve({ ...body, excluded_project_ids: [] }) : effective;
    Promise.allSettled([effective, candidates]).then(([result, inclusion]) => {
      if (!active) return;
      setScopePending(false);
      if (result.status === "fulfilled") setScope(result.value);
      else setScopeError(result.reason.message);
      if (inclusion.status === "fulfilled") {
        setIncludedProjects(inclusion.value.items);
        if (inclusionChanged && inclusion.value.applicability_complete !== false) {
          const available = new Set(inclusion.value.items.map(p => p.id));
          const kept = excluded.filter(id => available.has(id));
          if (kept.length !== excluded.length) setExcluded(kept);
        }
      } else if (result.status === "fulfilled") setIncludedProjects(result.value.items);
    });
    return () => { active = false; };
  }, [promotion, scopeOpen, tier, projectId, brandId, groupId, programme, allProjects, targets, excluded, inclusionChanged]);
  async function applyBanner(row: Promotion, selection: BannerSelection) {
    setBannerBusy(true); setBannerError("");
    let selected = selection;
    try {
      if (selected instanceof File) {
        const result = await uploadAsset(selected, { v: 1, kind: "promotion", ref: row.id }, setBannerWaiting);
        selected = result.asset;
        setBannerSelection(selected);
        setBannerUpload(result.upload);
      }
      const updated = await request<Promotion>(`v1/admin/promotions/${row.id}/banner`, "PUT", {
        expected_revision: row.draft_revision, asset_id: selected?.id ?? null,
      });
      onDirty(false); onSaved(updated);
      setSavedDraft(updated);
      setBannerSelection(undefined);
    } catch (cause) {
      setBannerError(`บันทึกร่างแล้ว แต่ยังเปลี่ยนแบนเนอร์ไม่สำเร็จ · ${cause instanceof Error ? cause.message : "กรุณาลองอีกครั้ง"}`);
    } finally {
      setBannerBusy(false); setBannerWaiting(false);
    }
  }

  async function stageBanner(selection: BannerSelection) {
    setBannerSelection(selection); setBannerError(""); setBannerUpload(null); onDirty(true);
    if (promotion && !copyDirty && !scopeDirty) await applyBanner(promotion, selection);
  }

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (busy || bannerBusy || disabled) return;
    const fields = Array.from(event.currentTarget.elements).filter((field): field is HTMLInputElement | HTMLSelectElement | HTMLTextAreaElement => field instanceof HTMLInputElement || field instanceof HTMLSelectElement || field instanceof HTMLTextAreaElement);
    const errors = fields.filter(field => !field.validity.valid).map(field => ({ id: field.id, label: field.labels?.[0]?.textContent ?? "ตรวจสอบช่องข้อมูล" }));
    if (value.starts_at && value.ends_at && value.starts_at >= value.ends_at) errors.push({ id: "promotion-ends_at", label: "เวลาสิ้นสุดต้องอยู่หลังเวลาเริ่มต้น" });
    for (const [from, to] of [["booking_from", "booking_to"], ["transfer_from", "transfer_to"]] as const) {
      if (Boolean(dates[from]) !== Boolean(dates[to]) || dates[from] > dates[to]) errors.push({ id: `promotion-${from}`, label: "ระบุวันเริ่มและสิ้นสุดเป็นคู่ โดยวันสิ้นสุดไม่อยู่ก่อนวันเริ่ม" });
    }
    if (items.some(item => item.benefit_type === "discount_pct" && Number(item.benefit_value) > 100)) errors.push({ id: "promotion-benefit_value", label: "ส่วนลดร้อยละต้องไม่เกิน 100" });
    setInvalid(errors); if (errors.length) { setError("กรุณาตรวจสอบข้อมูลก่อนบันทึก"); return; }
    setBusy(true); setError("");
    const cleanLocale = (prior: Record<string, string | undefined> | undefined, key: "campaignName" | "highlight" | "unitNote") => {
      const next: Record<string, string> = {};
      for (const [loc, textVal] of Object.entries({ ...prior, th: value[key], en: english[key] })) {
        if (typeof textVal === "string" && textVal.trim()) next[loc] = textVal;
      }
      return next;
    };
    const payload = {
      ...(promotion ? { expected_revision: promotion.draft_revision } : { promotion_tier: tier, project_id: tier === "project" ? projectId : null, owning_brand_id: tier === "brand" ? brandId : null, owning_project_group_id: tier === "project_group" ? groupId : null, ...(customCode ? { code: value.code } : {}), synthetic,
        ...(suggestion ? { suggestion: { kind: suggestion.kind, ref: suggestion.ref, phase: suggestion.phase, candidate_id: suggestion.candidate_id, source: suggestion.source } } : {}) }),
      ...Object.fromEntries(Object.keys(textFields).map(key => [key, { ...(promotion?.[key as keyof typeof textFields] ?? {}), th: value[key as keyof typeof textFields], en: english[key] }])),
      ...(["corporate", "campaign"].includes(tier) ? { all_active_projects: allProjects } : {}), ...(tier === "corporate" ? { programme_key: programme || null } : {}),
      campaign_name: tier === "campaign" ? cleanLocale(promotion?.campaign_name, "campaignName") : promotion?.campaign_name ?? {}, campaign_slug: value.campaignSlug || null, ads_campaign_code: value.adsCode || null,
      highlight_badge: cleanLocale(promotion?.highlight_badge, "highlight"),
      unit_scope_note: tier === "project" ? cleanLocale(promotion?.unit_scope_note, "unitNote") : {},
      benefit_items: items, benefit_type: items[0]?.benefit_type ?? "other", benefit_value: items[0]?.benefit_value ?? null, benefit_unit: items[0]?.benefit_unit ?? null,
      audience, targets, excluded_project_ids: excluded, ...Object.fromEntries(Object.entries(dates).map(([key, val]) => [key, val || null])),
      stackable, priority: Number(value.priority), source_offer_key: value.source_offer_key || null,
      starts_at: promotion && value.starts_at === localBangkok(promotion.starts_at) ? promotion.starts_at : bangkokISO(value.starts_at),
      ends_at: promotion && value.ends_at === localBangkok(promotion.ends_at) ? promotion.ends_at : bangkokISO(value.ends_at),
    };
    try {
      if (savedDraft && !copyDirty && !scopeDirty && bannerSelection !== undefined) {
        await applyBanner(savedDraft, bannerSelection);
        return;
      }
      const row = await request<Promotion>(promotion ? `v1/admin/promotions/${promotion.id}` : "v1/admin/promotions", promotion ? "PATCH" : "POST", payload);
      if (bannerSelection === undefined) { onDirty(false); onSaved(row); return; }
      setSavedDraft(row); setCopyDirty(false); setScopeDirty(false); setInclusionChanged(false);
      await applyBanner(row, bannerSelection);
    }
    catch (e) { setError(e instanceof Error ? e.message : "บันทึกไม่สำเร็จ ข้อมูลที่กรอกยังอยู่"); } finally { setBusy(false); }
  }
  const allowedTargets = promotion?.scope_target_types ?? (promotion ? ["project", "brand", "project_group", "commercial_type"] : tier === "project" ? ["commercial_type"] : ["brand", "project_group"].includes(tier) ? [] : ["project", "brand", "project_group", "commercial_type"]);
  const exampleMonth = localBangkok(new Date().toISOString()).slice(2, 7).replace("-", "");
  const verifyingExclusions = inclusionChanged && excluded.length > 0 && scopePending;
  const localBanner = typeof File !== "undefined" && bannerSelection instanceof File ? bannerSelection : null;
  const banner = bannerSelection === undefined ? promotion?.draft_banner
    : bannerSelection && !(bannerSelection instanceof File) ? bannerSelection : null;
  const invalidField = (id: string) => invalid.some(field => field.id === id) || undefined;
  return <div className="promo-editor-layout">
    <form className="content-form registry-panel promo-section-card promo-unified-form" noValidate onSubmit={submit}>
      <h3>{promotion ? `แก้ไขร่างโปรโมชัน · รุ่น ${promotion.draft_revision}` : "สร้างร่างโปรโมชัน"}</h3>
      {promotion && <p className="content-muted">{promotion.synthetic === false ? promotionReviewHint : "ข้อมูลตัวอย่างสำหรับทดสอบ"}</p>}
      <p className="content-muted">บันทึกร่างที่ยังกรอกไม่ครบไว้ก่อนได้ เมื่อพร้อมเผยแพร่จึงส่งตรวจข้อมูลและข้อกฎหมายของรุ่นปัจจุบัน</p>
      {suggestion && <p className="notice">{text.promotion_suggestion_source} · {text.promotion_confirm_numbers}</p>}
      <ErrorSummary message={error} fields={invalid} />
      <fieldset disabled={busy || disabled}>
        {!promotion && <fieldset className="promo-tier-choices"><legend>เลือกระดับโปรโมชัน</legend>{Object.entries(promotionTiers).map(([key, label]) => <label key={key} className="promo-tier-choice" data-selected={tier === key}><input type="radio" name="promotion-tier" value={key} checked={tier === key} disabled={locked} onChange={() => { chooseTier(key as PromotionTier); }} /><strong>{label}</strong><span>{examples[key as PromotionTier]}</span></label>)}</fieldset>}
        <section className="promo-form-group"><h4 className="promo-form-group-title">1. ข้อมูลและเจ้าของโปรโมชัน</h4><div className="content-grid">
          <Field id="promotion-owner" label={text.promotion_owner}><select id="promotion-owner" className="registry-input" value={tier} disabled={locked} onChange={e => { chooseTier(e.target.value as PromotionTier); }}>{Object.entries(promotionTiers).map(([key, label]) => <option key={key} value={key}>{key === "project" ? text.promotion_owner_project : key === "brand" ? text.promotion_owner_brand : label}</option>)}</select></Field>
          {tier === "project" && <Field id="promotion-project" label="โครงการ"><select id="promotion-project" className="registry-input" value={projectId} required disabled={locked} onChange={e => { setProjectId(e.target.value); setTargets([]); setExcluded([]); scopeChanged(); }}><option value="">เลือกโครงการ</option>{projects.map(project => <option key={project.id} value={project.id}>{project.public_name?.th || project.public_name?.en || project.source_name || text.project}</option>)}</select></Field>}
          {tier === "brand" && <Field id="promotion-brand" label={text.brand}><select id="promotion-brand" className="registry-input" value={brandId} required disabled={locked} onChange={e => { setBrandId(e.target.value); setTargets([]); setExcluded([]); scopeChanged(); }}><option value="">เลือกแบรนด์</option>{brands.map(brand => <option key={brand.id} value={brand.id}>{workspaceName(brand.label)}</option>)}</select></Field>}
          {tier === "project_group" && <Field id="promotion-project-group" label="กลุ่มโครงการ"><select id="promotion-project-group" className="registry-input" value={groupId} required disabled={locked} onChange={e => { setGroupId(e.target.value); setTargets([]); setExcluded([]); scopeChanged(); }}><option value="">เลือกกลุ่มโครงการ</option>{references.project_groups?.map(group => {
            const label = workspaceName(group.label).trim();
            return <option key={group.id} value={group.id}>{label && label !== "—" && label !== group.id ? `(${group.id}) ${label}` : group.id}</option>;
          })}</select></Field>}
          {tier === "corporate" && <Field id="promotion-programme" label="โปรแกรมขององค์กร"><select id="promotion-programme" className="registry-input" value={programme} onChange={e => { setProgramme(e.target.value); if (e.target.value) { setTargets([]); setAllProjects(false); } inclusionEdited(); }}><option value="">ทุกโครงการที่เปิดใช้งาน หรือเลือกขอบเขตเอง</option>{references.programmes?.map(programme => <option key={programme.id ?? programme.key} value={programme.id ?? programme.key}>{workspaceName(programme.label)}</option>)}</select></Field>}
          <div className="promo-code-choice">
            {!promotion && <>{!customCode && <p>สร้างรหัสอัตโนมัติเมื่อบันทึก (เช่น PRM-{promotionCodePrefixes[tier]}-{exampleMonth}-001)</p>}
              <label className="registry-check"><input type="checkbox" checked={customCode} onChange={e => { setCustomCode(e.target.checked); changed(); }} />กำหนดรหัสโปรโมชันเอง</label></>}
            {(promotion || customCode) && <Field id="promotion-code" label="รหัสโปรโมชัน" hint={promotion ? undefined : "ใช้ตัวอักษรภาษาอังกฤษพิมพ์ใหญ่ ตัวเลข ขีดกลาง หรือขีดล่าง หากเว้นว่าง ระบบจะสร้างรหัสให้เมื่อบันทึก"}>
              <input id="promotion-code" className="registry-input" value={value.code} disabled={Boolean(promotion)} maxLength={80} pattern={"[A-Z0-9][A-Z0-9_\\-]{0,79}"} aria-invalid={invalidField("promotion-code")} onChange={e => update("code", e.target.value)} />
            </Field>}
          </div>
          {tier === "campaign" && <><PromotionTextPair id="promotion-campaign-name" label="ชื่อแคมเปญ" th={value.campaignName} en={english.campaignName} maxLength={300} singleLine required={Boolean(english.campaignName.trim())} onThai={next => update("campaignName", next)} onEnglish={next => updateEnglish("campaignName", next)} disabled={busy || disabled} /><Field id="promotion-campaign-slug" label="ชื่อแคมเปญในลิงก์" hint="ภาษาอังกฤษตัวเล็ก ตัวเลข และขีดกลาง"><input id="promotion-campaign-slug" className="registry-input" maxLength={120} pattern="[a-z0-9]+(?:-[a-z0-9]+)*" value={value.campaignSlug} onChange={e => update("campaignSlug", e.target.value)} /></Field><Field id="promotion-ads-code" label="รหัสแคมเปญโฆษณาอ้างอิง" hint="ข้อมูลอ้างอิง ไม่เชื่อมการอนุมัติงบโฆษณา"><input id="promotion-ads-code" className="registry-input" maxLength={200} value={value.adsCode} onChange={e => update("adsCode", e.target.value)} /></Field></>}
          {tier === "project" && <PromotionTextPair id="promotion-unit-note" label="เงื่อนไขแปลงหรือยูนิตที่ร่วมรายการ" thaiLabel="เงื่อนไขแปลงหรือยูนิตที่ร่วมรายการ" th={value.unitNote} en={english.unitNote} maxLength={2000} onThai={next => update("unitNote", next)} onEnglish={next => updateEnglish("unitNote", next)} disabled={busy || disabled} />}
        </div></section>
        <section className="promo-form-group">
          <MediaUploadField mode="single" label="ภาพแบนเนอร์โปรโมชัน" context={bannerContext}
            hint="แนะนำสัดส่วน 16:9 · ภาพใหม่รอตรวจสิทธิ์"
            files={localBanner ? [localBanner] : []} assets={banner ? [banner] : []}
            readOnly={!canEditBanner} disabled={disabled || busy} busy={bannerBusy} waiting={bannerWaiting}
            error={bannerError} result={<UploadResult value={bannerUpload} />}
            onFiles={files => stageBanner(files[0])}
            onRemoveFile={() => { void stageBanner(null); }}
            onRemoveAsset={canEditBanner ? () => stageBanner(null) : undefined}
            library={{
              load: async () => (await request<(Asset & { metadata_state: string; marketing_publication: boolean; ai_exposure: string })[]>("v1/admin/assets"))
                .filter(asset => (rasterUploadTypes.some(mime => mime === asset.mime_type) || ["image/gif", "image/avif"].includes(asset.mime_type))
                  && asset.media_category === "promotion_ad" && asset.metadata_state === "confirmed"
                  && asset.marketing_publication && asset.ai_exposure !== "internal"),
              choose: stageBanner,
            }}
            actions={bannerError && promotion && bannerSelection !== undefined && !copyDirty && !scopeDirty && <button
              type="button" className="button secondary" disabled={busy || bannerBusy}
              onClick={() => void applyBanner(promotion, bannerSelection)}>ลองบันทึกแบนเนอร์อีกครั้ง</button>} />
          {!promotion && canEditBanner && <p className="field-help">ภาพที่เลือกจะแนบเมื่อบันทึกร่างโปรโมชัน</p>}
        </section>
        <section className="promo-form-group promo-scope-editor"><div className="promo-section-head"><h4>กลุ่มเป้าหมายและขอบเขตโครงการ</h4>{!scopeOpen && <button type="button" className="button secondary" onClick={() => setScopeOpen(true)}>แก้ไขขอบเขตและช่วงเวลา</button>}</div>
          <p>{text.promotion_owner}: {promotionTiers[tier]}</p>
          {(promotion?.applicability_complete === false || scope?.applicability_complete === false) && <p className="notice">{contentScopeText.scope_references_partial}</p>}
          {scopeDirty && <p className="notice">{text.promotion_scope_pending}</p>}
          {scopeOpen && <>
            <Field id="promotion-audience" label="กลุ่มเป้าหมาย"><select id="promotion-audience" className="registry-input" value={audience} onChange={e => { setAudience(e.target.value); scopeChanged(); }}>
              {Object.entries(promotionAudiences).filter(([key]) => key !== "investor" || promotion?.audience === "investor").map(([key, label]) => <option value={key} key={key}>{label}</option>)}
            </select></Field>
            {globalTier && !programmeScope && <label className="registry-check"><input type="checkbox" checked={allProjects} onChange={e => { setAllProjects(e.target.checked); if (e.target.checked) setTargets([]); inclusionEdited(); }} />ทุกโครงการที่เปิดใช้งาน</label>}
            {!allProjects && !programmeScope && <PromotionTargetPicker references={references} targets={targets} allowed={allowedTargets} ownerProject={tier === "project" ? projectId : ""}
              onChange={next => { setTargets(next); inclusionEdited(); }} />}
            <PromotionExclusions choices={includedProjects} excluded={excluded} references={references} onChange={ids => { setExcluded(ids); scopeChanged(); }} />
            {promotion && <div className="content-actions"><button type="button" className="button secondary" onClick={() => { setAudience(promotion.audience ?? "general"); setTargets(promotion.targets ?? []); setExcluded(promotion.excluded_project_ids ?? []); setDates({ booking_from: promotion.booking_from ?? "", booking_to: promotion.booking_to ?? "", transfer_from: promotion.transfer_from ?? "", transfer_to: promotion.transfer_to ?? "" }); setProgramme(promotion.programme_key ?? ""); setAllProjects(promotion.all_active_projects ?? false); setInclusionChanged(false); setScopeOpen(false); setScopeDirty(false); onDirty(copyDirty || bannerSelection !== undefined); }}>ยกเลิก</button><button disabled={verifyingExclusions || bannerBusy} type="submit" className="button primary">บันทึกขอบเขตและช่วงเวลา</button></div>}
          </>}
        </section>
        <section className="promo-form-group"><h4 className="promo-form-group-title">2. สิทธิประโยชน์และระยะเวลาแคมเปญ</h4>
          <div className="promo-presets" aria-label="สิทธิประโยชน์ที่ใช้บ่อย">{presets.map(([type, label, unit]) => <button key={type} type="button" className="promo-pill" disabled={items.length >= 20} onClick={() => addBenefit(type, label, unit)}>{label}</button>)}</div>
          {items.map((item, index) => <fieldset key={`${items.length}:${index}`} className="promo-benefit-item"><legend>สิทธิประโยชน์รายการที่ {index + 1}</legend><div className="content-grid">
            <Field id={index ? `promotion-benefit_type-${index}` : "promotion-benefit_type"} label={index ? `ประเภทสิทธิประโยชน์ ${index + 1}` : "ประเภทสิทธิประโยชน์"}><select id={index ? `promotion-benefit_type-${index}` : "promotion-benefit_type"} className="registry-input" value={item.benefit_type} onChange={e => benefit(index, { benefit_type: e.target.value })}>{Object.entries(benefitLabels).map(([key, label]) => <option key={key} value={key}>{label}</option>)}</select></Field>
            <Field id={index ? `promotion-benefit_value-${index}` : "promotion-benefit_value"} label={index ? `มูลค่าสิทธิประโยชน์ ${index + 1}` : "มูลค่าสิทธิประโยชน์"} hint="วางตัวเลขมีลูกน้ำได้ · ทศนิยมไม่เกิน 2 ตำแหน่ง"><input id={index ? `promotion-benefit_value-${index}` : "promotion-benefit_value"} className="registry-input" inputMode="decimal" pattern="(?:0|[1-9][0-9]{0,11})(?:\.[0-9]{1,2})?" value={item.benefit_value ?? ""} onChange={e => benefit(index, { benefit_value: e.target.value.replaceAll(",", "") || null })} /></Field>
            <Field id={index ? `promotion-benefit_unit-${index}` : "promotion-benefit_unit"} label={index ? `หน่วยสิทธิประโยชน์ ${index + 1}` : "หน่วยสิทธิประโยชน์"}><select id={index ? `promotion-benefit_unit-${index}` : "promotion-benefit_unit"} className="registry-input" value={item.benefit_unit ?? ""} onChange={e => benefit(index, { benefit_unit: e.target.value || null })}><option value="">ไม่ระบุ</option>{Object.entries(benefitUnits).map(([key, label]) => <option key={key} value={key}>{label}</option>)}</select></Field>
            <PromotionTextPair id={`promotion-benefit-label-${index}`} label={`ข้อความสิทธิประโยชน์ ${index + 1}`} th={item.label.th ?? ""} en={item.label.en ?? ""} maxLength={300} singleLine onThai={next => benefit(index, { label: { ...item.label, th: next } })} onEnglish={next => benefit(index, { label: { ...item.label, en: next } })} disabled={busy || disabled} />
          </div>{items.length > 1 && <button type="button" className="button secondary" onClick={() => { setItems(previous => previous.filter((_, i) => i !== index)); changed(); }}>ลบรายการที่ {index + 1}</button>}</fieldset>)}
          <button type="button" className="button secondary" disabled={items.length >= 20} onClick={() => addBenefit()}>+ เพิ่มรายการสิทธิประโยชน์</button>
          <div className="content-grid"><PromotionTextPair id="promotion-highlight" label="คำโปรยไฮไลต์บนการ์ด" thaiLabel="คำโปรยไฮไลต์บนการ์ด" th={value.highlight} en={english.highlight} maxLength={300} singleLine onThai={next => update("highlight", next)} onEnglish={next => updateEnglish("highlight", next)} disabled={busy || disabled} /><Field id="promotion-priority" label="ลำดับความสำคัญ"><input id="promotion-priority" className="registry-input" inputMode="numeric" pattern="[0-9]+" value={value.priority} onChange={e => update("priority", e.target.value)} /></Field>
            {(["starts_at", "ends_at"] as const).map(key => <Field key={key} id={`promotion-${key}`} label={key === "starts_at" ? "เริ่มใช้สิทธิ์" : "สิ้นสุดสิทธิ์ (ไม่รวมเวลานี้)"} hint="เวลาประเทศไทย"><input id={`promotion-${key}`} className="registry-input" type="datetime-local" required value={value[key]} aria-invalid={invalidField(`promotion-${key}`)} onChange={e => update(key, e.target.value)} /></Field>)}
            {Object.entries(windows).map(([key, label]) => <Field key={key} id={`promotion-${key}`} label={label}><input id={`promotion-${key}`} className="registry-input" type="date" value={dates[key as keyof typeof dates]} onChange={e => { setDates(previous => ({ ...previous, [key]: e.target.value })); scopeChanged(); }} /></Field>)}
            <Field id="promotion-source_offer_key" label="รหัสข้อเสนอจากต้นทาง"><input id="promotion-source_offer_key" className="registry-input" value={value.source_offer_key} onChange={e => update("source_offer_key", e.target.value)} /></Field>
            <label className="registry-check"><input type="checkbox" checked={stackable} onChange={e => { setStackable(e.target.checked); changed(); }} />ใช้ร่วมกับโปรโมชันอื่นได้ตามเงื่อนไข</label>
          </div>
        </section>
        <section className="promo-form-group"><h4 className="promo-form-group-title">3. ข้อความสื่อสารโปรโมชัน</h4>
          {Object.entries(textFields).map(([key, label]) => <PromotionTextPair key={key} id={`promotion-${key}`} label={label}
            th={value[key as keyof typeof textFields]} en={english[key]} fieldKey={`promotion.${key}`} maxLength={20000}
            singleLine={key === "title"} required={key === "title"} invalid={invalidField(`promotion-${key}`)}
            onThai={next => update(key as keyof typeof textFields, next)} onEnglish={next => updateEnglish(key, next)} disabled={busy || disabled} />)}
        </section>
        {!promotion && <label className="registry-check"><input type="checkbox" checked={synthetic} onChange={e => { setSynthetic(e.target.checked); changed(); }} />ใช้ข้อมูลสังเคราะห์สำหรับทดสอบระบบเท่านั้น (ไม่ต้องเลือกสำหรับโปรโมชันจริง)</label>}
        <PromotionScopeSummary projects={scope?.items ?? []} count={scope?.count} excludedCount={excluded.length} pending={scopePending} error={scopeError} />
        <div className="content-actions"><button type="submit" disabled={verifyingExclusions || bannerBusy} className="registry-button primary" aria-busy={busy || bannerBusy}>{busy || bannerBusy ? "กำลังบันทึก…" : "บันทึกร่างโปรโมชัน"}</button></div>
      </fieldset>
    </form>
    <aside className="promo-preview" aria-label="ตัวอย่างการ์ดบนเว็บไซต์"><h3>ตัวอย่างการ์ดบนเว็บไซต์</h3><p className="content-muted">ตัวอย่างจากร่างที่กำลังแก้ไข</p><article className="promo-preview-card"><span className="promo-badge">{promotionTiers[tier]}</span>{scope && <span className="promo-badge">ใช้กับ {scope.count} โครงการ</span>}{localBanner ? <LocalMediaPreview file={localBanner} /> : banner ? <AssetImage asset={banner} alt={banner.alt || "แบนเนอร์โปรโมชัน"} width={400} height={225} /> : <div className="promo-preview-banner">ยังไม่ได้เลือกแบนเนอร์</div>}{value.highlight && <strong className="promo-highlight">{value.highlight}</strong>}<h4>{value.title || "ชื่อโปรโมชัน"}</h4><p>{value.summary}</p><ul>{items.map((item, index) => <li key={index}>{benefitText(item)}</li>)}</ul>{value.unitNote && <p>{value.unitNote}</p>}{value.starts_at && value.ends_at && <p>ช่วงแคมเปญ: {dateTime(bangkokISO(value.starts_at))} – {dateTime(bangkokISO(value.ends_at))}</p>}{dates.booking_from && <p>จอง: {dateTime(`${dates.booking_from}T00:00:00+07:00`)} – {dates.booking_to && dateTime(`${dates.booking_to}T00:00:00+07:00`)}</p>}{dates.transfer_from && <p>โอน: {dateTime(`${dates.transfer_from}T00:00:00+07:00`)} – {dates.transfer_to && dateTime(`${dates.transfer_to}T00:00:00+07:00`)}</p>}<small>* {value.disclaimer || "เงื่อนไขเป็นไปตามที่บริษัทกำหนด"}</small></article></aside>
  </div>;
}
