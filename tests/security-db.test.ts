/**
 * Authorization and concurrency checks against the real database, as a real
 * signed-in user. Skipped unless RESQORA_TEST_SESSION_FILE (a JSON file with
 * access_token) is provided. Only touches rows this file creates (simulation
 * emergencies, no alerts) and removes/closes them afterwards.
 */
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { existsSync, readFileSync } from "node:fs";

const url = process.env["SUPABASE_URL"];
const anonKey = process.env["SUPABASE_PUBLISHABLE_KEY"];
const file = process.env["RESQORA_TEST_SESSION_FILE"];
const token =
  file && existsSync(file) ? (JSON.parse(readFileSync(file, "utf8")).access_token as string) : "";
const run = url && anonKey && token ? describe : describe.skip;
const OTHER = "00000000-0000-4000-8000-000000000001";

run("database authorization and concurrency (signed-in user)", () => {
  let db: SupabaseClient;
  let anon: SupabaseClient;
  let userId = "";
  let emergencyId = "";
  let blocked = false;
  const opts = { auth: { persistSession: false, autoRefreshToken: false } };

  beforeAll(async () => {
    db = createClient(url!, anonKey!, {
      ...opts,
      global: { headers: { Authorization: `Bearer ${token}` } },
    });
    anon = createClient(url!, anonKey!, opts);
    userId = (await db.auth.getUser(token)).data.user?.id ?? "";
    const live = await db
      .from("emergencies")
      .select("id")
      .eq("user_id", userId)
      .not("status", "in", "(resolved,cancelled)")
      .limit(1);
    blocked = !userId || (live.data ?? []).length > 0;
  });
  afterAll(async () => {
    if (emergencyId)
      await db.rpc("transition_emergency", {
        _emergency_id: emergencyId,
        _to_phase: "cancelled",
        _note: "Automated test cleanup",
        _request_id: `test-cancel:${emergencyId}`,
      });
  });

  it("20 simultaneous SOS requests with one retry key create exactly one emergency", async () => {
    if (blocked) return;
    const idem = `test:${crypto.randomUUID()}`;
    await Promise.all(
      Array.from({ length: 20 }, () =>
        db.from("emergencies").insert({
          user_id: userId,
          type: "sos",
          severity: "high",
          status: "active",
          is_simulation: true,
          idempotency_key: idem,
          notes: "Automated test (simulation — no alerts sent)",
        }),
      ),
    );
    const rows = await db.from("emergencies").select("id").eq("idempotency_key", idem);
    expect(rows.data).toHaveLength(1);
    emergencyId = rows.data![0]!.id;
  });

  it("a second live emergency for the same account is refused", async () => {
    if (!emergencyId) return;
    const r = await db.from("emergencies").insert({
      user_id: userId,
      type: "sos",
      severity: "high",
      status: "active",
      is_simulation: true,
      idempotency_key: `test:${crypto.randomUUID()}`,
    });
    expect(r.error?.code).toBe("23505");
  });

  it("cannot create an emergency, contact or notification for another user id", async () => {
    const e = await db.from("emergencies").insert({
      user_id: OTHER,
      type: "sos",
      severity: "high",
      status: "active",
      is_simulation: true,
    });
    const c = await db
      .from("emergency_contacts")
      .insert({ user_id: OTHER, name: "Test Person", phone: "9876543210", relationship: "Friend" });
    const n = await db
      .from("notifications")
      .insert({ user_id: OTHER, category: "system", title: "x", body: "x" });
    expect(e.error).not.toBeNull();
    expect(c.error).not.toBeNull();
    expect(n.error).not.toBeNull();
  });

  it("only sees its own rows when reading without a filter (no IDOR; skipped for admins)", async () => {
    if ((await db.rpc("has_role", { _user_id: userId, _role: "admin" })).data === true) return;
    for (const table of [
      "emergencies",
      "emergency_contacts",
      "medical_profiles",
      "emergency_alert_deliveries",
    ] as const) {
      const r = await db.from(table).select("user_id").limit(200);
      expect(r.error, table).toBeNull();
      expect(
        (r.data ?? []).every((x) => (x as { user_id: string }).user_id === userId),
        table,
      ).toBe(true);
    }
  });

  it("signed-out visitors can read no private tables", async () => {
    for (const table of [
      "emergencies",
      "emergency_contacts",
      "medical_profiles",
      "profiles",
      "emergency_alert_deliveries",
      "user_roles",
    ] as const) {
      const r = await anon.from(table).select("*").limit(1);
      expect(r.data ?? [], table).toHaveLength(0);
    }
  });

  it("the browser cannot write the lifecycle status directly or reopen a session", async () => {
    if (!emergencyId) return;
    await db
      .from("emergencies")
      .update({ status: "resolved", phase: "resolved" })
      .eq("id", emergencyId);
    const r = await db.from("emergencies").select("status").eq("id", emergencyId).single();
    expect(r.data?.status).not.toBe("resolved");
  });

  it("the browser cannot create email rows or mark any alert delivered", async () => {
    if (!emergencyId) return;
    const base = {
      user_id: userId,
      emergency_id: emergencyId,
      contact_name: "Automated test",
      kind: "alert",
    };
    const email = await db
      .from("emergency_alert_deliveries")
      .insert({ ...base, channel: "email", status: "sent" });
    expect(email.error?.code).toBe("42501");
    const fake = await db
      .from("emergency_alert_deliveries")
      .insert({ ...base, channel: "sms", status: "delivered" });
    expect(fake.error?.code).toBe("42501");
    const row = await db
      .from("emergency_alert_deliveries")
      .insert({ ...base, channel: "whatsapp", status: "pending" })
      .select("id")
      .single();
    expect(row.error).toBeNull();
    const up = await db
      .from("emergency_alert_deliveries")
      .update({ status: "delivered" })
      .eq("id", row.data!.id);
    expect(up.error?.code).toBe("42501");
    await db.from("emergency_alert_deliveries").delete().eq("id", row.data!.id);
  });

  it("server-only functions are not callable from the browser", async () => {
    const a = await db.rpc("consume_rate_limit", {
      _identifier: "test:x",
      _endpoint: "vitest",
      _window_seconds: 60,
      _max: 1,
    });
    const b = await db.rpc("sms_ingest", {
      _provider: "twilio",
      _message_id: "SM" + "0".repeat(32),
      _from: "+910000000000",
      _body: "STATUS",
      _payload_hash: "x",
    });
    expect(a.error).not.toBeNull();
    expect(b.error).not.toBeNull();
  });

  it("an admin-only action is refused for a non-admin (skipped for admins)", async () => {
    const admin = await db.rpc("has_role", { _user_id: userId, _role: "admin" });
    if (admin.data === true) return;
    const r = await db.from("user_roles").insert({ user_id: userId, role: "admin" });
    expect(r.error).not.toBeNull();
  });

  it("30 simultaneous close requests record exactly one closure", async () => {
    if (!emergencyId) return;
    const id = emergencyId;
    await Promise.all(
      Array.from({ length: 30 }, () =>
        db.rpc("transition_emergency", {
          _emergency_id: id,
          _to_phase: "cancelled",
          _note: "Automated test cleanup",
          _request_id: `test-cancel:${id}`,
        }),
      ),
    );
    const t = await db
      .from("emergency_transitions")
      .select("id")
      .eq("emergency_id", id)
      .eq("new_phase", "cancelled");
    expect(t.data).toHaveLength(1);
    const again = await db.rpc("transition_emergency", {
      _emergency_id: id,
      _to_phase: "activated",
      _note: "reopen attempt",
      _request_id: `test-reopen:${id}`,
    });
    const s = await db.from("emergencies").select("status").eq("id", id).single();
    expect(s.data?.status).toBe("cancelled");
    expect(again.error !== null || JSON.stringify(again.data).includes("false")).toBe(true);
  });
});
