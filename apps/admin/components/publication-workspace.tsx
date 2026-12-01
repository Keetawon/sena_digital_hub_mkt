"use client";
import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import Link from "next/link";
import { ActorName, useHubPermissions } from "./accounts";
import { canSpecial, capabilityKey } from "@/lib/hub-permissions";
import { request } from "./hub-request";
import { ErrorSummary, dateTime, useContentLocation } from "./content-operations-shared";
import { DetailDialog } from "./registry-motion";
import { publicationChanges, publicationValue } from "./publication-comparison";
import { workflowStateLabel } from "./content-workflow";
import { ExposureChip, InternalExposureNotice } from "./content-exposure";
import { PublicationSourceHistory } from "./publication-source-history";
import { WebPublication } from "./web-publication";
import { publicationBase, publicationHref, publicationIssue, publicationLabel, publicationSelection, publicationSelectionKey,
  workflowFailure, workflowText as text, type PublicationCandidate, type PublicationDescriptor, type PublicationItem,
  type PublicationQueue, type ReviewedPublicationPage, type PublicationReview, type PublishedResult, type ReleaseHistory, type WebPage,
  type WebVersion, type WebWorkspace } from "@/lib/content-workflow";
import "./content-workflow.css";
import "./publication-workspace.css";

const selectionLimit = 100;
const workspaceTabs = ["queue", "review", "history"] as const;
type WorkspaceTab = typeof workspaceTabs[number];
type RegisteredWorkspace = Omit<WebWorkspace, "pages"> & { pages: (WebPage & { url?: string })[] };
const queueFilters = { all: "ทั้งหมด", web: "หน้าเว็บ", release: "ชุดข้อมูล API/AI", ready: "พร้อมปล่อย", blocked: "ติดเงื่อนไข" } as const;
const historyFilters = { all: "ทั้งหมด", release: "ประวัติชุดข้อมูล API", web: "ประวัติหน้าเว็บ" } as const;
const entityLabels = { project: "โครงการ", brand: "แบรนด์", promotion: "โปรโมชัน" } as const;

function hasIssue(item: { status?: string; code?: string | null }) {
  return item.status === "REJECTED" || Boolean(item.code);
}
function candidateLabel(item: PublicationCandidate) {
  return publicationLabel(item, item.system === "web" ? item.page_key : item.public_id);
}
function matchingText(values: (string | null | undefined)[], query: string) {
  return !query || values.some(value => value?.toLocaleLowerCase("th").includes(query));
}

function StatusPill({ children, tone = "neutral" }: { children: ReactNode; tone?: "neutral" | "success" | "warning" }) {
  return <span className="km-status-badge publication-status" data-tone={tone}>{children}</span>;
}

function statusTone(state: string) {
  if (state === "PUBLISHED" || state === "APPROVED") return "success";
  return ["PARTIAL", "REJECTED", "ROLLED_BACK", "RETURNED"].includes(state) ? "warning" : "neutral";
}

function LocaleControl({ locale, disabled, onChange, inReview = false }: {
  locale: string; disabled: boolean; onChange: (locale: string) => void; inReview?: boolean;
}) {
  return <label className="publication-locale">{inReview ? "ภาษาตัวอย่างในชุดตรวจ" : "ภาษาตัวอย่าง"}
    <select value={locale} disabled={disabled} onChange={event => onChange(event.target.value)}>
      <option value="th">{text.thai}</option><option value="en">{text.english}</option>
    </select>
  </label>;
}

function Filters<T extends string>({ options, value, label, onChange }: {
  options: Record<T, string>; value: T; label: string; onChange: (value: T) => void;
}) {
  return <div className="publication-filters" role="group" aria-label={label}>{(Object.keys(options) as T[]).map(key =>
    <button type="button" className="button secondary publication-filter" key={key} aria-pressed={value === key}
      onClick={() => onChange(key)}>{options[key]}</button>
  )}</div>;
}

function moveTo(node: HTMLElement | null) {
  const reduce = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  node?.focus({ preventScroll: true });
  node?.scrollIntoView({ block: "center", behavior: reduce ? "instant" : "smooth" });
}

function reviewIssueCount(page: ReviewedPublicationPage) {
  return (page.issues?.length ?? 0) + page.items.filter(hasIssue).length
    + (hasIssue(page) && !page.issues?.some(issue => issue.code === page.code) ? 1 : 0);
}
function ItemLink({ item, fallback, linkText }: { item: PublicationDescriptor; fallback: string; linkText?: string }) {
  const href = publicationHref(item), label = publicationLabel(item, fallback);
  return href ? <Link prefetch={false} href={href}>{linkText ?? label}</Link> : <span>{label}</span>;
}
function ItemResults({ items, mayReturn, pending, onReturn, onExposureChanged, onExposureEditing }: { onExposureChanged: () => void; onExposureEditing: (value: boolean) => void; items: PublicationItem[]; mayReturn: boolean; pending: boolean; onReturn: (item: PublicationItem) => void }) {
  return <ul className="workflow-results">{items.map(item => <li key={item.item_key} data-publication-item={item.item_key}>
    <div className="publication-item-heading">
      <strong><ItemLink item={item} fallback={item.item_key} /></strong>
      <StatusPill tone={hasIssue(item) ? "warning" : statusTone(item.status)}>{item.status === "REJECTED" ? text.rejected : workflowStateLabel(item.status)}</StatusPill>
      <ExposureChip exposure={item.ai_exposure} />
    </div>
    <InternalExposureNotice exposure={item.ai_exposure} href={item.exposure_href} editor={item.exposure_editor} disabled={pending} onChanged={onExposureChanged} onEditingChange={onExposureEditing} />
    {item.code && <p>{publicationIssue(item.code)}</p>}
    {mayReturn && item.can_return && item.workflow && <button className="button secondary" disabled={pending} onClick={() => onReturn(item)}>{text.return}</button>}
  </li>)}</ul>;
}
function Comparison({ before, after, beforeRedacted = false, afterRedacted = false, expanded = false }: {
  before: Record<string, unknown> | null; after: Record<string, unknown>; beforeRedacted?: boolean; afterRedacted?: boolean; expanded?: boolean;
}) {
  const fields = publicationChanges(afterRedacted ? {} : after, beforeRedacted ? undefined : before ?? undefined);
  return <details open={expanded}><summary>{text.before} / {text.after}</summary>
    {beforeRedacted && <p role="status">{text.before} · {text.permission_required}</p>}
    {afterRedacted && <p role="status">{text.after} · {text.permission_required}</p>}
    {!fields.length && !beforeRedacted && !afterRedacted && <p className="field-help">ไม่มีค่าที่เปลี่ยนในส่วนนี้</p>}
    {fields.map(field => <section className="publication-diff-field" key={field.key} data-field={field.key}>
      <h4>{field.label}</h4><div className="publication-comparison" style={beforeRedacted || afterRedacted ? { gridTemplateColumns: "minmax(0, 1fr)" } : undefined}>
        {!beforeRedacted && <div className="publication-diff-before"><strong>{text.before}</strong><p>{publicationValue(field.before, field.key)}</p></div>}
        {!afterRedacted && <div className="publication-diff-after"><strong>{text.after}</strong><p>{publicationValue(field.after, field.key)}</p></div>}
      </div>
    </section>)}
  </details>;
}
function Preview({ html, label }: { html: string; label: string }) {
  const [mobile, setMobile] = useState(false);
  return <div className="publication-preview-block">
    <Filters options={{ desktop: "มุมมองเดสก์ท็อป", mobile: "มุมมองมือถือ 390px" }} value={mobile ? "mobile" : "desktop"}
      label={text.preview} onChange={value => setMobile(value === "mobile")} />
    <div className="publication-preview-frame" data-mobile={mobile}>
      <iframe className="publication-preview" title={`${text.preview} · ${label}`} sandbox="" srcDoc={html} />
    </div>
  </div>;
}
type Command = { kind: "return"; item: PublicationDescriptor; label: string }
  | { kind: "pointer"; page: WebPage; version: WebVersion | null }
  | { kind: "rollback"; release: ReleaseHistory };

