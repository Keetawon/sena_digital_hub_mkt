// Pure project-title helpers. Every project heading, row and member pill leads
// with "(รหัสโครงการ) ชื่อโครงการ" so the REM code is the first thing staff scan.
export type ProjectTitleParts = { code: string; name: string; prefixed: boolean };

export function projectTitleParts(code: string | null | undefined, name: string | null | undefined): ProjectTitleParts {
  const trimmedCode = (code ?? "").trim();
  const trimmedName = (name ?? "").trim();
  if (!trimmedCode) return { code: "", name: trimmedName, prefixed: false };
  // A name that already equals or starts with its code is never prefixed twice.
  if (trimmedName === trimmedCode) return { code: trimmedCode, name: "", prefixed: true };
  if (trimmedName.startsWith(`(${trimmedCode})`)) return { code: trimmedCode, name: trimmedName, prefixed: false };
  return { code: trimmedCode, name: trimmedName, prefixed: true };
}

export function formatProjectTitle(code: string | null | undefined, name: string | null | undefined): string {
  const parts = projectTitleParts(code, name);
  if (!parts.prefixed) return parts.name;
  return parts.name ? `(${parts.code}) ${parts.name}` : `(${parts.code})`;
}
