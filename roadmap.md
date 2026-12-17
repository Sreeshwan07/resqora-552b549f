# RESQORA — Production Readiness Roadmap

## Browser security regressions
- [x] Command Centre: incident owner, assigned responder and administrator permissions checked in Chromium
- [x] MedAI: default-off and opted-in saved-profile request privacy checked in Chromium
- [x] Five browser checks and 59 existing tests passed; ten separate database-security tests skipped

Resumed from the mobile-first audit (Phases 1-37 done).

## Completed in this pass
- [x] A. SOS server-side idempotency — atomic `start_emergency_session` RPC + partial unique index preventing duplicate live sessions
- [x] C. DB indexing — added hot-path indexes for `guardian_sessions(emergency_id)`, `share_links(emergency_id, kind)` live links, `accident_media(incident_id, created_at)`
- [x] D. GPS power modes — visibility-gated 10s emergency heartbeat; tracker skips writes while backgrounded
- [x] E. Media compression — browser-side photo downscaling (1600px long edge, JPEG 0.82) before upload/analysis
- [x] F. Notification delivery-status semantics — verified honest labels ("ready" for WhatsApp, "delivered" per email recipient, etc.)

## Remaining (not started)
- [x] B. Realtime audit — no realtime channels are used; live views poll with React Query (single source, cleaned up by Query)
- [x] G. QA — signed-in browser pass over SOS, Command Centre, Digital Twin, dispatch → handover → recovery → report
- [x] H. Performance — production build clean; map/heavy views load only after hydration
- [x] I. Security scan — responder contact/location and unit-to-incident links are no longer readable by every signed-in user
- [ ] J. Accessibility audit — needs a screen-reader/contrast pass on a real device (not verifiable here)
- [x] K. Network resilience — offline queue now retries on a widening delay until everything uploads
- [x] L. Legacy cleanup — legacy status writes and the duplicate status control removed; only one-time offline key migration keeps the old name

Each phase is verified before moving to the next.

## SOS button repair (current)
- [ ] Reproduce the actual SOS failure and preserve the existing UI
- [ ] Add a five-second cancellable countdown and duplicate-click protection
- [ ] Make GPS capture, emergency creation, contact alerts and truthful statuses reliable
- [ ] Queue offline SOS securely and run the full emergency workflow after reconnect
- [ ] Add regression tests and verify the complete signed-in flow
## PWA / service-worker architecture pass (done)
- [x] Single root worker: /sw.js (Workbox) importScripts /nav-sw.js (navigations) + /fcm-sw-handler.js (FCM background push)
- [x] Retired /firebase-messaging-sw.js turned into a self-unregistering kill switch; client unregisters legacy workers
- [x] /sw.js verified present in dist/client and served 200 from root; offline.html fallback precached
- [x] Update safety: cleanupOutdatedCaches, skipWaiting, clientsClaim, versioned cache names
- [x] No API/auth/emergency responses cached (api + ~oauth bypassed)

## Disaster-platform upgrade — Stage 1: incident backbone (done)
- [x] Emergency record extended: public reference code, incident type/description, lifecycle phase + phase timestamp, responder/hospital/resolution status, people count, location accuracy, connectivity, mass-casualty flag, simulation flag, idempotency key
- [x] `emergency_victims` table (per-person priority/status/notes) with owner+admin RLS, auto-synced headcount and mass-casualty flag
- [x] Server-authorised state machine `transition_emergency` (forward-only, terminal cancelled/failed/expired, writes timeline event + actor)
- [x] SOS workflow marks activated → assessing → alerting; resolve/cancel mark terminal phases
- [x] Incident lifecycle + people-involved panel on the Emergency screen

## Stage 2: coordination, dispatch, handover, prepare (done)
- [x] Responder role; responder profiles with availability + live position
- [x] Response resources (ambulance/fire/police/rescue/medical/shelter) with live status
- [x] Server-side dispatch with double-booking prevention; advances incident to Dispatched + timeline entry
- [x] Assignment accept/decline/en route/on scene/completed; auto-advances incident and frees the unit
- [x] Hospital handover records (hospital, department, bed, notes) advancing the incident
- [x] Disaster hazard zones with public advisory read access
- [x] Command Centre screen: incident list, live counters, dispatch board, resource board, hazard zones
- [x] Prepare screen: per-person readiness plan with progress, in-zone warning, advisories
- [x] Labelled simulation resources and zones seeded (is_simulation)
- [x] Public/anon execute revoked from all non-public database helpers

## Next stages
- [x] Live map layer on Command Centre
- [x] Responder inbox screen
- [x] Mass-casualty triage board
- [x] Analytics: response times, dispatch-to-arrival, resolution outcomes
- [x] Retire legacy status writes in favour of phase only