export function PublicationWorkspace() {
  const permissions = useHubPermissions(), authority = capabilityKey(permissions.account);
  const prepareFormId = useId(), tabsId = useId();
  const reasonInput = useRef<HTMLTextAreaElement>(null), reviewHeading = useRef<HTMLHeadingElement>(null), historyHeading = useRef<HTMLHeadingElement>(null);
  const [defaultTab, setDefaultTab] = useState<WorkspaceTab>("queue");
  const [filter, setFilter] = useState<keyof typeof queueFilters>("all"), [search, setSearch] = useState("");
  const [historyFilter, setHistoryFilter] = useState<keyof typeof historyFilters>("all"), [pageSearch, setPageSearch] = useState("");
  const webAllowed = permissions.account?.status === "ACTIVE" && permissions.can("knowledge");
  const allowed = permissions.account?.status === "ACTIVE" && (webAllowed || permissions.can("releases"));
  const publisher = allowed && canSpecial(permissions.capabilities, "knowledge.publish_web");
  const [queue, setQueue] = useState<PublicationQueue | null>(null), [web, setWeb] = useState<RegisteredWorkspace | null>(null);
  const [selected, setSelected] = useState<string[]>([]), [reason, setReason] = useState("");
  const [loadedReview, setReview] = useState<PublicationReview | null>(null), [locale, setLocale] = useState("th"), [confirmed, setConfirmed] = useState(false);
  const [publishedResult, setResult] = useState<PublishedResult | null>(null), [command, setCommand] = useState<Command | null>(null), [commandReason, setCommandReason] = useState(""), [commandConfirmed, setCommandConfirmed] = useState(false);
  const [error, setError] = useState<unknown>(null), [reviewError, setReviewError] = useState<unknown>(null), [commandError, setCommandError] = useState<unknown>(null);
  const [loading, setLoading] = useState(false), [reviewLoading, setReviewLoading] = useState(false), [commandPending, setPending] = useState(false), [refresh, setRefresh] = useState(0);
  const busy = useRef(false), scope = useRef(authority); scope.current = authority;
  const [configurationDirty, setConfigurationDirty] = useState(false);
  const [sourceBusy, setSourceBusy] = useState(false), [sourceDirty, setSourceDirty] = useState(false);
  const [exposureEditing, setExposureEditing] = useState(false);
  const pending = commandPending || sourceBusy || exposureEditing;
  const location = useContentLocation(Boolean(selected.length || reason || commandReason) || pending || configurationDirty || sourceDirty);
  const configuration = location.params.get("tab") === "configuration";
  const sourceKind = location.params.get("source"), sourceId = location.params.get("id");
  const brandHandoff = JSON.stringify(location.params.getAll("brand"));
  const appliedHandoff = useRef<string | null>(null);
  const [missingBrands, setMissingBrands] = useState<string[]>([]);
  const publicationId = location.params.get("publication"), pageKey = location.params.get("page"), releaseId = location.params.get("release");
  const result = publishedResult?.id === publicationId ? publishedResult : null;
  const activeTab = publicationId || result ? "review" : pageKey || releaseId ? "history" : defaultTab;
  const review = loadedReview?.id === publicationId ? loadedReview : null;
  const view = configuration + ":" + pageKey + ":" + locale, activeView = useRef(view); activeView.current = view;
  const [versions, setVersions] = useState<WebVersion[] | null>(null), [version, setVersion] = useState<WebVersion | null>(null), [versionHtml, setVersionHtml] = useState<string | null>(null);
  const [historyError, setHistoryError] = useState<unknown>(null), [release, setRelease] = useState<ReleaseHistory | null>(null);
  const selectedPage = web?.pages.find(page => page.page_key === pageKey) ?? null;
  useEffect(() => { setSelected([]); setReason(""); setCommand(null); setCommandReason(""); setResult(null); setConfirmed(false); }, [authority]);
  useEffect(() => {
    if (!configuration && activeTab === "review" && publicationId) reviewHeading.current?.focus();
    if (!configuration && activeTab === "history" && (pageKey || releaseId)) historyHeading.current?.focus();
  }, [activeTab, configuration, publicationId, pageKey, releaseId]);
  useEffect(() => {
    let live = true; setQueue(null); setWeb(null); setError(null);
    if (!allowed || configuration) { setLoading(false); return; } setLoading(true);
    const load: Promise<[PublicationQueue, RegisteredWorkspace]> = webAllowed
      ? Promise.all([request<PublicationQueue>(publicationBase), request<RegisteredWorkspace>("v1/admin/web")])
      : request<{ items: ReleaseHistory[] }>("v1/admin/releases").then(value => [
        { items: [], web_history: [], release_history: value.items, can_publish: false },
        { pages: [], can_publish: false },
      ]);
    load.then(([next, pages]) => { if (live) {
      setQueue(next); setWeb(pages); setSelected(current => current.filter(key => next.items.some(item => publicationSelectionKey(item) === key)));
    } }).catch(error => { if (live) setError(error); }).finally(() => { if (live) setLoading(false); });
    return () => { live = false; };
  }, [authority, allowed, webAllowed, configuration, refresh]);
  useEffect(() => {
    let live = true; setReview(null); setReviewError(null); setConfirmed(false);
    if (!webAllowed || configuration || !publicationId) { setReviewLoading(false); return; } setReviewLoading(true);
    request<PublicationReview>(`v1/admin/web/publications/${encodeURIComponent(publicationId)}?locale=${locale}`).then(value => { if (live) setReview(value); }).catch(error => { if (live) setReviewError(error); }).finally(() => { if (live) setReviewLoading(false); });
    return () => { live = false; };
  }, [authority, webAllowed, configuration, publicationId, locale, refresh]);
  useEffect(() => {
    let live = true; setVersions(null); setVersion(null); setVersionHtml(null); setRelease(null); setHistoryError(null);
    if (!allowed || configuration) return;
    if (webAllowed && pageKey) request<WebVersion[]>(`v1/admin/web/pages/${encodeURIComponent(pageKey)}/history`).then(value => { if (live) setVersions(value); }).catch(error => { if (live) setHistoryError(error); });
    if (releaseId) request<ReleaseHistory>(`v1/admin/releases/${encodeURIComponent(releaseId)}`).then(value => { if (live) setRelease(value); }).catch(error => { if (live) setHistoryError(error); });
    return () => { live = false; };
  }, [authority, allowed, webAllowed, configuration, pageKey, releaseId, refresh]);
  useEffect(() => { setVersion(null); setVersionHtml(null); }, [locale]);
  useEffect(() => {
    const key = authority + ":" + brandHandoff;
    if (!queue) return;
    const first = appliedHandoff.current !== key;
    appliedHandoff.current = key;
    const raw = JSON.parse(brandHandoff) as string[], requested = [...new Set(raw)];
    if (!raw.length) { setMissingBrands([]); return; }
    const matches = raw.length <= selectionLimit && publisher && queue.can_publish
      ? queue.items.filter(item => item.system === "release" && item.entity_type === "brand" && requested.includes(item.public_id)) : [];
    if (first) { setSelected(matches.map(publicationSelectionKey)); setConfirmed(false); }
    setMissingBrands(requested.filter(id => !matches.some(item => item.system === "release" && item.public_id === id)));
  }, [authority, brandHandoff, publisher, queue]);
  function open(values: { publication?: string | null; page?: string | null; release?: string | null }, force = false) {
    if (location.navigate({ publication: null, page: null, release: null, ...values }, force)) { setSelected([]); setReason(""); setConfirmed(false); setCommand(null); setCommandReason(""); setResult(null);
      if (pageKey !== (values.page ?? null) || releaseId !== (values.release ?? null)) {
        setHistoryError(null); setVersions(null); setVersion(null); setVersionHtml(null); setRelease(null);
      }
      return true;
    }
    return false;
  }
  function choose(item: PublicationCandidate, checked: boolean) {
    const key = publicationSelectionKey(item);
    setSelected(current => checked ? current.includes(key) || current.length >= selectionLimit ? current : [...current, key] : current.filter(value => value !== key)); setConfirmed(false);
  }
  async function prepare() {
    if (busy.current || sourceBusy || exposureEditing || !publisher || !queue?.can_publish || !reason.trim()) return;
    const items = queue.items.filter(item => selected.includes(publicationSelectionKey(item))); if (!items.length || items.length > selectionLimit) return;
    busy.current = true; setPending(true); setError(null);
    try {
      const value = await request<{ id: string }>(publicationBase + "/prepare", "POST", { selections: items.map(publicationSelection), reason: reason.trim() });
      if (scope.current !== authority) return; setResult(null); open({ publication: value.id }, true); setRefresh(value => value + 1);
    } catch (error) { if (scope.current === authority) setError(error); }
    finally { busy.current = false; setPending(false); }
  }
  async function publish() {
    if (busy.current || sourceBusy || exposureEditing || !publisher || !review?.can_publish || review.id !== publicationId || review.state !== "IN_REVIEW" || !confirmed) return;
    busy.current = true; setPending(true); setReviewError(null);
    try {
      const value = await request<PublishedResult>(publicationBase + "/publish", "POST", { publication_id: review.id, expected_digest: review.digest });
      if (scope.current !== authority) return; setResult(value); setConfirmed(false); setRefresh(value => value + 1);
    } catch (error) { if (scope.current === authority) setReviewError(error); }
    finally { busy.current = false; setPending(false); }
  }
  function startCommand(next: Command) { setCommand(next); setCommandReason(""); setCommandConfirmed(false); setCommandError(null); }
  function closeCommand() { if (!pending) { setCommand(null); setCommandReason(""); } }
  const canRollback = (value: ReleaseHistory) => publisher && value.status === "PUBLISHED" && value.members.every(member => permissions.can(member.entity_type + "s"));
  async function runCommand() {
    if (busy.current || sourceBusy || exposureEditing || !publisher || !command || !commandReason.trim() || !commandConfirmed) return;
    if (command.kind === "return" && (!command.item.can_return || !command.item.workflow)) return;
    if (command.kind === "pointer" && !web?.can_publish) return;
    if (command.kind === "rollback" && !canRollback(command.release)) return;
    busy.current = true; setPending(true); setCommandError(null);
    try {
      if (command.kind === "return") await request(publicationBase + "/return", "POST", { ...command.item.workflow, reason: commandReason.trim() });
      if (command.kind === "pointer") await request(`v1/admin/web/pages/${encodeURIComponent(command.page.page_key)}/pointer`, "POST", { expected_version_id: command.page.published_version_id, target_version_id: command.version?.id ?? null, reason: commandReason.trim() });
      if (command.kind === "rollback") await request(`v1/admin/releases/${encodeURIComponent(command.release.id)}/rollback`, "POST", { change_reason: commandReason.trim() });
      if (scope.current !== authority) return; setCommand(null); setCommandReason(""); setCommandConfirmed(false); setConfirmed(false);
      setQueue(null); setWeb(null); setReview(null); setRelease(null); setVersions(null); setRefresh(value => value + 1);
    } catch (error) { if (scope.current === authority) setCommandError(error); }
    finally { busy.current = false; setPending(false); }
  }
  async function inspectVersion(next: WebVersion) {
    if (!pageKey || busy.current) return; busy.current = true; setPending(true); setHistoryError(null); setVersion(null); setVersionHtml(null);
    try {
      const value = await request<{ html: string }>(`v1/admin/web/pages/${encodeURIComponent(pageKey)}/versions/${encodeURIComponent(next.id)}?locale=${locale}`);
      if (scope.current !== authority || activeView.current !== view) return; setVersion(next); setVersionHtml(value.html);
    } catch (error) { if (scope.current === authority && activeView.current === view) setHistoryError(error); }
    finally { busy.current = false; setPending(false); }
  }
  const returnItem = (item: PublicationItem) => startCommand({ kind: "return", item, label: publicationLabel(item, item.item_key) });
  const commandTitle = command?.kind === "return" ? text.return + " · " + command.label : command?.kind === "rollback" ? text.rollback_release : command?.kind === "pointer" && command.version ? text.restore_version : text.withdraw_page;
  const canPrepare = Boolean(publisher && queue?.can_publish);
  const prepareDocked = activeTab === "queue" && canPrepare && selected.length > 0;
  const confirmDocked = activeTab === "review" && publisher && review?.state === "IN_REVIEW" && !result ? review : null;
  const query = search.trim().toLocaleLowerCase("th");
  const pageQuery = pageSearch.trim().toLocaleLowerCase("th");
  const candidates = queue?.items ?? [];
  const filtered = candidates.filter(item => {
    const match = matchingText([candidateLabel(item), item.label?.en, item.system === "web" ? item.page_key : item.public_id,
      ...(item.items ?? []).flatMap(child => [child.label?.th, child.label?.en])], query);
    const blocked = item.items?.some(hasIssue);
    return match && (filter === "all" || filter === item.system || filter === (blocked ? "blocked" : "ready"));
  });
  const webCount = candidates.filter(item => item.system === "web").length;
  const releaseCount = candidates.length - webCount;
  const historyCount = (queue?.web_history.length ?? 0) + (queue?.release_history.length ?? 0);
  const publishedCount = (queue?.web_history.filter(item => ["PUBLISHED", "PARTIAL"].includes(item.state)).length ?? 0)
    + (queue?.release_history.filter(item => item.status === "PUBLISHED").length ?? 0);
  const issues = review?.pages.reduce((count, page) => count + reviewIssueCount(page), 0) ?? 0;
  const hasReview = Boolean(publicationId || result);
  function changeLocale(nextLocale: string) {
    setConfirmed(false);
    setLocale(nextLocale);
  }
  const reviewStep = !hasReview ? 0 : confirmed || result || review && review.state !== "IN_REVIEW" ? 2 : 1;
  const exposureChanged = () => setRefresh(value => value + 1);
  const backToQueue = "กลับไปคิวรอเผยแพร่";
  const registeredPages = web?.pages.filter(page => matchingText([page.page_key, page.url], pageQuery)) ?? [];
  const tabLabel = { queue: "คิวรอเผยแพร่", review: "ตรวจก่อนปล่อย", history: "ประวัติ & ย้อนเวอร์ชัน" };

  function switchTab(next: WorkspaceTab, reset = false) {
    if (pending || next === activeTab && !reset) return;
    if ((reset || publicationId || result || pageKey || releaseId || sourceDirty) && !open({})) return;
    setDefaultTab(next);
    document.getElementById(tabsId + "-tab-" + next)?.focus();
  }

  function selectDisplayed() {
    if (!canPrepare || pending) return;
    setSelected(current => [...new Set([...current, ...filtered.map(publicationSelectionKey)])].slice(0, selectionLimit));
    setConfirmed(false);
  }

  const prepareAction = <button type="submit" form={prepareFormId} className="button primary"
    disabled={pending || !selected.length || !reason.trim()}>{text.prepare_review} ({selected.length})</button>;

  if (configuration) return <section className="publication-workspace">
    <header className="publication-header">
      <div><h1 id="registry-title" tabIndex={-1}>{text.queue}</h1><p>ลงทะเบียนหน้าเว็บและตั้งค่าข้อมูลที่จะใช้เผยแพร่</p></div>
      <nav className="publication-toolbar"><button type="button" className="button secondary" disabled={configurationDirty}
        onClick={() => { if (location.navigate({ tab: null, page: null, item: null, field: null, publication: null, release: null })) setDefaultTab("queue"); }}>
        {text.queue}
      </button></nav>
    </header>
    {webAllowed ? <WebPublication configurationOnly onEditingChange={setConfigurationDirty} /> : <p>{text.permission_required}</p>}
  </section>;

  return <section className={`publication-workspace${prepareDocked || confirmDocked ? " has-publication-dock" : ""}`}>
    <header className="publication-header">
      <div><h1 id="registry-title" tabIndex={-1}>{text.queue}</h1>
        <p>เลือกข้อมูลที่อนุมัติแล้ว ตรวจเทียบก่อนและหลัง แล้วยืนยันเผยแพร่ขึ้นเว็บไซต์และ Public API</p>
      </div>
      {allowed && <div className="publication-toolbar">
        <button type="button" className="button secondary" disabled={pending || loading} onClick={exposureChanged}>{text.refresh}</button>
        {webAllowed && <button type="button" className="button secondary" disabled={pending}
          onClick={() => location.navigate({ tab: "configuration", publication: null, page: null, release: null })}>ตั้งค่าหน้าเว็บ</button>}
        <LocaleControl locale={locale} disabled={pending} onChange={changeLocale} />
      </div>}
    </header>
    <ErrorSummary message={error ? workflowFailure(error) : ""} />
    {!allowed ? <p>{text.permission_required}</p> : <>
      {loading && <p role="status" className="publication-loading">{text.loading}</p>}
      <div className="publication-kpis" aria-label="สรุปจำนวนรายการเผยแพร่">
        <span className="km-stat-chip">รอเผยแพร่หน้าเว็บ <strong>{queue ? webCount : "—"}</strong></span>
        <span className="km-stat-chip">รอเผยแพร่ข้อมูล API/AI <strong>{queue ? releaseCount : "—"}</strong></span>
        <span className="km-stat-chip">ชุดที่เผยแพร่แล้ว <strong>{queue ? publishedCount : "—"}</strong></span>
      </div>
      {!publisher && <p className="publication-callout" role="note">บัญชีนี้ดูคิวและประวัติได้ ผู้เตรียมชุดตรวจและผู้กดเผยแพร่ต้องมีสิทธิ์ «{text.publish}»</p>}
      {publisher && queue && !queue.can_publish && <p className="publication-callout" data-tone="warning" role="note">
        คิวนี้ยังไม่อนุญาตให้บัญชีปัจจุบันเตรียมหรือเผยแพร่ชุดตรวจ โปรดโหลดข้อมูลล่าสุดและตรวจสิทธิ์ «{text.publish}» กับผู้ดูแล
      </p>}
      <nav className="publication-tabs" role="tablist" aria-label="ขั้นตอนการเผยแพร่">
        {workspaceTabs.map((tab, index) => <button key={tab} type="button" role="tab" id={tabsId + "-tab-" + tab}
          aria-selected={activeTab === tab} aria-controls={tabsId + "-panel-" + tab} tabIndex={activeTab === tab ? 0 : -1}
          aria-disabled={pending && activeTab !== tab ? true : undefined}
          onClick={() => switchTab(tab)} onKeyDown={event => {
            const target = event.key === "Home" ? 0 : event.key === "End" ? workspaceTabs.length - 1
              : event.key === "ArrowRight" ? (index + 1) % workspaceTabs.length
              : event.key === "ArrowLeft" ? (index + workspaceTabs.length - 1) % workspaceTabs.length : null;
            if (target === null) return;
            event.preventDefault(); document.getElementById(tabsId + "-tab-" + workspaceTabs[target])?.focus();
          }}>
          {tabLabel[tab]}
          {tab !== "review" && <span className="publication-tab-count">{tab === "queue" ? candidates.length : historyCount}</span>}
          {tab === "review" && hasReview && <span className="publication-tab-count">{result ? "มีผลการเผยแพร่" : "มีชุดตรวจ"}</span>}
        </button>)}
      </nav>

      <div id={tabsId + "-panel-queue"} role="tabpanel" aria-labelledby={tabsId + "-tab-queue"}
        aria-owns={activeTab === "queue" && canPrepare ? prepareFormId : undefined} hidden={activeTab !== "queue"} tabIndex={0}>
        {activeTab === "queue" && <>
          {sourceId && (sourceKind === "project" || sourceKind === "brand" || sourceKind === "promotion") &&
            <PublicationSourceHistory key={`${authority}:${sourceKind}:${sourceId}`} kind={sourceKind} id={sourceId}
              disabled={commandPending} onBusy={setSourceBusy} onEditingChange={setSourceDirty} onChanged={exposureChanged} />}
          {missingBrands.length > 0 && <div className="publication-handoff-errors" role="alert"><p>{text.not_approved_or_available}</p>
            <ul>{missingBrands.map(id => <li key={id}>{id}</li>)}</ul>
          </div>}
          {queue && <>
            <section className="publication-card publication-queue-toolbar" aria-label="ค้นหาและเลือกรายการเผยแพร่">
              <label className="publication-search">ค้นหาชื่อโครงการ แบรนด์ โปรโมชัน หรือหน้าเว็บ
                <input type="search" value={search} onChange={event => setSearch(event.target.value)} />
              </label>
              <Filters options={queueFilters} value={filter} label="กรองคิวรอเผยแพร่" onChange={setFilter} />
              <div className="publication-toolbar">
                <span className="field-help" role="status">แสดง {filtered.length} จาก {candidates.length} รายการ</span>
                {canPrepare && <>
                  <button type="button" className="button secondary" disabled={pending || selected.length >= selectionLimit || !filtered.some(item => !selected.includes(publicationSelectionKey(item)))}
                    onClick={selectDisplayed}>เลือกทั้งหมดที่แสดง</button>
                  <button type="button" className="button secondary" disabled={pending || !selected.length} onClick={() => setSelected([])}>{text.clear_selection}</button>
                </>}
              </div>
            </section>
            <div className="publication-channels">
              {(["web", "release"] as const).filter(system => (system === "release" || webAllowed) && (filter !== "web" && filter !== "release" || filter === system)).map(system => {
                const title = system === "web" ? text.website_publication : text.data_publication;
                const items = filtered.filter(item => item.system === system);
                return <section className="publication-card publication-channel" key={system} aria-label={title}>
                  <h2>{title}</h2>
                  <p className="publication-muted">{system === "web" ? "หน้าเว็บที่ลูกค้าเปิดดูจริง รวมเนื้อหา FAQ และสื่อที่อนุมัติแล้ว" : "ชุดข้อมูลโครงการ แบรนด์ และโปรโมชันที่ส่งออกไปยัง Public API และระบบ AI"}</p>
                  <ul className="publication-targets">{items.map(item => {
                    const key = publicationSelectionKey(item), label = candidateLabel(item);
                    const children = item.items ?? [], blocked = children.filter(hasIssue).length;
                    const checked = selected.includes(key);
                    return <li key={key} data-publication-target={key} data-selected={checked}>
                      <div className="publication-queue-card-head">
                        <label className="publication-selection">
                          <input type="checkbox" aria-label={`${text.select_item} · ${label}`} checked={checked}
                            disabled={!canPrepare || pending || !checked && selected.length >= selectionLimit}
                            onChange={event => choose(item, event.target.checked)} />
                          <span>{label}</span>
                        </label>
                        <div className="publication-item-heading">
                          <StatusPill>{item.system === "web" ? "หน้าเว็บ" : entityLabels[item.entity_type]}</StatusPill>
                          <ExposureChip exposure={item.ai_exposure} />
                          <StatusPill tone={blocked ? "warning" : "success"}>{blocked ? `ติดเงื่อนไข ${blocked} รายการ` : "พร้อมปล่อย"}</StatusPill>
                        </div>
                      </div>
                      <InternalExposureNotice exposure={item.ai_exposure} href={item.exposure_href} editor={item.exposure_editor}
                        disabled={pending} onChanged={exposureChanged} onEditingChange={setExposureEditing} />
                      <div className="publication-card-actions">
                        {publicationHref(item) && <p><ItemLink item={item} fallback={label} linkText={text.detail} /></p>}
                        {publisher && item.can_return && item.workflow && <button type="button" className="button secondary" disabled={pending}
                          onClick={() => startCommand({ kind: "return", item, label })}>{text.return}</button>}
                      </div>
                      {children.length > 0 && <details open={blocked > 0} className="publication-child-items">
                        <summary>รายการย่อย {children.length} รายการ</summary>
                        <ItemResults items={children} mayReturn={publisher} pending={pending} onReturn={returnItem}
                          onExposureChanged={exposureChanged} onExposureEditing={setExposureEditing} />
                      </details>}
                    </li>;
                  })}</ul>
                  {!items.length && <p className="publication-empty">{filter === "all" && !query ? text.publication_queue_empty : text.empty}</p>}
                </section>;
              })}
            </div>
          </>}
        </>}
      </div>
      {activeTab === "queue" && canPrepare && <form className="publication-card publication-prepare" id={prepareFormId} onSubmit={event => { event.preventDefault(); void prepare(); }}>
        <div className="publication-section-heading"><h2>เหตุผลในการเตรียมชุดตรวจ</h2>
          <span className="km-stat-chip">เลือกแล้ว <strong>{selected.length} / {selectionLimit}</strong></span>
        </div>
        <label className="workflow-reason">{text.reason}
          <textarea ref={reasonInput} value={reason} rows={3} maxLength={2000} required disabled={pending}
            placeholder="เช่น อัปเดตข้อมูลโครงการและโปรโมชันประจำเดือน" onChange={event => setReason(event.target.value)} />
        </label>
        {!prepareDocked && <div className="workflow-actions">{prepareAction}</div>}
      </form>}
      {prepareDocked && <div className="publication-action-dock" role="region" aria-label="เตรียมชุดตรวจจากรายการที่เลือก">
        <div className="workflow-actions">
          <span>เลือกแล้ว <strong>{selected.length} / {selectionLimit}</strong></span>
          <button type="button" className="button secondary" disabled={pending} onClick={() => moveTo(reasonInput.current)}>
            {reason.trim() ? "ตรวจเหตุผล" : "กรอกเหตุผล"}
          </button>
          {prepareAction}
        </div>
      </div>}

      <div id={tabsId + "-panel-review"} role="tabpanel" aria-labelledby={tabsId + "-tab-review"} hidden={activeTab !== "review"} tabIndex={0}>
        {activeTab === "review" && <section className="publication-review" aria-label={text.review_publication}>
          <div className="publication-section-heading">
            <h2 ref={reviewHeading} tabIndex={-1}>{text.review_publication}</h2>
            <button type="button" className="button secondary" disabled={pending} onClick={() => switchTab("queue", hasReview)}>← {backToQueue}</button>
          </div>
          <ol className="publication-steps" aria-label="ขั้นตอนปล่อยข้อมูล">
            {["เลือกรายการ", "ตรวจก่อน–หลังและตัวอย่าง", "ยืนยันเผยแพร่"].map((step, index) =>
              <li key={step} aria-current={index === reviewStep ? "step" : undefined}>
                <span>{index + 1}</span>{step}
              </li>)}
          </ol>
          <ErrorSummary message={reviewError ? workflowFailure(reviewError) : ""} />
          {!hasReview && <p className="publication-empty">เลือกรายการจากคิวและเตรียมชุดตรวจก่อน เพื่อดูสิ่งที่จะเปลี่ยนและตัวอย่างหน้าเว็บ</p>}
          {publicationId && !webAllowed && <p className="publication-empty">{text.permission_required}</p>}
          {publicationId && webAllowed && !result && <div className="publication-card publication-review-summary">
            <div className="publication-section-heading">
              <div><h3>{text.reason}</h3>{review ? <p>{review.reason}</p> : reviewLoading ? <p role="status">{text.loading}</p> : null}</div>
              <LocaleControl locale={locale} disabled={pending} onChange={changeLocale} inReview />
            </div>
            {review && <div className="publication-item-heading">
              <StatusPill tone={statusTone(review.state)}>{review.state === "IN_REVIEW" ? "เตรียมชุดตรวจแล้ว" : review.state === "PUBLISHED" ? "เผยแพร่แล้ว" : workflowStateLabel(review.state)}</StatusPill>
              <span className="km-stat-chip">รายการในชุด <strong>{review.pages.length}</strong></span>
              <StatusPill tone={issues ? "warning" : "success"}>{issues ? `ติดเงื่อนไข ${issues} รายการ` : "ไม่พบรายการติดเงื่อนไข"}</StatusPill>
            </div>}
          </div>}
          {review && !result && <>
            {review.state === "IN_REVIEW" && !review.can_publish && <p className="publication-callout" data-tone="warning" role="note">
              บัญชีปัจจุบันยังเผยแพร่ชุดนี้ไม่ได้ ตามหลักการตรวจสอบสองชั้น (Four-Eyes) ผู้แก้ไข ผู้ตรวจภาษาอังกฤษ หรือผู้อนุมัติเนื้อหาต้องให้ผู้มีสิทธิ์เผยแพร่คนอื่นกดปล่อย หากมีรายการติดเงื่อนไข ให้ตรวจรายละเอียดด้านล่าง
            </p>}
            {review.pages.map((page, index) => {
              const label = publicationLabel(page, page.page_key ?? page.member?.public_id ?? page.member?.entity_id ?? String(index + 1));
              return <article key={page.page_key ?? page.member?.entity_id ?? index} className="publication-reviewed-page">
                <h3><ItemLink item={page} fallback={label} /></h3>
                {page.status === "REJECTED" && <p><StatusPill tone="warning">{text.rejected}</StatusPill> {publicationIssue(page.code)}</p>}
                {page.issues?.length ? <ul className="publication-issues">{page.issues.map((issue, index) => <li key={index}>{publicationIssue(issue.code)}{issue.label?.th && <> · {issue.label.th}</>}</li>)}</ul> : null}
                <Comparison before={page.previous ?? null} after={page.preview} beforeRedacted={page.previous_redacted} afterRedacted={page.preview_redacted} expanded />
                {page.html && !page.preview_redacted && page.system !== "release" && <Preview html={page.html} label={label} />}
                {page.items.length > 0 && <ItemResults items={page.items} mayReturn={publisher} pending={pending} onReturn={returnItem}
                  onExposureChanged={exposureChanged} onExposureEditing={setExposureEditing} />}
              </article>;
            })}
          </>}
          {result && <section className="publication-card publication-results" aria-live="polite">
            <div className="publication-section-heading">
              <h3>{text.publication_results}</h3>
              <StatusPill tone={statusTone(result.state)}>{result.state === "PUBLISHED" ? "เผยแพร่แล้ว" : workflowStateLabel(result.state)}</StatusPill>
            </div>
            <p className="publication-muted">เผยแพร่สำเร็จ {result.page_count} รายการ</p>
            <ul className="publication-history">{result.outcomes.map((outcome, index) => {
              const laterRejection = outcome.page_key && result.outcomes.some(item => item.page_key === outcome.page_key && item.status === "REJECTED");
              const state = outcome.status ?? (outcome.code || laterRejection ? "REJECTED" : outcome.items?.some(hasIssue) || outcome.rejected?.length ? "PARTIAL" : "");
              const stateLabel = state === "REJECTED" ? text.rejected : state === "PUBLISHED" ? "เผยแพร่แล้ว"
                : state ? workflowStateLabel(state) : result.state === "RETURNED" ? "ยังไม่มีการเผยแพร่" : "ตรวจรายการแล้ว";
              return <li key={(outcome.page_key ?? outcome.member?.entity_id ?? "") + ":" + index}>
                <div className="publication-item-heading">
                  <strong><ItemLink item={outcome} fallback={outcome.page_key ?? outcome.member?.public_id ?? outcome.member?.entity_id ?? String(index + 1)} /></strong>
                  <StatusPill tone={statusTone(state)}>{stateLabel}</StatusPill>
                </div>
                {outcome.code && <p>{publicationIssue(outcome.code)}</p>}
                {outcome.items?.length ? <ItemResults items={outcome.items} mayReturn={publisher} pending={pending} onReturn={returnItem}
                  onExposureChanged={exposureChanged} onExposureEditing={setExposureEditing} /> : null}
                {outcome.rejected?.map(item => <p key={item.entity_type + item.entity_id}><StatusPill tone="warning">{text.rejected}</StatusPill> {item.public_id ?? item.entity_id} · {publicationIssue(item.code)}</p>)}
              </li>;
            })}</ul>
            <button type="button" className="button secondary" disabled={pending} onClick={() => { setHistoryFilter("all"); switchTab("history", true); }}>ดูประวัติการเผยแพร่</button>
          </section>}
          {confirmDocked && <div className="publication-action-dock" role="region" aria-label="ยืนยันการเผยแพร่รายการที่ตรวจ">
            <div className="workflow-actions">
              <button type="button" className="button secondary" onClick={() => moveTo(reviewHeading.current)}>{text.review_publication}</button>
              <label className="publication-selection"><input type="checkbox" checked={confirmed} disabled={pending || !confirmDocked.can_publish}
                onChange={event => setConfirmed(event.target.checked)} /><span>{text.confirm_publication}</span></label>
              <button type="button" className="button primary" disabled={pending || !confirmDocked.can_publish || !confirmed} onClick={() => void publish()}>{text.publish}</button>
            </div>
          </div>}
        </section>}
      </div>

      <div id={tabsId + "-panel-history"} role="tabpanel" aria-labelledby={tabsId + "-tab-history"} hidden={activeTab !== "history"} tabIndex={0}>
        {activeTab === "history" && <>
          {(pageKey || releaseId) && <section className="publication-history-panel publication-inspector" aria-label="รายละเอียดฉบับเผยแพร่">
            <div className="publication-section-heading">
              {pageKey && <h2 ref={historyHeading} tabIndex={-1}>{text.web_history} · {pageKey}</h2>}
              {releaseId && <h2 ref={pageKey ? undefined : historyHeading} tabIndex={-1}>{text.release_history}{release && ` · ${release.change_reason}`}</h2>}
              <button type="button" className="button secondary" disabled={pending} onClick={() => switchTab("history", true)}>กลับไปประวัติทั้งหมด</button>
            </div>
            <ErrorSummary message={historyError ? workflowFailure(historyError) : ""} />
            {pageKey && (webAllowed ? <>
              {!versions && !historyError && <p role="status">{text.loading}</p>}
              {versions && !versions.length && <p className="publication-empty">{text.publication_history_empty}</p>}
              <ol className="publication-history publication-timeline">{versions?.map(item => <li key={item.id}>
                <div><p>{item.change_reason || "—"}</p><p className="publication-muted">{dateTime(item.published_at)}</p>
                  {item.id === selectedPage?.published_version_id && <StatusPill tone="success">{text.current_version}</StatusPill>}
                </div>
                <button type="button" className="button secondary" aria-pressed={version?.id === item.id} disabled={pending}
                  onClick={() => void inspectVersion(item)}>{text.version} {item.version_no}</button>
              </li>)}</ol>
              {version && versionHtml && <div className="publication-version-preview">
                <h3>{text.version} {version.version_no}</h3>
                <Preview html={versionHtml} label={`${pageKey} · ${version.version_no}`} />
              </div>}
              {publisher && web?.can_publish && selectedPage && (selectedPage.published_version_id || version && versionHtml) &&
                <div className="publication-danger-bar">
                  <p>การคืนหรือถอนเวอร์ชันมีผลกับหน้าเว็บที่ลูกค้าเปิดอยู่ ต้องระบุเหตุผลและยืนยันก่อนเปลี่ยน</p>
                  <div className="publication-toolbar">
                    {version && versionHtml && selectedPage.published_version_id !== version.id && <button type="button" className="button secondary" disabled={pending}
                      onClick={() => startCommand({ kind: "pointer", page: selectedPage, version })}>{text.restore_version}</button>}
                    {selectedPage.published_version_id && <button type="button" className="button secondary" disabled={pending}
                      onClick={() => startCommand({ kind: "pointer", page: selectedPage, version: null })}>{text.withdraw_page}</button>}
                  </div>
                </div>}
            </> : <p>{text.permission_required}</p>)}
            {releaseId && !release && !historyError && <p role="status">{text.loading}</p>}
            {release && <>
              <div className="publication-item-heading">
                <StatusPill tone={statusTone(release.status)}>{release.status === "PUBLISHED" ? "เผยแพร่แล้ว" : text.rolled_back}</StatusPill>
                <span>{dateTime(release.published_at)}</span>
                <span>ผู้เผยแพร่ <ActorName id={release.published_by} /></span>
              </div>
              {release.rolled_back_at && <p className="publication-muted">{text.rolled_back} · {release.rollback_reason} · {dateTime(release.rolled_back_at)} · <ActorName id={release.rolled_back_by} /></p>}
              <div className="publication-member-table" role="table" aria-label="รายการในชุดเผยแพร่">
                <div className="publication-member-row publication-member-head" role="row">
                  <span role="columnheader">รายการ</span><span role="columnheader">เวอร์ชันก่อนหน้า</span><span role="columnheader">เวอร์ชันใหม่</span>
                </div>
                <ul className="publication-history" role="rowgroup">{release.members.map(member => <li className="publication-member-row" role="row" key={member.entity_type + member.entity_id}>
                  <strong role="rowheader">{member.public_id ?? member.entity_id}<small>{entityLabels[member.entity_type]}</small></strong>
                  <span role="cell">{member.before_version_id ?? "—"}</span>
                  <span role="cell">{member.after_version_id}</span>
                </li>)}</ul>
              </div>
              {canRollback(release) && <div className="publication-danger-bar">
                <p>การย้อนกลับทั้งชุดจะคืนเวอร์ชันของรายการด้านบนใน Public API และระบบ AI</p>
                <button type="button" className="button secondary" disabled={pending} onClick={() => startCommand({ kind: "rollback", release })}>{text.rollback_release}</button>
              </div>}
            </>}
          </section>}
          {webAllowed && <Filters options={historyFilters} value={historyFilter} label="ประเภทประวัติ" onChange={setHistoryFilter} />}
          <div className="publication-history-grid">
            {(!webAllowed || historyFilter !== "web") && <section className="publication-history-panel"><h2>{text.release_history}</h2>
              <ul className="publication-history">{queue?.release_history.map(item => <li key={item.id}>
                <div className="publication-list-row"><div><h3>{item.change_reason}</h3>
                  <p className="publication-muted">{dateTime(item.published_at)}</p></div>
                  <StatusPill tone={statusTone(item.status)}>{item.status === "PUBLISHED" ? "เผยแพร่แล้ว" : text.rolled_back}</StatusPill>
                </div>
                <button type="button" className="button secondary" aria-label={text.detail + " · " + item.change_reason}
                  disabled={pending} onClick={() => open({ release: item.id })}>{text.detail}</button>
              </li>)}</ul>
              {queue && !queue.release_history.length && <p className="publication-empty">{text.publication_history_empty}</p>}
            </section>}
            {webAllowed && historyFilter !== "release" && <section className="publication-history-panel">
              <h2>{text.web_history}</h2>
              <ul className="publication-history">{queue?.web_history.map(item => <li key={item.id}>
                <div className="publication-list-row"><div><h3>{item.reason}</h3>
                  <p className="publication-muted">{dateTime(item.created_at)} · {item.page_count} รายการ</p></div>
                  <StatusPill tone={statusTone(item.state)}>{item.state === "IN_REVIEW" ? text.prepared : item.state === "PUBLISHED" ? "เผยแพร่แล้ว" : workflowStateLabel(item.state)}</StatusPill>
                </div>
                <button type="button" className="button secondary" aria-label={text.detail + " · " + item.reason}
                  disabled={pending} onClick={() => open({ publication: item.id })}>{text.detail}</button>
              </li>)}</ul>
              {queue && !queue.web_history.length && <p className="publication-empty">{text.publication_history_empty}</p>}
              <section className="publication-registered-pages" aria-label="หน้าเว็บที่ลงทะเบียน">
                <h3>หน้าเว็บที่ลงทะเบียน</h3>
                <label className="publication-search">ค้นหาหน้าเว็บที่ลงทะเบียน
                  <input type="search" value={pageSearch} onChange={event => setPageSearch(event.target.value)} />
                </label>
                <ul className="publication-history">{registeredPages.map(page => <li key={page.page_key} className="publication-list-row">
                  <div><strong>{page.page_key}</strong>{page.url && <p className="publication-muted">{page.url}</p>}</div>
                  <button type="button" className="button secondary" aria-label={text.web_history + " · " + page.page_key}
                    disabled={pending} onClick={() => open({ page: page.page_key })}>ดูเวอร์ชัน</button>
                </li>)}</ul>
                {web && !registeredPages.length && <p className="publication-empty">{pageQuery ? text.empty : "ยังไม่มีหน้าเว็บที่ลงทะเบียน"}</p>}
              </section>
            </section>}
          </div>
        </>}
      </div>
    </>}
    {command && <DetailDialog dialogId="publication-command" title={commandTitle} onClose={closeCommand}>
      <form className="workflow-form" onSubmit={event => { event.preventDefault(); void runCommand(); }}><ErrorSummary message={commandError ? workflowFailure(commandError) : ""} />
        <label className="workflow-reason">{text.reason}<textarea value={commandReason} rows={3} maxLength={2000} required disabled={pending} onChange={event => { setCommandReason(event.target.value); setCommandConfirmed(false); }} /></label>
        <label className="publication-selection"><input type="checkbox" checked={commandConfirmed} disabled={pending} onChange={event => setCommandConfirmed(event.target.checked)} /><span>{command.kind === "pointer" ? text.confirm_pointer_change : command.kind === "rollback" ? text.confirm_release_rollback : text.confirm}</span></label>
        <div className="workflow-actions"><button type="button" className="button secondary" disabled={pending} onClick={closeCommand}>{text.cancel}</button><button className="button primary" disabled={pending || !commandReason.trim() || !commandConfirmed}>{commandTitle}</button></div>
      </form>
    </DetailDialog>}
  </section>;
}
