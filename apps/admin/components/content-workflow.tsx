"use client";
import { useCallback, useEffect, useId, useRef, useState, type ReactNode } from "react";
import { ActorName, useHubPermissions } from "./accounts";
import { capabilityKey } from "@/lib/hub-permissions";
import { request } from "./hub-request";
import { DetailDialog } from "./registry-motion";
import { ErrorSummary, dateTime } from "./content-operations-shared";
import { publicationValue } from "./publication-comparison";
import { ExposureChip, InternalExposureNotice } from "./content-exposure";
import { workflowAllowed, workflowCommand, workflowFailure, workflowKey, workflowReadPath, workflowRequiresReason, workflowMatchesSource,
  workflowText as text, submitWorkflowItems, loadWorkflowInventory, workflowSubmissionAllowed, workflowSubmitCommand, publicationHref,
  type SubmissionOutcome, type WorkflowAction, type WorkflowInventory, type WorkflowInventoryItem, type WorkflowInventoryPage, type WorkflowInventoryScope, type WorkflowKind,
  type WorkflowInput, type WorkflowSnapshot, type WorkflowSourceStamp, type WorkflowSubmissionSnapshot, type WorkflowTarget } from "@/lib/content-workflow";
import "./content-workflow.css";

/** Read one saved object. A failed command never changes the caller's draft. */
export function useContentWorkflow(target: WorkflowTarget | null, revision: string | number = 0) {
  const permissions = useHubPermissions(), authority = capabilityKey(permissions.account);
  const path = target ? workflowReadPath(target) : "", scope = path + authority;
  const activeScope = useRef(scope); activeScope.current = scope;
  const [record, setRecord] = useState<{ scope: string; value: WorkflowSnapshot } | null>(null);
  const [loading, setLoading] = useState(false), [pending, setPending] = useState(false), [error, setError] = useState<unknown>(null), [stale, setStale] = useState(false), [refreshKey, setRefreshKey] = useState(0);
  const busy = useRef(false), enabled = permissions.ready && permissions.account?.status === "ACTIVE" && ["projects", "brands", "knowledge", "promotions"].some(tab => permissions.can(tab));
  const snapshot = record?.scope === scope ? record.value : null;
  useEffect(() => {
    let live = true; setRecord(null); setError(null); setStale(false);
    if (!path || !enabled) { setLoading(false); return; }
    setLoading(true);
    request<WorkflowSnapshot>(path).then(value => { if (live) setRecord({ scope, value }); }).catch(error => { if (live) setError(error); }).finally(() => { if (live) setLoading(false); });
    return () => { live = false; };
  }, [path, scope, enabled, revision, refreshKey]);
  const refresh = useCallback(() => { if (!busy.current) setRefreshKey(value => value + 1); }, []);
  async function execute(action: WorkflowAction, input: WorkflowInput = {}) {
    if (busy.current || activeScope.current !== scope || !snapshot || stale || !workflowAllowed(permissions.capabilities, snapshot, action)) return null;
    busy.current = true; setPending(true); setError(null);
    try {
      const command = workflowCommand(snapshot, action, input);
      const value = await request<WorkflowSnapshot>(command.path, "POST", command.body);
      if (activeScope.current !== scope) return null;
      setRecord({ scope, value }); return value;
    } catch (error) {
      if (activeScope.current === scope) { setError(error); setStale((error as { status?: number })?.status === 409); }
      return null;
    } finally { busy.current = false; setPending(false); }
  }
  return { snapshot, loading, pending, error, stale, refresh, execute };
}

