/**
 * Server-only email transport (Resend, called directly — no gateway).
 *
 * Credentials are read from process.env inside each call and never leave the
 * server. A successful send means "accepted by the provider" only; DELIVERED is
 * recorded exclusively by the verified webhook (/api/public/resend-webhook).
 */
import { createHmac, timingSafeEqual } from "crypto";

export type ProviderResult =
  | { ok: true; providerMessageId: string }
  | { ok: false; category: "not_configured" | "provider_error"; error: string };

export const EMAIL_NOT_CONFIGURED = "Email service is not configured.";
const RESEND_URL = "https://api.resend.com/emails";
const SENDER_RE =
  /^(?:[^<>@]{1,80}<\s*[^\s@<>]+@[^\s@<>]+\.[^\s@<>]{2,}\s*>|[^\s@<>]+@[^\s@<>]+\.[^\s@<>]{2,})$/;

const env = (name: string) => process.env[name]?.trim() ?? "";

/** Names (never values) of the settings still needed before email can send. */
export function missingEmailConfig(): string[] {
  const missing: string[] = [];
  if (!env("RESEND_API_KEY")) missing.push("RESEND_API_KEY");
  if (!SENDER_RE.test(env("EMERGENCY_FROM_EMAIL"))) missing.push("EMERGENCY_FROM_EMAIL");
  return missing;
}

export function isEmailProviderConfigured() {
  return missingEmailConfig().length === 0;
}

export async function sendProviderEmail(msg: {
  to: string;
  subject: string;
  html: string;
  text: string;
  idempotencyKey: string;
}): Promise<ProviderResult> {
  if (!isEmailProviderConfigured()) {
    return { ok: false, category: "not_configured", error: EMAIL_NOT_CONFIGURED };
  }
  try {
    const res = await fetch(RESEND_URL, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env("RESEND_API_KEY")}`,
        "Content-Type": "application/json",
        // Resend de-duplicates on this key, so a retry never sends twice.
        "Idempotency-Key": `resqora-${msg.idempotencyKey}`.slice(0, 256),
      },
      body: JSON.stringify({
        from: env("EMERGENCY_FROM_EMAIL"),
        to: [msg.to],
        subject: msg.subject.slice(0, 200),
        html: msg.html,
        text: msg.text,
      }),
      signal: AbortSignal.timeout(15_000),
    });
    const payload = (await res.json().catch(() => ({}))) as { id?: unknown; name?: unknown };
    if (!res.ok || typeof payload.id !== "string" || !payload.id) {
      // Provider detail stays in the server log; the caller gets a safe category.
      console.error(
        `[email] Resend rejected the request [${res.status}] ${String(payload.name ?? "").slice(0, 60)}`,
      );
      const reason =
        res.status === 401 || res.status === 403
          ? "Email provider rejected the credentials or sender domain."
          : res.status === 429
            ? "Email provider rate limit reached."
            : res.status === 422
              ? "Email provider rejected the message."
              : "Email provider error.";
      return { ok: false, category: "provider_error", error: reason };
    }
    return { ok: true, providerMessageId: payload.id };
  } catch (e) {
    const timeout = e instanceof Error && e.name === "TimeoutError";
    return {
      ok: false,
      category: "provider_error",
      error: timeout ? "Email provider timed out." : "Email provider could not be reached.",
    };
  }
}

/**
 * Verifies a Resend (Svix) webhook: HMAC-SHA256 over "<id>.<timestamp>.<raw body>"
 * with the base64 secret after "whsec_", constant-time compare, 5-minute window.
 */
export function verifyResendWebhook(input: {
  raw: string;
  id: string | null;
  timestamp: string | null;
  signature: string | null;
  secret: string;
  now?: number;
}) {
  const { raw, id, timestamp, signature, secret } = input;
  if (!id || !timestamp || !signature || !secret) return false;
  if (!/^\d{9,11}$/.test(timestamp)) return false;
  const now = input.now ?? Date.now();
  if (Math.abs(now - Number(timestamp) * 1000) > 5 * 60_000) return false;
  let key: Buffer;
  try {
    key = Buffer.from(secret.replace(/^whsec_/, ""), "base64");
  } catch {
    return false;
  }
  if (key.length === 0) return false;
  const expected = createHmac("sha256", key).update(`${id}.${timestamp}.${raw}`).digest();
  return signature.split(" ").some((part) => {
    const [version, value] = part.split(",");
    if (version !== "v1" || !value) return false;
    const got = Buffer.from(value, "base64");
    return got.length === expected.length && timingSafeEqual(got, expected);
  });
}

/** Maps a Resend event type to RESQORA's truthful delivery states. */
export function mapResendEvent(type: string): "delivered" | "failed" | null {
  if (type === "email.delivered") return "delivered";
  if (type === "email.bounced" || type === "email.failed" || type === "email.suppressed")
    return "failed";
  return null;
}
