"use client";
import { useCallback, useEffect, useState } from "react";
import { useHubPermissions } from "./accounts";
import { request } from "./hub-request";
import { useContentLocation } from "./content-operations-shared";
import { ContentFacts, type ProjectFact, type RemFacts } from "./content-facts";
import { ContentBuildings, type Building } from "./content-buildings";
import { ContentContacts, type Contact } from "./content-contacts";
import { ProjectAmenities } from "./project-amenities";
import { ContentNarrative, type NarrativeSection, type SellingPoint } from "./content-narrative";
import { ProjectCommercialWorkspace } from "./project-commercial-workspace";
import { WebsiteContentSources } from "./website-content-sources";
import { TranslationReviewPanel, useFieldCatalog, errorMessage, type Locales, type Translation } from "./content-common";

export type ProjectContent = { facts: ProjectFact[]; rem: RemFacts & { buildings?: Building[] }; computed: Record<string, number | null>; buildings: Building[]; sections: NarrativeSection[]; selling_points: SellingPoint[]; contacts: Contact[]; translations: Translation[];
  readiness: { required_missing: number; ready: boolean; items: { field_key: string; point_key?: string; label: Locales; required: boolean; complete: boolean }[] } };
const categories = [
  { key: "identity", label: "ตัวตนและพิกัดโครงการ", sections: ["identity"] },
  { key: "story_specs", label: "แนวคิด จุดขาย และข้อมูลจำเพาะ", sections: ["narrative", "facts", "buildings"] },
  { key: "amenities_location", label: "ส่วนกลาง & ทำเล", sections: ["facilities", "features", "places"] },
  { key: "commercial_contacts", label: "ช่องทางติดต่อ กฎหมาย และการขาย/ลงทุน", sections: ["contacts", "commercial", "investor"] },
  { key: "supplementary", label: "SEO และหลักฐานเว็บเดิม", sections: ["supplementary"] },
  { key: "english", label: "ตรวจทานคำแปลภาษาอังกฤษ", sections: ["english"] },
] as const;
type Section = typeof categories[number]["sections"][number];

export function projectContentCategory(section: string | null) {
  const key = section === "website" ? "supplementary" : section;
  return categories.find(group => group.key === key || group.sections.some(value => value === key));
}

