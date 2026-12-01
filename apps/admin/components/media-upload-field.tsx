"use client";

import { useEffect, useId, useRef, useState, type ReactNode } from "react";
import { uploadFileError, uploadFileLimit, type UploadContext, type UploadFileContext } from "../lib/upload-context";
import { uploadText } from "../lib/upload-text";
import { AssetImage } from "./private-assets";
import { RightsBadge, RightsDialog, type Asset } from "./project-assets";
import { request } from "./hub-request";
import "./media-upload-field.css";

export const rasterUploadTypes = ["image/png", "image/jpeg", "image/webp"] as const;
export const imageAndPdfUploadTypes = [...rasterUploadTypes, "application/pdf"] as const;

export function appendMediaFiles(current: readonly File[], incoming: readonly File[]): File[] {
  const fileKey = (file: File) => JSON.stringify([file.name, file.size, file.lastModified]);
  const distinct = new Map<string, File>();
  for (const file of [...current, ...incoming]) {
    if (distinct.size >= 20) break;
    const key = fileKey(file);
    if (!distinct.has(key)) distinct.set(key, file);
  }
  return [...distinct.values()];
}

export type MediaUploadAsset = Pick<Asset, "id" | "original_filename" | "mime_type" | "public_url">
  & Partial<Pick<Asset, "rights_status" | "effective_from" | "effective_to">>
  & { alt?: string };

type Library<T extends MediaUploadAsset> = {
  load: () => Promise<readonly T[]>;
  choose: (asset: T) => void | Promise<void>;
  details?: (asset: T) => ReactNode;
  searchLabel?: string;
};

type Props<T extends MediaUploadAsset> = {
  mode: "single" | "multiple";
  label: string;
  inputLabel?: string;
  inputId?: string;
  context: UploadFileContext;
  accept?: readonly string[];
  hint?: ReactNode;
  disabled?: boolean;
  readOnly?: boolean;
  busy?: boolean;
  waiting?: boolean;
  error?: string;
  result?: ReactNode;
  files?: readonly File[];
  assets?: readonly MediaUploadAsset[];
  onFiles?: (files: File[]) => void | Promise<void>;
  onRemoveFile?: (index: number) => void;
  onRemoveAsset?: (index: number) => void | Promise<void>;
  library?: Library<T>;
  batchDrop?: (files: File[]) => void | Promise<void>;
  actions?: ReactNode;
};

const formats: Record<string, string> = {
  "image/png": "PNG", "image/jpeg": "JPEG", "image/webp": "WebP",
  "image/svg+xml": "SVG", "application/pdf": "PDF",
};
const libraryPageSize = 24;

export function LocalMediaPreview({ file, className }: { file: File; className?: string }) {
  const [preview, setPreview] = useState<{ file: File; url: string }>();
  useEffect(() => {
    if (!rasterUploadTypes.some(mime => mime === file.type)) return;
    const url = URL.createObjectURL(file);
    setPreview({ file, url });
    return () => URL.revokeObjectURL(url);
  }, [file]);
  return preview?.file === file
    ? <img className={className} src={preview.url} alt={file.name} decoding="async" />
    : <span>{formats[file.type] ?? "ไฟล์"}</span>;
}

function AssetThumbnail({ asset, thumbnail }: { asset: MediaUploadAsset; thumbnail?: boolean }) {
  const [fallback, setFallback] = useState(false);
  const [failed, setFailed] = useState(false);
  if (!asset.mime_type.startsWith("image/") || failed) {
    return <span>{failed ? "โหลดภาพไม่ได้" : formats[asset.mime_type] ?? "ไฟล์"}</span>;
  }
  return <AssetImage key={String(fallback)} asset={asset} alt={asset.alt || asset.original_filename}
    width={320} height={180} thumbnail={thumbnail && !fallback && !asset.public_url?.startsWith("/demo-assets/")}
    onError={() => { if (thumbnail && !fallback) setFallback(true); else setFailed(true); }} />;
}