/** Dirty normal forms block fresh hashes. No incomplete page is submittable. */
export function useContentWorkflowItems(scope: WorkflowInventoryScope | null, { revision = 0, blocked = false }: { revision?: string | number; blocked?: boolean } = {}) {
  const permissions = useHubPermissions(), authority = capabilityKey(permissions.account);
  const key = scope ? JSON.stringify([scope.level, scope.id, scope.phase ?? null, authority, revision]) : "";
  const active = useRef(""); active.current = key + ":" + blocked;
  const [record, setRecord] = useState<{ key: string; value: WorkflowInventory } | null>(null), [loading, setLoading] = useState(false);
  const [error, setError] = useState<unknown>(null), [refreshKey, setRefreshKey] = useState(0);
  const enabled = permissions.ready && permissions.account?.status === "ACTIVE" && ["projects", "brands", "knowledge"].some(tab => permissions.can(tab));
  useEffect(() => {
    let live = true; const expected = key + ":" + blocked; setRecord(null); setError(null);
    if (!scope || !enabled || blocked) { setLoading(false); return; }
    setLoading(true);
    loadWorkflowInventory(scope, path => request<WorkflowInventoryPage>(path), () => live && active.current === expected)
      .then(value => { if (live && active.current === expected) setRecord({ key, value }); })
      .catch(error => { if (live && active.current === expected) setError(error); })
      .finally(() => { if (live && active.current === expected) setLoading(false); });
    return () => { live = false; };
  }, [key, enabled, blocked, revision, refreshKey]);
  const value = !blocked && record?.key === key ? record.value : null;
  const refresh = () => { if (enabled && !blocked) { setRecord(null); setLoading(true); setRefreshKey(value => value + 1); } };
  return { scope: value?.scope ?? null, items: value?.items ?? [], complete: value !== null, loading, error, refresh };
}

type ApprovalOutcome = { item: WorkflowInventoryItem } & ({ status: "approved" } | { status: "failed"; error: unknown });

const workflowKindLabels: Record<WorkflowKind, string> = {
  project: "โครงการ", brand: "แบรนด์", model: "รหัสแบบจาก REM", faq: "คำถามที่พบบ่อย", section: "เนื้อหา", selling_point: "จุดขาย", contact: "ช่องทางติดต่อ",
  fact: "ข้อมูลโครงการ", building: "อาคาร", facility: "ส่วนกลาง", feature: "นวัตกรรมและจุดเด่น", place: "สถานที่ใกล้เคียง", asset: "ไฟล์สื่อ",
  project_asset: "สื่อโครงการ", brand_asset: "สื่อแบรนด์", type_asset: "สื่อแบบที่อยู่อาศัย", asset_context: "ข้อมูลประกอบสื่อ", media_link: "ลิงก์สื่อ", media_target: "ตำแหน่งแสดงสื่อ",
  unit_type: "แบบที่อยู่อาศัย", price: "ราคา", disclosure: "ข้อมูลทางกฎหมาย", sales_term: "เงื่อนไขการขาย", programme: "โปรแกรมโซลูชัน", progress: "ความคืบหน้าการก่อสร้าง",
  solar: "ข้อมูลโซลาร์", article: "บทความ", question: "คำถามมาตรฐาน", glossary: "คำศัพท์", promotion: "โปรโมชั่น", page_config: "การตั้งค่าหน้าเว็บ",
};

function inventoryLabel(item: WorkflowInventoryItem) {
  return item.label?.th || item.label?.en || workflowKindLabels[item.kind];
}

