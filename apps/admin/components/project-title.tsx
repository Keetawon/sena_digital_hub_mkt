import { projectTitleParts } from "@/lib/project-display";
import "./project-title.css";

// Inline title: <span class="project-code-prefix">(CODE)</span> NAME. The single
// space keeps the accessible name, copy-paste and text assertions at "(CODE) NAME".
export function ProjectTitle({ code, name }: { code?: string | null; name?: string | null }) {
  const parts = projectTitleParts(code, name);
  if (!parts.code || !parts.prefixed) return <>{parts.name}</>;
  return <><span className="project-code-prefix">({parts.code})</span>{parts.name ? " " : ""}{parts.name}</>;
}
