/**
 * Accepts only a path inside this app ("/dashboard"), never another site.
 * "//evil.example" and "/\evil.example" look like paths but browsers treat
 * them as a different host, so they are rejected.
 */
export function safeInternalPath(path: string | null | undefined): string | null {
  if (!path || path.length > 500) return null;
  if (!path.startsWith("/") || path.startsWith("//")) return null;
  if (path.includes("\\")) return null;
  for (let i = 0; i < path.length; i++) if (path.charCodeAt(i) < 32) return null;
  return path;
}
