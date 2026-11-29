"use client";

import { useState } from "react";
import { workspaceName, workspaceText, type LocalizedName } from "@/lib/unified-workspace";
import type { PromotionScope } from "./promotion-commercial-fields";
import type { PromotionReferences } from "./promotion-types";

type Choice = { id: string; public_id?: string; label: LocalizedName };
const levels = { brand: "แบรนด์", project_group: "กลุ่มโครงการ", project: "โครงการ", commercial_type: "แบบบ้าน / แบบห้อง" } as const;
type Kind = keyof typeof levels;
const kinds = Object.keys(levels) as Kind[];
const idsOf = (targets: PromotionScope[], kind: Kind) => targets.filter(target => target.type === kind).map(target => target.id);
const matches = (item: Choice, query: string) =>
  [item.label.th, item.label.en, item.public_id].some(value => value?.toLocaleLowerCase("th").includes(query.trim().toLocaleLowerCase("th")));

function choicesFor(refs: PromotionReferences, targets: PromotionScope[], ownerProject: string) {
  const brands = idsOf(targets, "brand"), groups = idsOf(targets, "project_group");
  const selectedProjects = new Set(idsOf(targets, "project"));
  if (ownerProject) selectedProjects.add(ownerProject);
  // Older reference responses identify a model's project by public ID.
  const publicIds = new Set(refs.projects?.filter(p => selectedProjects.has(p.id)).map(p => p.public_id));
  return {
    brand: refs.brands ?? [],
    project_group: (refs.project_groups ?? []).filter(g => !brands.length || g.brand_ids?.some(id => brands.includes(id))),
    project: (refs.projects ?? []).filter(p => (!brands.length || brands.includes(p.brand_id ?? "")) &&
      (!groups.length || groups.includes(p.project_group_id ?? ""))),
    commercial_type: (refs.commercial_types ?? []).filter(c => c.project_uuid ? selectedProjects.has(c.project_uuid) :
      c.project_id && (selectedProjects.has(c.project_id) || publicIds.has(c.project_id))),
  };
}

function ChoiceList({ title, options, selected, hint, onChange, unavailable = [], maxSelected = 100 }: {
  title: string; options: Choice[]; selected: string[]; hint?: string; unavailable?: Choice[]; onChange: (ids: string[]) => void;
  maxSelected?: number;
}) {
  const [query, setQuery] = useState("");
  const shown = options.filter(item => matches(item, query));
  const withShown = [...new Set([...selected, ...shown.map(item => item.id)])];
  return <fieldset className="promo-choice-list">
    <legend>{title}</legend>
    {hint && <p className="field-help">{hint}</p>}
    {options.length > 0 && <>
      <div className="promo-choice-tools">
        <label>ค้นหา{title}<input type="search" className="registry-input" value={query} onChange={event => setQuery(event.target.value)} /></label>
        {query && <button type="button" className="button secondary" onClick={() => setQuery("")}>ล้างคำค้น</button>}
        <button type="button" className="button secondary" disabled={withShown.length === selected.length || withShown.length > maxSelected}
          onClick={() => onChange(withShown)}>เลือกทั้งหมดที่แสดง ({shown.length})</button>
        <button type="button" className="button secondary" disabled={!selected.length} onClick={() => onChange([])}>ล้างที่เลือก ({selected.length})</button>
      </div>
      {withShown.length > maxSelected && <p className="field-help">เลือกได้รวมไม่เกิน 100 รายการ ค้นหาให้เหลือเฉพาะรายการที่ต้องการ</p>}
      <div className="promo-choice-options">{shown.map(item => <label key={item.id}>
        <input type="checkbox" checked={selected.includes(item.id)} disabled={!selected.includes(item.id) && selected.length >= maxSelected}
          onChange={event => onChange(event.target.checked ? [...selected, item.id] : selected.filter(id => id !== item.id))} />
        {workspaceName(item.label)}
      </label>)}</div>
    </>}
    {!shown.length && (!hint || options.length > 0) && <p className="field-help">ไม่พบรายการที่ตรงกับตัวกรอง</p>}
    {unavailable.map(item => <div className="promo-saved-choice" key={item.id}>
      <span>{workspaceName(item.label)} · รายการเดิมที่อยู่นอกตัวกรอง</span>
      <button type="button" className="button secondary" onClick={() => onChange(selected.filter(id => id !== item.id))}>นำออก</button>
    </div>)}
  </fieldset>;
}