// One inventory and one action owner serve the main and compact controls.
export function SavedContentSubmission({ scope, revision, disabled = false, onChanged, onApproved, onBusyChange, onExposureChanged, renderHeaders }: {
  scope: WorkflowInventoryScope; revision?: string | number; disabled?: boolean;
  onChanged: (outcomes: SubmissionOutcome[]) => void | Promise<void>; onApproved: () => void | Promise<void>;
  onBusyChange: (busy: boolean) => void;
  onExposureChanged?: () => void | Promise<void>;
  renderHeaders: (actions: ReactNode, compactActions: ReactNode, details: ReactNode) => ReactNode;
}) {
  const permissions = useHubPermissions(), id = useId();
  const inventory = useContentWorkflowItems(scope, { revision, blocked: disabled });
  const [outcomes, setOutcomes] = useState<SubmissionOutcome[]>([]), [error, setError] = useState<unknown>(null);
  const [pending, setPending] = useState(false), [exposureEditing, setExposureEditing] = useState(false);
  const [batch, setBatch] = useState<WorkflowInventoryItem[] | null>(null), [reason, setReason] = useState("");
  const [approvalResults, setApprovalResults] = useState<ApprovalOutcome[] | null>(null);
  const busy = useRef(false), active = useRef(true), blocked = useRef(disabled), detailsRef = useRef<HTMLDivElement>(null);
  blocked.current = disabled;
  useEffect(() => { active.current = true; return () => { active.current = false; }; }, []);

  const locked = disabled || pending || exposureEditing || inventory.loading || !inventory.complete;
  const canEdit = ["projects", "brands", "knowledge"].some(tab => permissions.can(tab, "edit"));
  const canReview = ["projects", "brands", "knowledge"].some(tab => permissions.can(tab, "approve"));
  const completed = new Set(outcomes.filter(item => item.status === "submitted").map(item => workflowKey(item.snapshot) + item.snapshot.expected_hash));
  const submittable = inventory.items.filter(item => workflowSubmissionAllowed(permissions.capabilities, item) && !completed.has(workflowKey(item) + item.expected_hash));
  const approvable = inventory.items.filter(item => item.state === "IN_REVIEW" && workflowAllowed(permissions.capabilities, item, "approve"));
  const internalDrafts = submittable.filter(item => item.ai_exposure === "internal");
  const requiresReason = batch?.some(item => item.self_approval || workflowRequiresReason(item, "approve")) ?? false;
  const byKey = batch ? new Map(approvable.map(item => [workflowKey(item), item])) : null;
  const batchCurrent = batch?.every(item => {
    const current = byKey?.get(workflowKey(item));
    return current?.expected_hash === item.expected_hash && current.source_revision === item.source_revision
      && current.approval_requires_reason === item.approval_requires_reason && current.self_approval === item.self_approval;
  });
  const exposureBusy = (value: boolean) => { setExposureEditing(value); onBusyChange(value); };
  async function exposureChanged() { await onExposureChanged?.(); inventory.refresh(); }

  async function submit() {
    if (busy.current || locked || batch || !submittable.length) return;
    busy.current = true; setPending(true); setError(null); onBusyChange(true);
    try {
      const result = await submitWorkflowItems(submittable.map(item => ({ label: inventoryLabel(item), href: publicationHref(item), snapshot: item })), item => {
        if (!active.current) return Promise.reject({ status: 403 });
        if (blocked.current) return Promise.reject({ code: "source_changed" });
        const command = workflowSubmitCommand(item);
        return request<WorkflowSubmissionSnapshot>(command.path, "POST", command.body);
      });
      if (!active.current) return;
      setOutcomes(previous => [...previous.filter(item => !result.some(next => workflowKey(next.snapshot) === workflowKey(item.snapshot))), ...result]);
      await onChanged(result);
      // A Manager who can also edit may approve items just submitted here.
      // Keep failed submit snapshots until an explicit reload, as before.
      if (canReview && result.every(item => item.status === "submitted")) inventory.refresh();
    } catch (error) { if (active.current) setError(error); }
    finally { busy.current = false; if (active.current) { setPending(false); onBusyChange(false); } }
  }

  function openBatch() {
    if (locked || busy.current || batch || !approvable.length) return;
    setBatch(approvable); setReason(""); setApprovalResults(null); onBusyChange(true);
  }
  function closeBatch() {
    if (busy.current) return;
    setBatch(null); onBusyChange(false);
  }
  async function approve() {
    if (busy.current || locked || !batch?.length || !batchCurrent || (requiresReason && !reason.trim())) return;
    busy.current = true; setPending(true);
    const results: ApprovalOutcome[] = [];
    try {
      for (const item of batch) {
        if (!active.current) return;
        try {
          if (blocked.current) throw { code: "source_changed" };
          const command = workflowCommand(item, "approve", { reason });
          await request<WorkflowSnapshot>(command.path, "POST", command.body);
          results.push({ item, status: "approved" });
        } catch (error) { results.push({ item, status: "failed", error }); }
      }
      if (!active.current) return;
      setApprovalResults(results);
      inventory.refresh();
      await onApproved();
    } finally { busy.current = false; if (active.current) setPending(false); }
  }

  function controls(compact: boolean) {
    return <>
      {(canEdit || canReview) && <button type="button" className="button secondary" disabled={disabled || pending || Boolean(batch) || exposureEditing || inventory.loading} onClick={inventory.refresh}>{text.refresh}</button>}
      {canEdit && <button type="button" className="button primary" disabled={locked || Boolean(batch) || !submittable.length} onClick={() => void submit()}>{text.submit_all} ({submittable.length})</button>}
      {approvable.length > 0 && <button type="button" className="button secondary" disabled={locked || Boolean(batch)} onClick={openBatch}>{text.approve_all} ({approvable.length})</button>}
      {compact && (outcomes.length > 0 || Boolean(error || inventory.error)) && <button type="button" className="button secondary" onClick={() => {
        detailsRef.current?.scrollIntoView({ block: "center" }); detailsRef.current?.focus({ preventScroll: true });
      }}>{outcomes.length ? text.submit_results : text.detail}</button>}
    </>;
  }
  const details = <div className="workspace-workflow-feedback" ref={detailsRef} tabIndex={-1} role="region" aria-label={text.submit_all}>
    <ErrorSummary message={inventory.error || error ? workflowFailure(inventory.error || error) : ""} />
    {(inventory.loading || pending && !batch) && <p role="status">{text.loading}</p>}
    {internalDrafts.length > 0 && <><p className="internal-edited-count">{text.internal_edited_count.replace("{n}", String(internalDrafts.length)).replace("{m}", String(submittable.length))}</p><details><summary>{text.submit_all} · <ExposureChip exposure="internal" /></summary>
      <ul>{internalDrafts.map(item => <li key={workflowKey(item)}>{inventoryLabel(item)}<InternalExposureNotice exposure="internal" href={item.exposure_href} editor={item.exposure_editor} disabled={locked || Boolean(batch)} onEditingChange={exposureBusy} onChanged={exposureChanged} /></li>)}</ul>
    </details></>}
    {outcomes.length > 0 && <><h3>{text.submit_results}</h3><ul className="workflow-results" aria-live="polite">{outcomes.map(item => <li key={workflowKey(item.snapshot)}><strong>{publicationHref(item) ? <a href={publicationHref(item)!}>{item.label}</a> : item.label}</strong> · {item.status === "submitted" ? workflowStateLabel(item.result.state) : text.rejected}{item.status === "failed" && <p>{workflowFailure(item.error)}</p>}<InternalExposureNotice exposure={item.snapshot.ai_exposure} href={item.snapshot.exposure_href} editor={item.snapshot.exposure_editor} disabled={disabled || pending || Boolean(batch)} onEditingChange={exposureBusy} onChanged={exposureChanged} /></li>)}</ul></>}
  </div>;
  return <>
    {renderHeaders(controls(false), controls(true), details)}
    {batch && <DetailDialog dialogId={id} title={`${text.approve_all} (${batch.length})`} onClose={closeBatch}>
      {approvalResults ? <div aria-live="polite">
        <h3>{text.approve_results}</h3>
        <ul className="workflow-results">{approvalResults.map(({ item, ...result }) => <li key={workflowKey(item)}>
          <strong>{inventoryLabel(item)}</strong> · {workflowKindLabels[item.kind]} · {result.status === "approved" ? text.APPROVED : text.rejected}
          {result.status === "failed" && <p>{workflowFailure(result.error)}</p>}
        </li>)}</ul>
      </div> : <form className="workflow-form" onSubmit={event => { event.preventDefault(); void approve(); }}>
        <ul className="workflow-results">{batch.map(item => <li key={workflowKey(item)}>
          <strong>{inventoryLabel(item)}</strong> · {workflowKindLabels[item.kind]}
          <div className="workflow-batch-warnings">
            {(item.self_approval || workflowRequiresReason(item, "approve")) && <span className="km-status-badge is-warning">{text.self_approval} · ต้องระบุเหตุผล</span>}
            {item.ai_exposure === "internal" && <ExposureChip exposure="internal" />}
          </div>
        </li>)}</ul>
        <label className="workflow-reason" htmlFor={`${id}-reason`}>{text.reason}
          <textarea id={`${id}-reason`} rows={3} maxLength={2000} required={requiresReason} value={reason} disabled={pending} onChange={event => setReason(event.target.value)} />
        </label>
        {!pending && !batchCurrent && <p role="status">{text.stale_item}</p>}
        {pending && <p role="status">กำลังอนุมัติรายการ…</p>}
        <div className="workflow-actions">
          <button type="button" className="button secondary" disabled={pending} onClick={closeBatch}>{text.cancel}</button>
          <button className="button primary" disabled={locked || !batchCurrent || requiresReason && !reason.trim()}>ยืนยันอนุมัติ ({batch.length})</button>
        </div>
      </form>}
    </DetailDialog>}
  </>;
}

