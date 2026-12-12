import { supabase } from "@/integrations/supabase/client";
import { safeInternalPath } from "@/lib/safe-path";

const REMEMBER_KEY = "resqora.remember-me";
const SESSION_KEY = "resqora.session-active";
const DEST_KEY = "resqora.post-auth-destination";

export function setRememberMe(remember: boolean) {
  if (typeof window === "undefined") return;
  localStorage.setItem(REMEMBER_KEY, remember ? "1" : "0");
  sessionStorage.setItem(SESSION_KEY, "1");
}

export function shouldForceSignOut() {
  if (typeof window === "undefined") return false;
  const remembered = localStorage.getItem(REMEMBER_KEY) !== "0";
  const sameSession = sessionStorage.getItem(SESSION_KEY) === "1";
  return !remembered && !sameSession;
}

export function markSessionActive() {
  if (typeof window !== "undefined") sessionStorage.setItem(SESSION_KEY, "1");
}

export function storeDestination(path: string | undefined) {
  if (typeof window === "undefined") return;
  const safe = safeInternalPath(path);
  if (safe) sessionStorage.setItem(DEST_KEY, safe);
  else sessionStorage.removeItem(DEST_KEY);
}

export function takeDestination(): string | null {
  if (typeof window === "undefined") return null;
  const value = sessionStorage.getItem(DEST_KEY);
  sessionStorage.removeItem(DEST_KEY);
  return safeInternalPath(value);
}

/** Sends the user to onboarding until their safety profile is complete. */
export async function resolveDestination(userId: string, preferred?: string | null) {
  const { data } = await supabase
    .from("profiles")
    .select("onboarding_completed")
    .eq("id", userId)
    .maybeSingle();
  if (!data?.onboarding_completed) return "/onboarding";
  return preferred && preferred.startsWith("/") && preferred !== "/auth" ? preferred : "/dashboard";
}