export function PromotionTargetPicker({ references, targets, ownerProject, allowed, onChange }: {
  references: PromotionReferences; targets: PromotionScope[]; ownerProject: string; allowed: string[]; onChange: (targets: PromotionScope[]) => void;
}) {
  const choices = choicesFor(references, targets, ownerProject);
  const all = { brand: references.brands, project_group: references.project_groups, project: references.projects, commercial_type: references.commercial_types };
  const brandCount = idsOf(targets, "brand").length;
  function change(kind: Kind, ids: string[]) {
    let next = [...targets.filter(target => target.type !== kind), ...ids.map(id => ({ type: kind, id }))];
    // Only an explicit change to an upstream selection prunes its descendants.
    // Recompute at each level because removing a project can also remove its models.
    for (const lower of kinds.slice(kinds.indexOf(kind) + 1)) {
      const available = new Set(choicesFor(references, next, ownerProject)[lower].map(item => item.id));
      next = next.filter(target => target.type !== lower || available.has(target.id));
    }
    onChange(next);
  }
  return <>{allowed.includes("brand") && <p className="field-help">การเลือกแบรนด์หรือกลุ่มจะรวมทุกโครงการในแบรนด์หรือกลุ่มนั้นไว้ในโปรโมชัน</p>}
    {kinds.filter(kind => allowed.includes(kind)).map(kind => {
    const ids = idsOf(targets, kind);
    const unavailable = ids.filter(id => !choices[kind].some(ref => ref.id === id)).map(id =>
      all[kind]?.find(ref => ref.id === id) ?? { id, label: { th: "รายการที่บันทึกไว้" } });
    const hint = kind === "project_group" && brandCount ? `กรองตามแบรนด์ที่เลือก ${brandCount} แบรนด์` :
      kind === "commercial_type" && !idsOf(targets, "project").length && !ownerProject ?
        "ติ๊กเลือกโครงการด้านบนก่อน หากต้องการจำกัดเฉพาะบางแบบบ้าน/แบบห้อง" : undefined;
    return <ChoiceList key={kind} title={levels[kind]} options={choices[kind]} selected={ids} onChange={ids => change(kind, ids)} hint={hint} unavailable={unavailable}
      maxSelected={100 - targets.length + ids.length} />;
  })}</>;
}

export function PromotionExclusions({ choices, excluded, references, onChange }: {
  choices: Choice[]; excluded: string[]; references: PromotionReferences; onChange: (ids: string[]) => void;
}) {
  const unavailable = excluded.filter(id => !choices.some(item => item.id === id)).map(id =>
    references.projects?.find(p => p.id === id) ?? { id, label: { th: "โครงการที่บันทึกไว้" } });
  return <details className="promo-exclusions">
    <summary>ยกเว้นบางโครงการ{excluded.length > 0 && ` (${excluded.length})`}</summary>
    <ChoiceList title="โครงการที่ต้องการยกเว้น" options={choices} selected={excluded} onChange={onChange} unavailable={unavailable}
      hint={!choices.length ? "เลือกขอบเขตโครงการก่อน จึงจะเลือกโครงการที่ต้องการยกเว้นได้" : undefined} />
  </details>;
}

export function PromotionScopeSummary({ projects, count, excludedCount, pending = false, error = "", readOnly = false }: {
  projects: Choice[]; count?: number; excludedCount: number; pending?: boolean; error?: string; readOnly?: boolean;
}) {
  const [query, setQuery] = useState("");
  const filtered = projects.filter(item => matches(item, query));
  return <section className="promo-scope-summary" aria-label={readOnly ? workspaceText.promotion_resolved_projects : "สรุปขอบเขต"}>
    <h4 aria-live="polite">{count === undefined ? "สรุปขอบเขต" : `สรุปขอบเขต: โปรโมชันนี้ใช้กับ ${count} โครงการ`}</h4>
    {error ? <p role="alert">{error}</p> : count === undefined && <p>{pending ? "กำลังตรวจสอบรายชื่อโครงการ…" : readOnly ? "ยังไม่มีข้อมูลขอบเขตโครงการ" : "เลือกขอบเขตเพื่อดูรายชื่อโครงการที่ร่วมรายการ"}</p>}
    {count !== undefined && <>
      {excludedCount > 0 && <p>ยกเว้น {excludedCount} โครงการ</p>}
      <ul className="promo-resolved-pills">{projects.slice(0, 6).map(item => <li key={item.id}>{workspaceName(item.label)}</li>)}</ul>
      {projects.length > 6 && <details><summary>{projects.length < count ? "ดูรายชื่อโครงการที่คุณมีสิทธิ์ดู" : "ดูรายชื่อโครงการทั้งหมด"} ({projects.length})</summary>
        <label>ค้นหาโครงการที่ร่วมรายการ<input type="search" className="registry-input" value={query} onChange={e => setQuery(e.target.value)} /></label>
        {filtered.length ? <ul className="promo-scope-all">{filtered.map(item => <li key={item.id}>{workspaceName(item.label)}</li>)}</ul> : <p>ไม่พบโครงการที่ตรงกับคำค้น</p>}
      </details>}
    </>}
  </section>;
}
