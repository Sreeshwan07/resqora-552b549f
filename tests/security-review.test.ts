import { describe, expect, it } from "vitest";
import { safeInternalPath } from "@/lib/safe-path";
import { safeTrackingUrl } from "@/lib/emergency-email.server";
import { checkPaidEndpoint, GuardError, type GuardDeps } from "@/lib/paid-guard.server";
import { ANON_HEADER, RATE_LIMIT_CONFIG } from "@/lib/rate-limit-config";

describe("after-sign-in destination", () => {
  it("keeps paths inside the app", () => {
    expect(safeInternalPath("/dashboard")).toBe("/dashboard");
    expect(safeInternalPath("/journey?tab=history")).toBe("/journey?tab=history");
  });
  it("rejects anything that leaves the app", () => {
    for (const bad of [
      "//evil.example",
      "/\\evil.example",
      "https://evil.example",
      "javascript:alert(1)",
      "evil.example",
      "/ok\nSet-Cookie:x",
      "",
      null,
      undefined,
    ]) {
      expect(safeInternalPath(bad)).toBeNull();
    }
  });
});

describe("push notification link", () => {
  const id = "11111111-2222-3333-4444-555555555555";
  const origin = "https://app.example";
  it("accepts only this emergency's guardian page on this app", () => {
    expect(safeTrackingUrl(`${origin}/guardian/${id}/tok`, id, origin)).toBe(
      `${origin}/guardian/${id}/tok`,
    );
    expect(safeTrackingUrl("https://evil.example/guardian/" + id + "/tok", id, origin)).toBeNull();
    expect(safeTrackingUrl(`${origin}/guardian/other/tok`, id, origin)).toBeNull();
    expect(safeTrackingUrl("javascript:alert(1)", id, origin)).toBeNull();
  });
});

describe("medical assistant quota", () => {
  const deps = (): GuardDeps => {
    const counts = new Map<string, number>();
    return {
      verifyUser: async (t) => (t === "valid.user.jwt" ? "user-a" : null),
      verifyAnon: async (t) => (t === "anon" ? "anon-session-id-0000000000" : null),
      consume: async (id, ep, _w, max) => {
        const n = (counts.get(`${id}|${ep}`) ?? 0) + 1;
        counts.set(`${id}|${ep}`, n);
        return { allowed: n <= max, retryAfter: 30 };
      },
    };
  };
  const req = (h: Record<string, string>) =>
    new Request("http://x/", { method: "POST", headers: h });
  const status = async (p: Promise<unknown>) => {
    try {
      await p;
      return 200;
    } catch (e) {
      return e instanceof GuardError ? e.status : 500;
    }
  };

  it("refuses signed-out callers, even with an anonymous session", async () => {
    expect(
      await status(checkPaidEndpoint(req({ [ANON_HEADER]: "anon" }), "askMedAi", deps())),
    ).toBe(401);
  });
  it("stops a signed-in user at the per-minute cap", async () => {
    const d = deps();
    const r = () => req({ authorization: "Bearer valid.user.jwt" });
    for (let i = 0; i < RATE_LIMIT_CONFIG.askMedAi.authenticated; i++) {
      expect(await status(checkPaidEndpoint(r(), "askMedAi", d))).toBe(200);
    }
    expect(await status(checkPaidEndpoint(r(), "askMedAi", d))).toBe(429);
  });
});

describe("AI action plan", () => {
  it("is for signed-in users only", async () => {
    expect(RATE_LIMIT_CONFIG.generateActionPlan.anonymous).toBeNull();
    const deps: GuardDeps = {
      verifyUser: async () => "user-1",
      verifyAnon: async () => "anon-1",
      consume: async () => ({ allowed: true, retryAfter: 0 }),
    };
    await expect(
      checkPaidEndpoint(
        new Request("http://x/", { method: "POST", headers: { [ANON_HEADER]: "anon" } }),
        "generateActionPlan",
        deps,
      ),
    ).rejects.toMatchObject({ status: 401 });
  });
});