export type ContentWorkflowProps = {
  target: WorkflowTarget | null; label: string; revision?: string | number; disabled?: boolean; submitDisabled?: boolean;
  draft?: { dirty: boolean; valid: boolean; sourceStamp: WorkflowSourceStamp; getChanges: () => Record<string, unknown> | null | Promise<Record<string, unknown> | null> };
  onChanged?: (snapshot: WorkflowSnapshot) => void | Promise<void>;
  onStateChange?: (snapshot: WorkflowSnapshot | null) => void;
  onEditingChange?: (editing: boolean) => void;
  onReload?: () => void | Promise<void>;
};
export function ContentWorkflow({ target, label, revision, disabled = false, submitDisabled = false, draft, onChanged, onStateChange, onEditingChange, onReload }: ContentWorkflowProps) {
  const permissions = useHubPermissions(), workflow = useContentWorkflow(target, revision), id = useId();
  const [choice, setChoice] = useState<Exclude<WorkflowAction, "submit"> | null>(null), [reason, setReason] = useState(""), [localError, setLocalError] = useState<unknown>(null);
  const acting = useRef(false), [preparing, setPreparing] = useState(false);
  const [exposureEditing, setExposureEditing] = useState(false);
  const draftKey = (target ? workflowKey(target) : "") + ":" + String(revision ?? ""), [conflictedDraft, setConflictedDraft] = useState<string | null>(null);
  const callbacks = useRef({ onStateChange, onEditingChange }); callbacks.current = { onStateChange, onEditingChange };
  useEffect(() => { callbacks.current.onStateChange?.(workflow.snapshot); }, [workflow.snapshot]);
  useEffect(() => { callbacks.current.onEditingChange?.(Boolean(choice || workflow.pending || preparing || exposureEditing)); return () => callbacks.current.onEditingChange?.(false); }, [choice, workflow.pending, preparing, exposureEditing]);
  useEffect(() => { setChoice(null); setReason(""); setLocalError(null); }, [target ? workflowKey(target) : "", permissions.account?.id]);
  useEffect(() => { if (workflow.stale && draft?.dirty) setConflictedDraft(draftKey); }, [workflow.stale, draft?.dirty, draftKey]);
  const item = workflow.snapshot;
  async function perform(action: WorkflowAction) {
    if (acting.current || disabled || action === "submit" && submitDisabled || workflow.pending || workflow.stale || needsReload || action !== "save_approve" && draft?.dirty
      || action === "save_approve" && (!draft?.dirty || !draft.valid || revision === undefined || !sourceMatches)) return;
    acting.current = true; setPreparing(true); setLocalError(null);
    try {
      const changes = action === "save_approve" ? await draft?.getChanges() : undefined;
      if (action === "save_approve" && !changes) return;
      const result = await workflow.execute(action, { reason, ...(changes ? { changes, sourceStamp: draft?.sourceStamp } : {}) });
      if (!result) return;
      setChoice(null); setReason("");
      try { await onChanged?.(result); } catch (error) { setLocalError(error); }
    } catch (error) { setLocalError(error); }
    finally { acting.current = false; setPreparing(false); }
  }
  if (!target) return null;
  const actions = (["submit", "approve", "return", "withdraw", "save_approve"] as const).filter(action =>
    workflowAllowed(permissions.capabilities, item, action) && (action !== "save_approve" || draft?.dirty));
  const needsReload = Boolean(draft?.dirty && conflictedDraft === draftKey);
  const sourceMatches = workflowMatchesSource(item, draft?.sourceStamp);
  const locked = disabled || workflow.pending || preparing || workflow.stale || needsReload || exposureEditing;
  async function reload() {
    if (!onReload) { if (!draft?.dirty) workflow.refresh(); return; }
    setPreparing(true); setLocalError(null);
    try { await onReload(); setConflictedDraft(null); workflow.refresh(); } catch (error) { setLocalError(error); } finally { setPreparing(false); }
  }
  return <section className="content-workflow" aria-label={label} data-workflow-kind={target.kind} data-workflow-key={workflowKey(target)}>
    <div className="workflow-status"><strong>{label}</strong>{item && <><ExposureChip exposure={item.ai_exposure} /><span className="workflow-state">{workflowStateLabel(item.state)}{item.version_no != null && <> · {text.version} {item.version_no}</>}</span></>}</div>
    {item && <InternalExposureNotice exposure={item.ai_exposure} href={item.exposure_href} editor={item.exposure_editor} disabled={locked || Boolean(draft?.dirty)} onEditingChange={setExposureEditing} onChanged={async () => { await onReload?.(); workflow.refresh(); }} />}
    <ErrorSummary message={workflow.error || localError ? workflowFailure(workflow.error || localError) : ""} />
    {Boolean(workflow.error || localError) && draft?.dirty && <p role="status">{text.draft_preserved}</p>}
    {needsReload && !workflow.error && <p role="status">{text.stale_item} · {text.draft_preserved}</p>}
    {draft?.dirty && item && !sourceMatches && !needsReload && <p role="status">{text.stale_item} · {text.draft_preserved}</p>}
    {workflow.loading && <p role="status">{text.loading}</p>}
    {item?.needs_reapproval && <p role="status">{text.needs_reapproval}</p>}
    {item?.self_approval && <p>{text.self_approval} · {item.decision_reason}</p>}
    {item?.approved_by && <p><ActorName id={item.approved_by} /> · {dateTime(item.approved_at)}</p>}
    {item?.needs_reapproval && item.staged_evidence && <details><summary>{text.before} / {text.after}</summary><div className="publication-comparison"><div><strong>{text.before}</strong><p>{publicationValue(item.staged_evidence.approved)}</p></div><div><strong>{text.after}</strong><p>{publicationValue(item.staged_evidence.current)}</p></div></div></details>}
    {target.kind === "promotion" && <p>{text.normal_review_required}</p>}
    <div className="workflow-actions">{actions.map(action => <button type="button" className={action === "submit" || action === "save_approve" ? "button primary" : "button secondary"} key={action}
      disabled={locked || action === "submit" && submitDisabled || action === "save_approve" && (!draft?.valid || !sourceMatches || revision === undefined) || action !== "save_approve" && Boolean(draft?.dirty)}
      onClick={() => action === "submit" ? void perform(action) : (setChoice(action), setReason(""), setLocalError(null))}>{text[action]}</button>)}
      <button type="button" className="button secondary" disabled={workflow.pending || preparing || disabled || Boolean(draft?.dirty && !onReload)} onClick={() => void reload()}>{text.refresh}</button>
    </div>
    {choice && item && <DetailDialog dialogId={id} title={`${text[choice]} · ${label}`} onClose={() => { if (!workflow.pending && !preparing) setChoice(null); }}>
      <form className="workflow-form" onSubmit={event => { event.preventDefault(); void perform(choice); }}>
        <ErrorSummary message={workflow.error || localError ? workflowFailure(workflow.error || localError) : ""} />
        <InternalExposureNotice exposure={item.ai_exposure} href={item.exposure_href} editor={item.exposure_editor} disabled={locked || Boolean(draft?.dirty)} onEditingChange={setExposureEditing} onChanged={async () => { setChoice(null); await onReload?.(); workflow.refresh(); }} />
        {choice === "approve" && workflowRequiresReason(item, choice) || choice === "save_approve" ? <p>{text.own_approval_reason}</p> : null}
        <label className="workflow-reason" htmlFor={`${id}-reason`}>{text.reason}<textarea id={`${id}-reason`} value={reason} rows={3} maxLength={2000} required={workflowRequiresReason(item, choice)} disabled={workflow.pending} onChange={event => setReason(event.target.value)} /></label>
        {workflow.stale && <p role="status">{text.draft_preserved}</p>}
        <div className="workflow-actions"><button type="button" className="button secondary" disabled={workflow.pending || preparing} onClick={() => setChoice(null)}>{text.cancel}</button><button className="button primary" disabled={locked || workflowRequiresReason(item, choice) && !reason.trim() || choice !== "save_approve" && Boolean(draft?.dirty) || choice === "save_approve" && (!draft?.valid || !sourceMatches)}>{text[choice]}</button></div>
      </form>
    </DetailDialog>}
  </section>;
}

export function workflowStateLabel(state: string) {
  if (state.toUpperCase() === "WITHDRAWN") return text.withdrawn;
  if (state.toUpperCase() === "ROLLED_BACK") return text.rolled_back;
  if (state.toUpperCase() === "PARTIAL") return text.partial_publication;
  return text[state.toUpperCase() as keyof typeof text] ?? text.not_approved_or_available;
}
