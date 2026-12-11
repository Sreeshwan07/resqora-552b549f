/**
 * RESQORA repeatable load test — real API + database, no mocks.
 *
 *   LOAD_TEST_ACCESS_TOKEN=<signed-in user's access token> bun scripts/load-test.ts
 *   LOAD_LEVELS=10,50,100,250 bun scripts/load-test.ts      (default 10,50,100)
 *
 * Safety: every emergency it creates is flagged is_simulation (no volunteer
 * matching, no alerts) and is cancelled afterwards; notifications it inserts are
 * deleted by the ids it got back. It refuses to run while the account has a live
 * emergency. All virtual users share ONE account, so this measures concurrent
 * request handling, not per-account isolation across many real users.
 * Prefer a non-production backend; never raise the levels against production.
 */
import { createClient } from "@supabase/supabase-js";
import { readFileSync, writeFileSync } from "node:fs";

const url = process.env["SUPABASE_URL"] ?? process.env["VITE_SUPABASE_URL"];
const anon =
  process.env["SUPABASE_PUBLISHABLE_KEY"] ?? process.env["VITE_SUPABASE_PUBLISHABLE_KEY"];
let token = process.env["LOAD_TEST_ACCESS_TOKEN"];
const sessionFile = process.env["LOAD_TEST_SESSION_FILE"];
if (!token && sessionFile) token = JSON.parse(readFileSync(sessionFile, "utf8")).access_token;
if (!url || !anon || !token) {
  console.error("Missing SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY or LOAD_TEST_ACCESS_TOKEN.");
  process.exit(2);
}
const levels = (process.env["LOAD_LEVELS"] ?? "10,50,100").split(",").map(Number).filter(Boolean);
const TIMEOUT_MS = 15_000;

const db = createClient(url, anon, {
  auth: { persistSession: false, autoRefreshToken: false },
  global: { headers: { Authorization: `Bearer ${token}` } },
});

type Sample = { ms: number; ok: boolean; timeout: boolean; tag?: string };
type Row = {
  users: number;
  scenario: string;
  requests: number;
  rps: number;
  avg: number;
  p50: number;
  p95: number;
  p99: number;
  errorRate: number;
  timeoutRate: number;
  duplicates: number | null;
  note?: string;
};

async function timed(
  fn: () => PromiseLike<{ error: unknown } | Response>,
  okTag?: (e: unknown) => string | null,
): Promise<Sample> {
  const t0 = performance.now();
  try {
    const r = await Promise.race([
      fn(),
      new Promise<never>((_, rej) => setTimeout(() => rej(new Error("timeout")), TIMEOUT_MS)),
    ]);
    const ms = performance.now() - t0;
    if (r instanceof Response) return { ms, ok: r.ok, timeout: false };
    if (!r.error) return { ms, ok: true, timeout: false, tag: "ok" };
    const tag = okTag?.(r.error) ?? null;
    return { ms, ok: tag !== null, timeout: false, tag: tag ?? "error" };
  } catch (e) {
    return { ms: performance.now() - t0, ok: false, timeout: (e as Error).message === "timeout" };
  }
}
const pct = (s: number[], p: number) =>
  s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] ?? 0;
async function burst(
  users: number,
  scenario: string,
  fn: (i: number) => Promise<Sample>,
  duplicates: (s: Sample[]) => number | null = () => null,
  note?: string,
): Promise<Row> {
  const t0 = performance.now();
  const samples = await Promise.all(Array.from({ length: users }, (_, i) => fn(i)));
  const wall = (performance.now() - t0) / 1000;
  const ms = samples.map((s) => s.ms).sort((a, b) => a - b);
  const r = (n: number) => Math.round(n * 10) / 10;
  return {
    users,
    scenario,
    requests: users,
    rps: r(users / wall),
    avg: r(ms.reduce((a, b) => a + b, 0) / ms.length),
    p50: r(pct(ms, 50)),
    p95: r(pct(ms, 95)),
    p99: r(pct(ms, 99)),
    errorRate: r((samples.filter((s) => !s.ok && !s.timeout).length / users) * 100),
    timeoutRate: r((samples.filter((s) => s.timeout).length / users) * 100),
    duplicates: duplicates(samples),
    ...(note ? { note } : {}),
  };
}

const { data: me, error: meErr } = await db.auth.getUser(token);
if (meErr || !me.user) {
  console.error("Access token rejected.");
  process.exit(2);
}
const userId = me.user.id;
const live = await db
  .from("emergencies")
  .select("id")
  .eq("user_id", userId)
  .not("status", "in", "(resolved,cancelled)")
  .limit(1);
if (live.error || (live.data ?? []).length) {
  console.error("Account has a live emergency (or cannot be read) — refusing to run.");
  process.exit(2);
}