function MediaRights({ asset }: { asset: MediaUploadAsset }) {
  return asset.rights_status ? <RightsBadge status={asset.rights_status} from={asset.effective_from} to={asset.effective_to} /> : null;
}

export function MediaRightsReview({ assetId, context, disabled, onChanged, onEditingChange }: {
  assetId: string; context: UploadContext; disabled?: boolean; onChanged: (asset: Asset) => void | Promise<void>;
  onEditingChange?: (editing: boolean) => void;
}) {
  const [asset, setAsset] = useState<Asset>();
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const open = Boolean(asset);
  const notify = useRef(onEditingChange);
  notify.current = onEditingChange;
  useEffect(() => {
    notify.current?.(loading || open);
    return () => notify.current?.(false);
  }, [loading, open]);
  async function openReview() {
    setLoading(true); setError("");
    try { setAsset(await request<Asset>(`v1/admin/assets/${assetId}`)); }
    catch (err) { setError(err instanceof Error ? err.message : "โหลดข้อมูลสิทธิ์ไฟล์ไม่สำเร็จ"); }
    finally { setLoading(false); }
  }
  return <div className="media-upload-actions">
    <button type="button" className="button secondary" disabled={disabled || loading} onClick={() => void openReview()}>ตรวจสอบสิทธิ์ไฟล์</button>
    {loading && <p role="status">กำลังโหลดข้อมูลสิทธิ์…</p>}
    {error && <p className="notice error" role="alert">{error}</p>}
    {asset && <RightsDialog asset={asset} uploadContext={context} onCancel={() => setAsset(undefined)}
      onReload={async () => setAsset(await request<Asset>(`v1/admin/assets/${assetId}`))}
      onSaved={async updated => { await onChanged(updated); setAsset(undefined); }} />}
  </div>;
}

