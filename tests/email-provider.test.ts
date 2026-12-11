import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { createHmac } from "crypto";
import {
  isEmailProviderConfigured,
  mapResendEvent,
  missingEmailConfig,
  sendProviderEmail,
  verifyResendWebhook,
} from "@/lib/email-provider.server";

const MSG = {
  to: "a@example.com",
  subject: "s",
  html: "<p>h</p>",
  text: "h",
  idempotencyKey: "row-1",
};
const KEYS = ["RESEND_API_KEY", "EMERGENCY_FROM_EMAIL"] as const;

describe("Resend email provider", () => {
  const saved: Record<string, string | undefined> = {};
  beforeEach(() => {
    for (const k of KEYS) saved[k] = process.env[k];
    process.env["RESEND_API_KEY"] = "test-key-not-real";
    process.env["EMERGENCY_FROM_EMAIL"] = "RESQORA <alerts@example.com>";
  });
  afterEach(() => {
    for (const k of KEYS) {
      if (saved[k] === undefined) delete process.env[k];
      else process.env[k] = saved[k];
    }
    vi.unstubAllGlobals();
  });

  it("reports not configured and never calls the provider without credentials", async () => {
    delete process.env["RESEND_API_KEY"];
    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);
    expect(isEmailProviderConfigured()).toBe(false);
    expect(missingEmailConfig()).toEqual(["RESEND_API_KEY"]);
    const r = await sendProviderEmail(MSG);
    expect(r).toMatchObject({ ok: false, category: "not_configured" });
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it("rejects a sender that is not an email address", () => {
    process.env["EMERGENCY_FROM_EMAIL"] = "not-an-email";
    expect(missingEmailConfig()).toEqual(["EMERGENCY_FROM_EMAIL"]);
  });

  it("returns the provider message id and sends an idempotency key", async () => {
    const fetchMock = vi.fn(async () => Response.json({ id: "re_123" }));
    vi.stubGlobal("fetch", fetchMock);
    const r = await sendProviderEmail(MSG);
    expect(r).toEqual({ ok: true, providerMessageId: "re_123" });
    const init = (fetchMock.mock.calls[0] as unknown as [string, RequestInit])[1];
    expect((init.headers as Record<string, string>)["Idempotency-Key"]).toBe("resqora-row-1");
  });

  it("maps provider errors to safe messages without leaking the body", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () =>
        Response.json({ name: "validation_error", message: "SECRET DETAIL" }, { status: 403 }),
      ),
    );
    const r = await sendProviderEmail(MSG);
    expect(r.ok).toBe(false);
    if (!r.ok) {
      expect(r.category).toBe("provider_error");
      expect(r.error).not.toContain("SECRET");
    }
  });

  it("treats a 200 without an id as a failure, not a send", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => Response.json({})),
    );
    expect((await sendProviderEmail(MSG)).ok).toBe(false);
  });

  it("reports a timeout as a failure", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        throw Object.assign(new Error("t"), { name: "TimeoutError" });
      }),
    );
    const r = await sendProviderEmail(MSG);
    expect(r).toMatchObject({ ok: false, error: "Email provider timed out." });
  });
});

describe("Resend webhook verification", () => {
  const key = Buffer.from("resqora-test-signing-key");
  const secret = `whsec_${key.toString("base64")}`;
  const now = 1_800_000_000_000;
  const ts = String(now / 1000);
  const raw = JSON.stringify({ type: "email.delivered", data: { email_id: "re_123" } });
  const sig = `v1,${createHmac("sha256", key).update(`msg_1.${ts}.${raw}`).digest("base64")}`;
  const base = { raw, id: "msg_1", timestamp: ts, signature: sig, secret, now };

  it("accepts a correctly signed event", () => {
    expect(verifyResendWebhook(base)).toBe(true);
  });
  it("rejects a tampered body, a wrong secret and a missing signature", () => {
    expect(verifyResendWebhook({ ...base, raw: raw.replace("re_123", "re_999") })).toBe(false);
    expect(verifyResendWebhook({ ...base, secret: "whsec_d3Jvbmc=" })).toBe(false);
    expect(verifyResendWebhook({ ...base, signature: null })).toBe(false);
  });
  it("rejects a replay outside the 5-minute window", () => {
    expect(verifyResendWebhook({ ...base, now: now + 6 * 60_000 })).toBe(false);
  });
  it("only a delivered event maps to delivered", () => {
    expect(mapResendEvent("email.delivered")).toBe("delivered");
    expect(mapResendEvent("email.sent")).toBeNull();
    expect(mapResendEvent("email.opened")).toBeNull();
    expect(mapResendEvent("email.bounced")).toBe("failed");
  });
});
