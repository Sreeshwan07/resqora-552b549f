<!-- LOVABLE:BEGIN -->
> [!IMPORTANT]
> This project is connected to [Lovable](https://lovable.dev). Avoid rewriting
> published git history — force pushing, or rebasing/amending/squashing commits
> that are already pushed — as it rewrites history on Lovable's side and the
> user will likely lose their project history.
>
> Commits you push to the connected branch sync back to Lovable and show up in
> the editor, so keep the branch in a working state.
<!-- LOVABLE:END -->

## Architecture rules
- Paid AI/Maps server functions must call `guardPaidEndpoint(<name>)` (src/lib/paid-guard.server.ts) before any provider call; limits live only in src/lib/rate-limit-config.ts — why: durable, atomic, per-user/per-signed-anon-session quotas that fail closed.
- Signed-out callers use server-signed short-lived anonymous tokens (`/api/public/anon-session`, header `x-resqora-anon`) — why: low-friction emergency access without trusting client IDs or forwarded IPs.
- Core SOS creation must never sit behind the paid-endpoint limiter — why: emergencies must work even when AI/Maps quotas are exhausted.
- Emergency email is sent only by the server (`requestEmergencyEmails` in src/lib/emergency-email.functions.ts; recipients come from saved contacts, rows deduped by `dedupe_key`; a database trigger blocks browser writes to email rows) — why: the browser must never be able to send or fake emergency emails.
- Every AI Gateway call goes through `callAiText` in src/lib/ai-call.server.ts (timeout, ≤1 retry on 5xx/network, size cap, safe error categories), and every structured result is checked with Zod via `parseAiJson`/`validateAi` before use — why: AI failure or malformed output must never break or mislead the emergency workflow.
- Emergency phase/status may only change through server functions (`transition_emergency` or other security-definer RPCs); a trigger blocks direct browser writes and logs every change to `emergency_transitions` — why: the frontend must never decide lifecycle state.
- SMS goes through Twilio directly (src/lib/twilio.ts); Twilio webhooks are verified with Twilio's signature against `PUBLIC_APP_URL` + path, and the generic webhook with HMAC-SHA256 over "<x-resqora-timestamp>.<raw body>" in a 5-minute window; per-sender limits use the durable Postgres limiter — why: blocks forgeries and replays, survives restarts, no gateway dependency.
- Email goes through Resend directly (src/lib/email-provider.server.ts). An alert becomes "delivered" only in the signed webhook routes (`/api/public/resend-webhook`, `/api/public/twilio-status`); a database trigger rejects "delivered" from browser sessions — why: delivery must never be claimed without a provider receipt.
- New schema changes go in drizzle/migrations only; supabase/migrations is frozen history — why: one source of truth for migrations.
- Tests that touch the real database create only simulation-flagged emergencies and clean up by returned ids (tests/security-db.test.ts, scripts/load-test.ts) — why: the backend is shared with the published app.
- Any table row carrying `emergency_id` written from a browser session must reference an emergency the writer owns (trigger `enforce_own_emergency_ref`); add that trigger to new such tables — why: token links (guardian/share) must never be mintable for someone else's emergency.
- Public (signed-out) database functions never return guardian/share tokens or contact emails; guardian-by-email matching requires a confirmed address in auth.users — why: tokens and unproven emails must not grant access to medical or location data.
- `profiles.approval_status` is admin-only on both insert and update, and users have no delete policy on profiles — why: approval must not be self-grantable.
- Post-sign-in destinations go through `safeInternalPath` (src/lib/safe-path.ts) — why: prevents redirects to other sites.
- Account approval is enforced in the database (`caller_is_approved()` in emergency policies, the insert trigger and donor phone lookup), not only in screens — why: unapproved accounts can call the backend directly.
- Shared responders are dispatched only by admins, and an assignment's status changes only by its responder or an admin — why: incident owners must not commit or release shared units.
- MedAI prompts are built only by `buildMedAiMessages` (src/lib/medai.server.ts): browser text never gets the system or assistant role, and medical context is read server-side from the caller's profile — why: prevents prompt injection through request fields.
- AI endpoints that no signed-out screen uses set `anonymous: null` in rate-limit-config — why: paid AI must not be reachable without an account unless a public screen needs it.
- Browser regressions live in `tests/browser` and stub PostgREST/server-function responses at the network boundary — why: exercise the real screens without creating incidents, writing medical history, dispatching responders or calling paid AI on the shared backend.