function MediaLibrary<T extends MediaUploadAsset>({ library, label, onClose }: {
  library: Library<T>; label: string; onClose: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  const searchRef = useRef<HTMLInputElement>(null);
  const id = useId();
  const [search, setSearch] = useState("");
  const [visibleCount, setVisibleCount] = useState(libraryPageSize);
  const [items, setItems] = useState<readonly T[]>();
  const [error, setError] = useState("");
  const [loading, setLoading] = useState(true);
  const [choosing, setChoosing] = useState(false);
  const loader = useRef(library.load);
  async function load(isActive = () => true) {
    setLoading(true); setError("");
    try { const value = await loader.current(); if (isActive()) setItems(value); }
    catch (err) { if (isActive()) setError(err instanceof Error ? err.message : "โหลดคลังสื่อไม่สำเร็จ"); }
    finally { if (isActive()) setLoading(false); }
  }
  useEffect(() => {
    const element = dialog.current;
    const opener = document.activeElement;
    element?.showModal();
    searchRef.current?.focus();
    let active = true;
    void load(() => active);
    return () => {
      active = false;
      element?.close();
      if (opener instanceof HTMLElement && opener.isConnected) opener.focus();
    };
  }, []);
  async function choose(asset: T) {
    setChoosing(true); setError("");
    try { await library.choose(asset); onClose(); }
    catch (err) { setError(err instanceof Error ? err.message : "เลือกไฟล์ไม่สำเร็จ"); }
    finally { setChoosing(false); }
  }
  const query = search.trim().toLocaleLowerCase("th");
  const filtered = items?.filter(asset => [asset.original_filename, asset.alt].some(value => value?.toLocaleLowerCase("th").includes(query)));
  return <dialog ref={dialog} className="action-dialog media-upload-library" aria-labelledby={`${id}-title`}
    onCancel={event => { event.preventDefault(); event.stopPropagation(); if (!choosing) onClose(); }}>
    <header className="media-upload-actions">
      <h2 id={`${id}-title`}>เลือกจากคลัง · {label}</h2>
      <button type="button" className="button secondary" disabled={choosing} onClick={onClose}>ปิดคลัง</button>
    </header>
    <label className="content-input" htmlFor={`${id}-search`}>{library.searchLabel ?? "ค้นหาชื่อไฟล์ในคลัง"}
      <input ref={searchRef} id={`${id}-search`} type="search" value={search}
        onKeyDown={event => { if (event.key === "Enter") event.preventDefault(); }}
        onChange={event => { setSearch(event.target.value); setVisibleCount(libraryPageSize); }} />
    </label>
    {error && <p className="notice error" role="alert">{error}</p>}
    {loading && <p role="status">กำลังโหลดคลังสื่อ…</p>}
    {choosing && <p role="status">กำลังเลือกไฟล์…</p>}
    {!loading && !items && <button type="button" className="button secondary" onClick={() => void load()}>ลองโหลดคลังอีกครั้ง</button>}
    {filtered?.length === 0 && <p role="status">{query ? "ไม่พบไฟล์ที่ตรงกับคำค้น" : "ยังไม่มีไฟล์ในคลัง"}</p>}
    {Boolean(filtered?.length) && <ul className="media-upload-library-grid">
      {filtered?.slice(0, visibleCount).map(asset => <li key={asset.id}>
        <button type="button" className="media-upload-library-choice" disabled={choosing}
          onClick={() => void choose(asset)}>
          <span className="media-upload-thumbnail"><AssetThumbnail asset={asset} thumbnail /></span>
          <strong>{asset.original_filename}</strong>
          <MediaRights asset={asset} />
        </button>
        {library.details?.(asset)}
      </li>)}
    </ul>}
    {filtered && filtered.length > visibleCount && <button type="button" className="button secondary media-upload-more"
      disabled={choosing} onClick={() => setVisibleCount(count => count + libraryPageSize)}>แสดงไฟล์เพิ่ม</button>}
  </dialog>;
}

export function MediaUploadField<T extends MediaUploadAsset>({
  mode, label, inputLabel, inputId, context, accept = rasterUploadTypes, hint, disabled, readOnly, busy, waiting,
  error, result, files = [], assets = [], onFiles, onRemoveFile, onRemoveAsset, library, batchDrop, actions,
}: Props<T>) {
  const id = useId();
  const input = useRef<HTMLInputElement>(null);
  const dragDepth = useRef(0);
  const [dragging, setDragging] = useState(false);
  const [validation, setValidation] = useState("");
  const [libraryOpen, setLibraryOpen] = useState(false);
  const [acting, setActing] = useState(false);
  const blocked = disabled || busy || acting;
  const populated = files.length > 0 || assets.length > 0;
  const single = mode === "single";
  const formatHints = accept.flatMap(mime => {
    const limit = uploadFileLimit(context, mime);
    return limit ? [`${formats[mime] ?? mime} ไม่เกิน ${limit / (1024 * 1024)} MB`] : [];
  });

  async function act(action: () => void | Promise<void>) {
    setActing(true);
    try { await action(); }
    catch (err) { setValidation(err instanceof Error ? err.message : "ดำเนินการกับไฟล์ไม่สำเร็จ"); }
    finally { setActing(false); }
  }

  function select(incoming: File[]) {
    if (!incoming.length || blocked || !onFiles || readOnly) return;
    setValidation("");
    if (incoming.length > (single && !batchDrop ? 1 : 20)) {
      setValidation(single && !batchDrop ? "เลือกได้ครั้งละ 1 ไฟล์" : uploadText.batch_limit);
      return;
    }
    try {
      for (const file of incoming) {
        const issue = accept.includes(file.type) ? uploadFileError(file, context) : uploadText.unsupported;
        if (issue) { setValidation(`${file.name} · ${issue}`); return; }
      }
    } catch { setValidation(uploadText.context_invalid); return; }
    void act(() => single && batchDrop && incoming.length > 1 ? batchDrop(incoming) : onFiles(incoming));
  }

  return <section className="media-upload-field" aria-label={label}>
    <strong>{label}</strong>
    {!readOnly && <div className={`media-upload-dropzone${dragging ? " is-dragging" : ""}`}
      aria-busy={busy || acting || undefined}
      onClick={event => {
        if (!blocked && onFiles && event.target instanceof Element && !event.target.closest("input, button")) input.current?.click();
      }}
      onDragEnter={event => {
        if (blocked || !onFiles || !event.dataTransfer.types.includes("Files")) return;
        event.preventDefault(); event.stopPropagation(); dragDepth.current++; setDragging(true);
      }}
      onDragOver={event => {
        if (!event.dataTransfer.types.includes("Files")) return;
        event.preventDefault(); event.stopPropagation();
        event.dataTransfer.dropEffect = blocked || !onFiles ? "none" : "copy";
      }}
      onDragLeave={event => { event.stopPropagation(); dragDepth.current = Math.max(0, dragDepth.current - 1); if (!dragDepth.current) setDragging(false); }}
      onDrop={event => { event.preventDefault(); event.stopPropagation(); dragDepth.current = 0; setDragging(false); select(Array.from(event.dataTransfer.files)); }}>
      <input ref={input} id={inputId} hidden type="file" aria-label={inputLabel ?? label} accept={accept.join(",")}
        multiple={!single} disabled={blocked || !onFiles} onChange={event => { select(Array.from(event.target.files ?? [])); event.target.value = ""; }} />
      <button type="button" className="button secondary" aria-describedby={`${id}-hint`}
        onClick={() => input.current?.click()} disabled={blocked || !onFiles}>
        {single && populated ? "เปลี่ยนรูป" : "อัปโหลดใหม่"}
      </button>
      <span className="media-upload-drop-label">หรือลากไฟล์มาวาง</span>
      <p id={`${id}-hint`} className="field-help">{formatHints.join(" · ")}{hint && <> · {hint}</>}</p>
    </div>}
    {populated && <ul className="media-upload-items">
      {files.map((file, index) => <li key={`file-${file.name}-${file.lastModified}-${index}`}>
        <div className="media-upload-thumbnail"><LocalMediaPreview file={file} /></div>
        <strong>{file.name}</strong>
        {onRemoveFile && <button type="button" className="button text-button"
          aria-label={`ลบออก ${file.name}`} disabled={blocked} onClick={() => { setValidation(""); onRemoveFile(index); }}>ลบออก</button>}
      </li>)}
      {assets.map((asset, index) => <li key={`${asset.id}-${index}`}>
        <div className="media-upload-thumbnail"><AssetThumbnail asset={asset} /></div>
        <div className="media-upload-details"><strong>{asset.original_filename}</strong><MediaRights asset={asset} /></div>
        {onRemoveAsset && <button type="button" className="button text-button"
          aria-label={`ลบออก ${asset.original_filename}`} disabled={blocked} onClick={() => { setValidation(""); void act(() => onRemoveAsset(index)); }}>ลบออก</button>}
      </li>)}
    </ul>}
    {(!readOnly && library || actions) && <div className="media-upload-actions">
      {!readOnly && library && <button type="button" className="button secondary" disabled={blocked}
        aria-haspopup="dialog" onClick={() => { setValidation(""); setLibraryOpen(true); }}>เลือกจากคลัง</button>}
      {actions}
    </div>}
    {(busy || acting) && <p className="media-upload-progress" role="status">
      <progress aria-label={waiting ? uploadText.waiting : "กำลังอัปโหลดและตรวจสอบไฟล์"} />
      {waiting ? uploadText.waiting : busy ? "กำลังอัปโหลดและตรวจสอบไฟล์…" : "กำลังดำเนินการกับไฟล์…"}
    </p>}
    {(validation || error) && <p className="notice error" role="alert">{validation || error}</p>}
    {result}
    {library && libraryOpen && <MediaLibrary library={library} label={label} onClose={() => setLibraryOpen(false)} />}
  </section>;
}