## Stage 3 — situational awareness (done)
- Situation map on Command Centre plotting live incidents, response units and hazard advisory radii (SSR-safe, no external map library).
- Responder inbox (/responder): responder registration, availability, assignment accept/decline/en route/on scene/complete via server RPC.
- Triage board (/triage): all people across live incidents grouped by priority, with status and receiving hospital.
- Response performance analytics on Command Centre: median time to alert, to acknowledgement, to close; resolved rate; simulation vs real split.

Open: full live incident end-to-end run on a physical device; real (non-simulation) response units.

## Stage 4 — recovery, after-action reporting, end-to-end verification (done)
- Recovery & report screen (/debrief): measured response timings (alert, acknowledgement, dispatch, on scene, handover, total), responding units, people involved, hospital handover, full timeline.
- Recovery follow-up checklist (8 steps) recorded as timeline events on the incident itself, so the audit trail stays single-sourced.
- Downloadable per-incident after-action PDF (incident summary, timings, units, people, handover, recovery state, timeline), simulation incidents clearly labelled.
- Real end-to-end run verified in-app: SOS raised -> unit dispatched -> accepted/en route/on scene/completed -> hospital handover recorded -> recovery -> resolved -> report generated (incident BF0EB95E3B, 12 timeline events).
- Fixed reverse geocoding: BigDataCloud now returns 400, so addresses resolve through Google Maps on the server (key never in the browser) with BigDataCloud as fallback.

## Stage 5 — Good Samaritan network + feature-phone SMS SOS
- [x] Volunteer profiles, admin-only verification, skills, radius, availability, opt-in location
- [x] Server-side distance matching, exclusive claiming, staged privacy (approx area before accept)
- [x] Volunteer screen at /samaritan with realtime match updates; community panel on Emergency SOS
- [x] Inbound SMS webhook (/api/public/sms-inbound): HMAC signature, replay window, rate limit, idempotency
- [x] HELP/SOS/AMBULANCE/POLICE/FIRE/SAFE/STATUS/LOCATION handled through the existing emergency session
- [x] Truthful location provenance (USER_PROVIDED / LAST_KNOWN / UNAVAILABLE) and reply delivery states
- [ ] Blocked: SMS_WEBHOOK_SECRET + inbound number must be configured with the SMS provider before texting works
- [ ] Blocked: end-to-end SMS test requires the live provider number

## Phase 4 — security & reliability hardening (batched, most critical first)
- [x] Batch 1a: emergency status rules enforced on the server; every status change audited; resolve/cancel retry-safe
- [ ] Batch 1b: data access rules audit, Guardian/RESQR link security, webhook security
- [ ] Later batches: remaining Phase 4 sections (notifications, concurrency, location, uploads, errors, headers, admin, retention, observability, offline, tests)
- Old data left as-is (user choice): 3 emergencies with phase "draft" but status "resolved"

## Phase 4 — batch 1b (done)
- [x] Access audit: every table has row protection; public link lookups require long tokens, active + unexpired links
- [x] SMS webhook: mandatory signed timestamp (replay-proof), durable per-sender limit replaces in-memory IP limit
- [x] Signed-in test: closed emergencies cannot be reopened or changed directly; replays are no-ops
- [ ] Batch 3: remaining Phase 4 sections (idempotency of responder acceptance and notifications onward)

## Problem Statement 5 compliance (batched)
- [x] Batch 1: in-app performance tests (6 scenarios, measured, stored), charts, technical report export
- [x] Batch 2: LIVE/RECENT/LAST KNOWN/UNAVAILABLE location labels and CONNECTING/QUEUED/SENDING/SENT/FAILED communication status on the SOS screen; offline SOS upload retry-safe (no duplicates)
- [x] Batch 3: medical least-privilege review (volunteers see no medical data; Guardian view per-emergency + expiring; share links owner-created + expiring), service lists use one shared number list

## Final hardening pass
- [x] Real email sending (Resend) + signed delivery webhook; waits on RESEND_API_KEY, EMERGENCY_FROM_EMAIL, RESEND_WEBHOOK_SECRET
- [x] App SOS texts use Twilio directly; old SMS gateway path removed; waits on Twilio credentials
- [x] Only the server can mark an alert delivered (database rule)
- [x] Missing lookup indexes added; phone normalisation no longer truncates
- [x] Load test script (scripts/load-test.ts) and database security/concurrency tests
- [x] Five-second SOS countdown on all three SOS buttons (countdown + cancel tested)
- [ ] Full SOS send and offline-queue browser test (would alert real contacts; needs a test account)
- [ ] Multi-account load test and concurrent responder acceptance (needs several test accounts)
- [ ] Real phone / real inbox delivery test (needs provider credentials)
