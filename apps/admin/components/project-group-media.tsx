"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { workspaceHref, workspaceName, type WorkspaceEntity } from "@/lib/unified-workspace";
import { formatProjectTitle } from "@/lib/project-display";
import { useHubPermissions } from "./accounts";
import { request } from "./hub-request";
import { Preview, RightsBadge, type AssetBinding } from "./project-assets";
import type { Project } from "./hub-admin";
import type { MediaAsset, MediaContext, MediaLink } from "./media-common";

type Phase = WorkspaceEntity["phases"][number];
type Detail = Pick<Project, "assets" | "commercial_types">;
type Library = { assets: MediaAsset[]; links: MediaLink[]; context?: MediaContext };
type PhaseMedia = { phase: Phase; detail: Detail | null; library: Library | null };
type Use = { phase: Phase; label: string; href: string };
type MediaCard = {
  asset: AssetBinding | MediaAsset;
  uses: Use[];
  from?: string | null;
  to?: string | null;
  lead?: boolean;
};
const phaseBatchSize = 4;

const phaseName = (phase: Phase) => {
  const name = workspaceName(phase.name).trim();
  return formatProjectTitle(phase.rem_project_id, name === "—" ? "" : name);
};

function addMedia(cards: Map<string, MediaCard>, card: MediaCard) {
  const existing = cards.get(card.asset.id);
  if (!existing) { cards.set(card.asset.id, card); return; }
  for (const use of card.uses) {
    if (!existing.uses.some(item => item.href === use.href && item.label === use.label)) existing.uses.push(use);
  }
  existing.lead ||= card.lead;
}

async function readPhase(phase: Phase): Promise<PhaseMedia> {
  const base = `v1/admin/projects/${encodeURIComponent(phase.public_project_id)}`;
  const [detail, library] = await Promise.allSettled([request<Detail>(base), request<Library>(base + "/media")]);
  return { phase, detail: detail.status === "fulfilled" ? detail.value : null,
    library: library.status === "fulfilled" ? library.value : null };
}

function phaseCounts({ detail, library }: PhaseMedia) {
  const unitPlans = new Set<string>();
  const floors = new Set<string>();
  const all = new Set((detail?.assets ?? []).map(asset => asset.id));
  for (const { assets } of detail?.commercial_types ?? []) {
    for (const asset of assets ?? []) {
      all.add(asset.id);
      if (asset.asset_role === "floor_plan") unitPlans.add(asset.id);
    }
  }
  const libraryAssets = new Map((library?.assets ?? []).map(asset => [asset.id, asset]));
  for (const id of libraryAssets.keys()) all.add(id);
  for (const link of library?.links ?? []) {
    if (link.target_type === "building_floor") floors.add(link.asset_id);
    if (link.target_type === "commercial_type" && libraryAssets.get(link.asset_id)?.media_category === "unit_plan") unitPlans.add(link.asset_id);
  }
  return { floors: library ? floors.size : null, units: detail || library ? unitPlans.size : null, all: detail || library ? all.size : null };
}

function CardGrid({ cards, empty }: { cards: MediaCard[]; empty: string }) {
  const [limit, setLimit] = useState(12);
  if (!cards.length) return <p className="field-help">{empty}</p>;
  return <>
    <ul className="group-media-grid">{cards.slice(0, limit).map(({ asset, uses, from, to, lead }) => <li
      key={asset.id} className={lead ? "group-media-card is-lead" : "group-media-card"}>
      <Preview asset={asset} alt={asset.alt_text?.th} />
      <div className="group-media-card-body">
        {lead && <span className="km-phase-badge group-media-lead">ภาพหลักของเฟสหลัก</span>}
        <strong>{asset.original_filename}</strong>
        <RightsBadge status={asset.rights_status} from={from} to={to} />
        <ul className="group-media-uses">{uses.map(use => <li key={use.href + use.label}>
          <span className="km-phase-badge">{phaseName(use.phase)}</span>
          <Link prefetch={false} className="button text-button" href={use.href}>{use.label} →</Link>
        </li>)}</ul>
      </div>
    </li>)}</ul>
    {cards.length > limit && <button type="button" className="button secondary" onClick={() => setLimit(value => value + 12)}>แสดงสื่อเพิ่ม</button>}
  </>;
}

const ownerTarget = (phase: Phase) => ({ level: "project" as const, id: phase.public_project_id, phase: phase.rem_project_id });
const planHref = (phase: Phase, plan: "master" | "floors") =>
  workspaceHref({ ...ownerTarget(phase), tab: "unit-types", section: "plans" }, { plan });