const rows: Row[] = [];
for (const users of levels) {
  const idem = `load:${crypto.randomUUID()}`;
  rows.push(
    await burst(users, "Authentication (token check)", () =>
      timed(() =>
        fetch(`${url}/auth/v1/user`, {
          headers: { apikey: anon, Authorization: `Bearer ${token}` },
        }),
      ),
    ),
  );

  rows.push(
    await burst(users, "Database response (minimal read)", () =>
      timed(() => db.from("profiles").select("id").eq("id", userId).limit(1)),
    ),
  );

  // Every virtual user fires the same SOS at once: the database must keep exactly one.
  rows.push(
    await burst(
      users,
      "SOS creation (same retry key, simultaneous)",
      () =>
        timed(
          () =>
            db
              .from("emergencies")
              .insert({
                user_id: userId,
                type: "sos",
                severity: "high",
                status: "active",
                is_simulation: true,
                idempotency_key: idem,
                notes: "Load test (simulation — no alerts sent)",
              })
              .select("id")
              .single(),
          (e) => ((e as { code?: string }).code === "23505" ? "deduped" : null),
        ),
      () => 0,
      "Rejected duplicates count as correct, not as errors.",
    ),
  );
  const made = await db
    .from("emergencies")
    .select("id")
    .eq("user_id", userId)
    .eq("idempotency_key", idem);
  const ids = (made.data ?? []).map((r) => r.id);
  rows[rows.length - 1]!.duplicates = Math.max(0, ids.length - 1);
  const id = ids[0];
  if (!id) {
    console.error("SOS creation produced no emergency — stopping.");
    break;
  }
  try {
    rows.push(
      await burst(users, "Emergency session retrieval", () =>
        timed(() =>
          db
            .from("emergencies")
            .select("id,status,phase,latitude,longitude,location_updated_at")
            .eq("id", id)
            .single(),
        ),
      ),
    );
    rows.push(
      await burst(users, "Location update", (i) =>
        timed(() =>
          db
            .from("emergencies")
            .update({
              latitude: 17.385 + i * 1e-5,
              longitude: 78.4867,
              location_accuracy: 15,
              location_source: "test_fixture",
              location_updated_at: new Date().toISOString(),
            })
            .eq("id", id),
        ),
      ),
    );
    rows.push(
      await burst(
        users,
        "Guardian tracking lookup (invalid link → must return nothing)",
        () =>
          timed(() =>
            db.rpc("get_guardian_view", { _emergency_id: id, _token: "load-test-invalid-token" }),
          ),
        () => null,
        "Measures the public tracking path; a valid guardian link is not created by the test.",
      ),
    );
    const noteIds: string[] = [];
    rows.push(
      await burst(users, "Notification creation", async () => {
        let got: string | undefined;
        const s = await timed(async () => {
          const r = await db
            .from("notifications")
            .insert({
              user_id: userId,
              category: "system",
              title: "Load test",
              body: "Load test — safe to ignore",
            })
            .select("id")
            .single();
          got = r.data?.id;
          return r;
        });
        if (got) noteIds.push(got);
        return s;
      }),
    );
    if (noteIds.length) await db.from("notifications").delete().in("id", noteIds);
    // Many simultaneous close requests: exactly one transition may be recorded.
    rows.push(
      await burst(
        users,
        "Emergency close (simultaneous, same request)",
        () =>
          timed(() =>
            db.rpc("transition_emergency", {
              _emergency_id: id,
              _to_phase: "cancelled",
              _note: "Load test cleanup",
              _request_id: `load-cancel:${id}`,
            }),
          ),
        () => null,
      ),
    );
    const tr = await db
      .from("emergency_transitions")
      .select("id", { count: "exact", head: true })
      .eq("emergency_id", id)
      .eq("new_phase", "cancelled");
    rows[rows.length - 1]!.duplicates = tr.error ? null : Math.max(0, (tr.count ?? 0) - 1);
  } finally {
    await db.rpc("transition_emergency", {
      _emergency_id: id,
      _to_phase: "cancelled",
      _note: "Load test cleanup",
      _request_id: `load-cancel:${id}`,
    });
  }
}

console.table(rows.map(({ note: _n, ...r }) => r));
const report = {
  generated_at: new Date().toISOString(),
  environment: {
    runner: "bun script in a development sandbox",
    backend: new URL(url).host.replace(/^[^.]+/, "<project>"),
    accounts: 1,
    timeout_ms: TIMEOUT_MS,
  },
  not_run: [
    "Concurrent responder acceptance by different responder accounts (needs several real responder accounts)",
    "Email/SMS provider throughput (providers not configured)",
  ],
  rows,
};
const out = process.env["LOAD_TEST_OUT"] ?? "/tmp/resqora-load-test.json";
writeFileSync(out, JSON.stringify(report, null, 2));
console.log(`Report written to ${out}`);