const labels: Record<Section, string> = {
  identity: "ตัวตนและพิกัดโครงการ", narrative: "เนื้อหาและจุดขาย", facts: "ข้อเท็จจริง", buildings: "อาคาร",
  facilities: "ส่วนกลาง", features: "นวัตกรรมและคุณสมบัติ", places: "ทำเลและสถานที่ใกล้เคียง",
  contacts: "ช่องทางติดต่อ", commercial: "กฎหมายและการขาย", investor: "ข้อมูลสำหรับผู้ลงทุน",
  supplementary: "SEO และหลักฐานเว็บเดิม", english: "ตรวจทานคำแปลภาษาอังกฤษ",
};
export function ProjectContentWorkspace({ projectId: id, navigationBlocked = false, navigationPending = false, onEditingChange, onWorkflowChanged }: {
  projectId: string; navigationBlocked?: boolean; navigationPending?: boolean; onEditingChange?: (value: boolean) => void; onWorkflowChanged?: () => void;
}) {
  const permissions = useHubPermissions(), { catalog, error: catalogError } = useFieldCatalog();
  const canEdit = permissions.can("projects", "edit");
  const [data, setData] = useState<ProjectContent | null>(null), [error, setError] = useState("");
  const [editing, setEditing] = useState(false), [sourceEditing, setSourceEditing] = useState(false);
  const [entityId, setEntityId] = useState<string | undefined>(undefined);
  const [investorFactEditing, setInvestorFactEditing] = useState(false), [investorNarrativeEditing, setInvestorNarrativeEditing] = useState(false);
  const location = useContentLocation(editing || sourceEditing, false);
  const requested = location.params.get("section");
  const section = requested === "website" ? "supplementary" : requested;
  const category = projectContentCategory(section) ?? categories[0];
  const tab = category.sections.find(value => value === section) ?? category.sections[0];
  const specificTarget = ["field", "item", "cluster", "building", "facility", "binding", "asset", "unit_type"].some(key => location.params.has(key));
  useEffect(() => {
    if (data && catalog && requested && !specificTarget && (category.sections.length > 1 || requested === "website")) {
      document.getElementById("project-content-" + tab)?.scrollIntoView({ block: "start" });
    }
  }, [requested, specificTarget, tab, category, data !== null, catalog !== null]);
  useEffect(() => { onEditingChange?.(editing || sourceEditing); return () => onEditingChange?.(false); }, [editing, sourceEditing, onEditingChange]);
  useEffect(() => { if (tab === "investor") setEditing(investorFactEditing || investorNarrativeEditing); }, [tab, investorFactEditing, investorNarrativeEditing]);
  const base = `v1/admin/projects/${encodeURIComponent(id)}`;
  const reload = useCallback(async () => {
    const value = await request<ProjectContent>(`${base}/content`);
    setData({ ...value, sections: value.sections ?? [], selling_points: value.selling_points ?? [], contacts: value.contacts ?? [], translations: value.translations ?? [] });
    onWorkflowChanged?.();
  }, [base, onWorkflowChanged]);
  useEffect(() => {
    let active = true; setData(null); setError("");
    if (id && permissions.can("projects")) Promise.all([request<ProjectContent>(`${base}/content`), request<{ id: string; public_name: Locales }>(base)])
      .then(([value, entity]) => { if (active) { setData({ ...value, sections: value.sections ?? [], selling_points: value.selling_points ?? [], contacts: value.contacts ?? [], translations: value.translations ?? [] }); setEntityId(entity.id); } })
      .catch(error => { if (active) setError(errorMessage(error)); });
    return () => { active = false; };
  }, [base, id]);
  const blocked = editing || sourceEditing || navigationPending;
  const canOpen = (key: string) => !blocked && (!navigationBlocked || key === "identity" || key === "supplementary");
  const choose = (key: string) => location.navigate({
    tab: "data", section: key, field: null, item: null, building: null, facility: null,
    cluster: null, binding: null, asset: null, unit_type: null, media_role: null,
  });
  if (error || catalogError) return <p className="notice error" role="alert">{error || catalogError}</p>;
  if (!data || !catalog) return <p role="status">กำลังโหลดข้อมูลโครงการ…</p>;
  const editor = <>
    {tab !== "identity" && tab !== "english" && <WebsiteContentSources key={id + tab} projectId={id}
      section={tab === "supplementary" ? undefined : tab} sections={data.sections}
      disabled={editing || navigationBlocked || navigationPending} onChanged={reload} onEditingChange={setSourceEditing} />}
    <div inert={sourceEditing}>
    {(tab === "facilities" || tab === "features" || tab === "places") && <ProjectAmenities key={`${id}:${tab}`} projectId={id} tab={tab} fields={catalog.items} onChanged={reload} onEditingChange={setEditing} />}
    {tab === "facts" && <ContentFacts projectId={id} facts={data.facts} rem={data.rem} computed={data.computed} fields={catalog.items} canEdit={canEdit} onChanged={reload} onEditingChange={setEditing} />}
    {tab === "buildings" && <ContentBuildings projectId={id} projectRowId={entityId} items={data.buildings} remBuildings={data.rem.buildings ?? []} remAsOf={data.rem.as_of} fields={catalog.items} canEdit={canEdit} onChanged={reload} onEditingChange={setEditing} />}
    {tab === "narrative" && <ContentNarrative projectId={id} projectRowId={entityId} sections={data.sections} points={data.selling_points} fields={catalog.items} canEdit={canEdit} onChanged={reload} onEditingChange={setEditing} />}
    {tab === "contacts" && <ContentContacts items={data.contacts} catalog={catalog} apiBase={`${base}/contacts`} canEdit={canEdit} onChanged={reload} onEditingChange={setEditing} />}
    {tab === "commercial" && <ProjectCommercialWorkspace projectId={id} fields={catalog.items} onEditingChange={setEditing} {...{ onWorkflowChanged }} />}
    {tab === "investor" && <><p className="inline-warning">ประมาณการ ไม่รับประกัน · ค่าเช่าคาดหมายต่อปี ÷ ราคา ณ วันที่ระบุ · เริ่มต้นใช้บนเว็บไซต์เท่านั้น</p>
      <div inert={investorNarrativeEditing}><ContentFacts projectId={id} facts={data.facts} rem={data.rem} computed={data.computed} fields={catalog.items.filter(field => field.field_key === "project.rental_yield_gross_pct")} canEdit={canEdit && !investorNarrativeEditing} onChanged={reload} onEditingChange={setInvestorFactEditing} /></div>
      <div inert={investorFactEditing}><ContentNarrative projectId={id} projectRowId={entityId} sections={data.sections} points={[]} fields={catalog.items.filter(field => field.field_key === "section.investor_intro")} showPoints={false} canEdit={canEdit && !investorFactEditing} onChanged={reload} onEditingChange={setInvestorNarrativeEditing} /></div>
    </>}
    {tab === "english" && <TranslationReviewPanel items={data.translations} fields={catalog.items} canEdit={canEdit} onChanged={reload} onEditingChange={setEditing} />}
    </div>
  </>;
  return <div className="content-workspace entity-embedded-content">
    {!canEdit && <p className="read-only-note" role="status">{permissions.can("projects", "approve") ? "สิทธิ์ตรวจและอนุมัติข้อมูล" : "สิทธิ์ดูข้อมูลเท่านั้น"}</p>}
    {editing && <p className="read-only-note" role="status">กรุณาบันทึกหรือยกเลิกการแก้ไขก่อนเปลี่ยนหมวด</p>}
    <nav className="content-tabs" aria-label="ส่วนเนื้อหา">{categories.filter(group => group.key !== "english").map(group => <button type="button" key={group.key}
      aria-current={group === category ? "page" : undefined} disabled={group !== category && !canOpen(group.key)}
      onClick={() => { if (group !== category) choose(group.key); }}>{group.label}</button>)}</nav>
    {category.sections.length === 1 ? <div key={tab} id={"project-content-" + tab}>{editor}</div> :
      category.sections.map(value => <section className="project-content-topic" id={"project-content-" + value} key={value}>
        <h2><button type="button" aria-expanded={value === tab} aria-controls={"project-editor-" + value}
          disabled={value !== tab && !canOpen(value)} onClick={() => { if (value !== tab) choose(value); }}>{labels[value]}</button></h2>
        <div id={"project-editor-" + value} hidden={value !== tab}>{value === tab && editor}</div>
      </section>)}
    {tab !== "english" && <div className="content-actions">
      <button type="button" className="button text-button" disabled={!canOpen("english")} onClick={() => choose("english")}>{labels.english}</button>
    </div>}
  </div>;
}