export function ProjectGroupMedia({ groupId, groupName, phases }: { groupId: string; groupName: string; phases: Phase[] }) {
  const permissions = useHubPermissions();
  const canView = permissions.can("projects"), canEdit = permissions.can("projects", "edit");
  const available = [...new Map(phases.filter(phase => phase.public_project_id).map(phase => [phase.public_project_id, phase])).values()];
  const [selection, setSelection] = useState<{ page: number; retryId?: string }>({ page: 0 });
  const [loading, setLoading] = useState(true);
  const [records, setRecords] = useState<Record<string, PhaseMedia>>({});
  const lead = available[0];

  useEffect(() => {
    if (!canView || !available.length) { setLoading(false); return; }
    let active = true;
    const requested = selection.retryId
      ? available.filter(phase => phase.public_project_id === selection.retryId)
      : available.slice(selection.page * phaseBatchSize, (selection.page + 1) * phaseBatchSize);
    setLoading(true);
    void Promise.all(requested.map(readPhase)).then(rows => {
      if (!active) return;
      setRecords(previous => ({ ...previous, ...Object.fromEntries(rows.map(record => [record.phase.public_project_id, record])) }));
      setLoading(false);
    });
    return () => { active = false; };
  }, [groupId, selection, canView]);

  if (!canView) return <p className="notice">ต้องมีสิทธิ์ดูโครงการสมาชิกเพื่อเปิดสื่อของกลุ่ม</p>;

  const loaded = available.flatMap(phase => records[phase.public_project_id] ? [records[phase.public_project_id]] : []);
  const heroes = new Map<string, MediaCard>(), masterPlans = new Map<string, MediaCard>(), facilities = new Map<string, MediaCard>();
  for (const { phase, detail, library } of loaded) {
    const target = ownerTarget(phase);
    const canonical = (detail?.assets ?? []).filter(asset => !asset.public_model_id)
      .sort((a, b) => Number(Boolean(b.is_primary)) - Number(Boolean(a.is_primary)) || a.display_order - b.display_order);
    const leadHero = phase.public_project_id === lead?.public_project_id
      ? canonical.find(asset => asset.asset_role === "hero")?.id : undefined;
    for (const asset of canonical) {
      const usage = asset.asset_role;
      const dates = { from: asset.asset_effective_from, to: asset.asset_effective_to };
      if (usage === "hero" || usage === "thumbnail") addMedia(heroes, {
        asset, ...dates, lead: asset.id === leadHero,
        uses: [{ phase, label: usage === "hero" ? "จัดการภาพหลัก" : "จัดการภาพย่อ",
          href: workspaceHref({ ...target, tab: "media", section: "canonical", media_role: usage, binding: asset.binding_id }) }],
      });
      if (usage === "master_plan") addMedia(masterPlans, { asset, ...dates, uses: [{ phase, label: "จัดการผังโครงการ", href: planHref(phase, "master") }] });
    }
    const media = new Map((library?.assets ?? []).map(asset => [asset.id, asset]));
    for (const link of library?.links ?? []) {
      const asset = media.get(link.asset_id);
      if (!asset) continue;
      if (link.target_type === "project" && asset.media_category === "master_plan") addMedia(masterPlans, {
        asset, from: asset.effective_from, to: asset.effective_to,
        uses: [{ phase, label: "จัดการผังในคลังสื่อ",
          href: workspaceHref({ ...target, tab: "media", section: "library", asset_id: asset.id }) }],
      });
      if (link.target_type === "facility") {
        const name = library?.context?.facilities?.find(item => item.key === link.target_key)?.label.th;
        addMedia(facilities, { asset, from: asset.effective_from, to: asset.effective_to,
          uses: [{ phase, label: name ? `จัดการรูปส่วนกลาง · ${name}` : "จัดการรูปส่วนกลาง",
            href: workspaceHref({ ...target, tab: "data", section: "facilities", facility: link.target_key }) }] });
      }
    }
  }
  const partial = loaded.filter(record => !record.detail || !record.library);
  const heroCards = [...heroes.values()].sort((a, b) => Number(Boolean(b.lead)) - Number(Boolean(a.lead)));
  const empty = loading ? "กำลังโหลดสื่อจากโครงการสมาชิก…" : "ยังไม่พบสื่อในเฟสที่โหลดและมีสิทธิ์ดู";

  return <div className="group-media" aria-label={`รูปและสื่อของกลุ่ม ${groupName}`}>
    <p className="notice">ระดับกลุ่มโครงการรวมภาพหลัก ผังโครงการรวม และส่วนกลางที่ใช้ร่วมกันจากโครงการสมาชิกเพื่อป้องกันการอัปโหลดซ้ำ คลิกที่ปุ่มของแต่ละเฟสเพื่ออัปโหลดหรือแก้ไขที่ต้นทาง</p>
    {loading && <p role="status">กำลังโหลดสื่อจากโครงการสมาชิก…</p>}
    {!available.length && <p>ยังไม่มีโครงการสมาชิกที่เปิดคลังสื่อได้</p>}
    {partial.length > 0 && <div className="notice" role="status">
      <p>โหลดข้อมูลบางส่วนไม่ได้ใน {partial.map(({ phase }) => phaseName(phase)).join(", ")}</p>
    </div>}
    <section className="workspace-panel">
      <h2>ภาพหลัก / แบนเนอร์ของกลุ่ม</h2>
      {lead && records[lead.public_project_id]?.detail && <Link className="button secondary" prefetch={false}
        href={workspaceHref({ ...ownerTarget(lead), tab: "media", section: "canonical", media_role: "hero" }, { media_upload: canEdit ? "1" : null })}>
        {canEdit ? "อัปโหลด / เปลี่ยนภาพหลักที่" : "ดูภาพหลักที่"} {phaseName(lead)} →
      </Link>}
      <CardGrid cards={heroCards} empty={empty} />
    </section>
    <section className="workspace-panel">
      <h2>ผังโครงการรวม</h2>
      {lead && records[lead.public_project_id]?.detail && <Link className="button secondary" prefetch={false} href={planHref(lead, "master")}>
        {canEdit ? "อัปโหลดผังโครงการ" : "ดูผังโครงการ"} →
      </Link>}
      <CardGrid cards={[...masterPlans.values()]} empty={empty} />
    </section>
    <section className="workspace-panel">
      <h2>ส่วนกลางที่ใช้ร่วมกัน</h2>
      {!facilities.size && lead && records[lead.public_project_id]?.detail && <Link className="button secondary" prefetch={false}
        href={workspaceHref({ ...ownerTarget(lead), tab: "data", section: "facilities" })}>จัดการรูปส่วนกลาง →</Link>}
      <CardGrid cards={[...facilities.values()]} empty={empty} />
    </section>
    <section className="workspace-panel">
      <h2>ผังชั้นอาคาร & คลังสื่อแยกตามเฟส</h2>
      <ul className="group-media-grid">{loaded.map(record => {
        const { phase, detail, library } = record;
        const counts = phaseCounts(record);
        const incomplete = !detail || !library;
        return <li className="group-media-card group-media-card-body" key={phase.public_project_id}>
          <h3>{phaseName(phase)}</h3>
          <dl className="group-media-counts">
            <div><dt>ผังชั้นอาคาร</dt><dd>{counts.floors ?? "—"}</dd></div>
            <div><dt>แปลนแบบขาย</dt><dd>{counts.units == null ? "—" : incomplete ? `อย่างน้อย ${counts.units}` : counts.units}</dd></div>
            <div><dt>ไฟล์สื่อทั้งหมด</dt><dd>{counts.all == null ? "—" : incomplete ? `อย่างน้อย ${counts.all}` : counts.all}</dd></div>
          </dl>
          <div className="content-actions">
            {detail && <Link prefetch={false} className="button secondary" href={planHref(phase, "floors")}>ผังชั้นอาคาร →</Link>}
            {library && <Link prefetch={false} className="button text-button" href={workspaceHref({ ...ownerTarget(phase), tab: "media", section: "library" })}>คลังสื่อของเฟส →</Link>}
            {incomplete && <button type="button" className="button secondary" disabled={loading}
              onClick={() => setSelection(current => ({ ...current, retryId: phase.public_project_id }))}>ลองโหลดข้อมูลเฟสนี้อีกครั้ง</button>}
          </div>
        </li>;
      })}</ul>
      {loaded.length < available.length && <button className="button secondary" type="button" disabled={loading}
        onClick={() => setSelection(current => ({ page: current.page + 1 }))}>
        โหลดเฟสเพิ่ม ({loaded.length} / {available.length})
      </button>}
    </section>
  </div>;
}
