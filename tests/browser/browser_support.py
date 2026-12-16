"""Shared, credential-safe support for RESQORA's Chromium regression tests.

The UI runs against the real dev server, but every database and AI response is
stubbed at the network boundary. Tests therefore exercise the shipped browser
code without creating incidents, dispatching responders, or calling paid AI.
"""

from __future__ import annotations

import json
import os
import tempfile
import unittest
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlparse

from lovable_playwright_defaults import signed_in_context
from playwright.async_api import Page, Route, async_playwright, expect

APP_URL = os.environ.get("RESQORA_TEST_APP_URL", "http://localhost:8080").rstrip("/")
USER_ID = "browser-test-user"
OTHER_USER_ID = "00000000-0000-4000-8000-000000000099"
EMERGENCY_ID = "00000000-0000-4000-8000-000000000101"
RESOURCE_ID = "00000000-0000-4000-8000-000000000102"
ASSIGNMENT_ID = "00000000-0000-4000-8000-000000000103"
CONVERSATION_ID = "00000000-0000-4000-8000-000000000104"
NOW = "2026-12-16T06:00:00.000Z"
ALLERGY_CANARY = "PeanutCanopy-482"
BLOOD_CANARY = "O-negative-canary"


def test_user_id() -> str:
    """Read only the non-secret user id from the session made by auth-session."""
    session_path = Path(
        os.environ.get(
            "RESQORA_TEST_SESSION_FILE",
            str(Path.home() / ".cache" / "lovable-auth" / "session.json"),
        )
    )
    if not session_path.exists():
        raise RuntimeError(
            "No browser-test session. Run `lovable auth-session --json --create-test-user` first."
        )
    data = json.loads(session_path.read_text())
    user_id = data.get("user_id") or data.get("session", {}).get("user", {}).get("id")
    if not isinstance(user_id, str) or not user_id:
        raise RuntimeError("The browser-test session does not contain a user id.")
    return user_id


def decode_server_fn_payload(payload: Any) -> Any:
    """Decode the small Seroval subset used by these JSON-only test inputs."""
    if not isinstance(payload, dict):
        return payload
    if "t" in payload and isinstance(payload["t"], dict):
        return decode_server_fn_payload(payload["t"])
    kind = payload.get("t")
    if kind == 10:
        properties = payload.get("p", {})
        return {
            key: decode_server_fn_payload(value)
            for key, value in zip(properties.get("k", []), properties.get("v", []))
        }
    if kind == 9:
        return [decode_server_fn_payload(value) for value in payload.get("a", [])]
    if kind == 1:
        return payload.get("s")
    if kind == 2:
        return {0: None, 2: True, 3: False}.get(payload.get("s"))
    return payload.get("s")


def assessment() -> dict[str, Any]:
    return {
        "reply": "Your symptoms sound mild. Rest and monitor how you feel.",
        "possibleCause": None,
        "immediateSteps": ["Rest somewhere comfortable."],
        "whenToSeekCare": None,
        "followUpQuestion": None,
        "urgency": "low",
        "urgencyReason": "No emergency signs were reported.",
        "specialist": "General Physician",
        "specialistReason": "A general clinician can assess persistent symptoms.",
        "firstAid": ["Drink some water.", "Take a break from screens."],
        "redFlags": [],
        "emergency": False,
        "imageObservation": None,
        "title": "Mild headache",
    }


class BackendStub:
    """PostgREST and server-function fixtures for one browser scenario."""

    def __init__(
        self,
        *,
        user_id: str,
        is_admin: bool = False,
        assignment_responder_id: str = OTHER_USER_ID,
    ) -> None:
        self.user_id = user_id
        self.is_admin = is_admin
        self.assignment_responder_id = assignment_responder_id
        self.profile_reads = 0
        self.medai_requests: list[dict[str, Any]] = []
        self.medai_raw_requests: list[str] = []
        self.conversation_inserts: list[dict[str, Any]] = []
        self.rpc_calls: list[tuple[str, dict[str, Any]]] = []

    @property
    def profile(self) -> dict[str, Any]:
        return {
            "id": self.user_id,
            "full_name": "Browser Test User",
            "approval_status": "approved",
            "blood_group": BLOOD_CANARY,
            "allergies": ALLERGY_CANARY,
            "medical_conditions": "Asthma",
            "medications": "Inhaler",
            "date_of_birth": "1990-01-02",
            "gender": "unspecified",
            "onboarding_completed": True,
        }

    @property
    def incident(self) -> dict[str, Any]:
        return {
            "id": EMERGENCY_ID,
            "user_id": self.user_id,
            "public_code": "RQ-TEST-001",
            "type": "Medical emergency",
            "severity": "high",
            "phase": "activated",
            "status": "active",
            "victim_count": 1,
            "is_mass_casualty": False,
            "is_simulation": True,
            "latitude": None,
            "longitude": None,
            "responder_status": None,
            "hospital_status": None,
            "address": "Test location",
            "started_at": NOW,
            "source": "app",
            "location_source": "browser",
        }

    @property
    def resource(self) -> dict[str, Any]:
        return {
            "id": RESOURCE_ID,
            "name": "Test Ambulance",
            "resource_type": "ambulance",
            "identifier": "TEST-1",
            "organisation": "Test Service",
            "capacity": 2,
            "status": "available",
            "latitude": None,
            "longitude": None,
            "base_location": "Test Base",
            "assigned_emergency_id": None,
            "is_simulation": True,
            "active": True,
        }

    @property
    def assignment(self) -> dict[str, Any]:
        return {
            "id": ASSIGNMENT_ID,
            "emergency_id": EMERGENCY_ID,
            "resource_id": RESOURCE_ID,
            "responder_user_id": self.assignment_responder_id,
            "resource_name": "Test Ambulance",
            "resource_type": "ambulance",
            "status": "assigned",
            "eta_minutes": 12,
            "notes": None,
            "accepted_at": None,
            "completed_at": None,
            "created_at": NOW,
        }

    async def _json(self, route: Route, payload: Any, status: int = 200) -> None:
        await route.fulfill(
            status=status,
            content_type="application/json",
            body=json.dumps(payload),
        )

    async def handle_rest(self, route: Route) -> None:
        request = route.request
        parsed = urlparse(request.url)
        query = parse_qs(parsed.query)
        select = query.get("select", [""])[0]
        path = parsed.path.split("/rest/v1/", 1)[1]
        method = request.method
        body = request.post_data_json if request.post_data else None

        if path.startswith("rpc/"):
            name = path.removeprefix("rpc/")
            payload = body if isinstance(body, dict) else {}
            self.rpc_calls.append((name, payload))
            if name == "dispatch_resource":
                await self._json(
                    route,
                    {
                        "assignment_id": ASSIGNMENT_ID,
                        "resource": "Test Ambulance",
                        "status": "assigned",
                    },
                )
            elif name == "update_assignment_status":
                await self._json(route, {"id": ASSIGNMENT_ID, "status": payload.get("_status")})
            else:
                await self._json(route, [])
            return

        table = path.split("/", 1)[0]
        if method == "GET":
            if table == "profiles":
                if select == "*":
                    self.profile_reads += 1
                    await self._json(route, self.profile)
                else:
                    await self._json(route, {"approval_status": "approved"})
            elif table == "user_roles":
                await self._json(route, {"role": "admin"} if self.is_admin else None)
            elif table == "emergencies" and "public_code" in select:
                await self._json(route, [self.incident])
            elif table == "emergencies" and "notified_at" in select:
                await self._json(route, [])
            elif table == "emergencies" and query.get("limit") == ["1"]:
                await self._json(route, None)
            elif table == "response_resources":
                await self._json(route, [self.resource])
            elif table == "incident_assignments":
                await self._json(route, [self.assignment])
            elif table in {"medai_conversations", "medai_messages"}:
                await self._json(route, [])
            else:
                await self._json(route, [])
            return

        if table == "medai_conversations" and method == "POST":
            values = body if isinstance(body, dict) else {}
            self.conversation_inserts.append(values)
            await self._json(
                route,
                {
                    "id": CONVERSATION_ID,
                    "user_id": self.user_id,
                    "language": values.get("language", "en"),
                    "title": values.get("title", "Mild headache"),
                    "shared_medical_history": values.get("shared_medical_history", False),
                    "urgency": None,
                    "specialist": None,
                    "created_at": NOW,
                    "updated_at": NOW,
                },
            )
            return

        if table == "medai_messages" and method == "POST":
            values = body if isinstance(body, dict) else {}
            await self._json(
                route,
                {
                    "id": f"00000000-0000-4000-8000-{200 + len(self.rpc_calls):012d}",
                    "conversation_id": values.get("conversation_id", CONVERSATION_ID),
                    "user_id": self.user_id,
                    "role": values.get("role", "user"),
                    "content": values.get("content", ""),
                    "has_image": values.get("has_image", False),
                    "urgency": values.get("urgency"),
                    "specialist": values.get("specialist"),
                    "created_at": NOW,
                },
            )
            return

        await self._json(route, [])

    async def handle_server_fn(self, route: Route) -> None:
        request = route.request
        raw = request.post_data or ""
        payload = request.post_data_json if raw else {}
        data = payload.get("data") if isinstance(payload, dict) else None
        if isinstance(data, dict) and "shareMedicalHistory" in data:
            self.medai_requests.append(data)
            self.medai_raw_requests.append(raw)
            await self._json(route, assessment())
            return
        print(f"UNMATCHED SERVER FN: {request.url} {raw[:800]}")
        await self._json(route, {})


class BrowserRegression(unittest.IsolatedAsyncioTestCase):
    """Launches a fresh browser per test and prints useful failure evidence."""

    async def asyncSetUp(self) -> None:
        self.playwright = await async_playwright().start()
        self.browser = await self.playwright.chromium.launch(headless=True)
        self.contexts: list[Any] = []
        self.page: Page | None = None
        self.page_errors: list[str] = []
        self.artifact_dir = Path(tempfile.gettempdir()) / "resqora-browser-regressions"
        self.artifact_dir.mkdir(parents=True, exist_ok=True)
        expect.set_options(timeout=15_000)

    async def asyncTearDown(self) -> None:
        for context in self.contexts:
            await context.close()
        await self.browser.close()
        await self.playwright.stop()

    async def open_page(self, stub: BackendStub, path: str) -> Page:
        context = await signed_in_context(
            self.browser,
            viewport={"width": 1280, "height": 1800},
        )
        self.contexts.append(context)
        page = await context.new_page()
        self.page = page
        page.on("pageerror", lambda error: self.page_errors.append(str(error)))
        page.on(
            "console",
            lambda message: message.type == "error"
            and print(f"CONSOLE ERROR: {message.text}"),
        )
        await page.route("**/rest/v1/**", stub.handle_rest)
        await page.route("**/_serverFn/**", stub.handle_server_fn)
        await page.goto(f"{APP_URL}{path}", wait_until="domcontentloaded")
        close_location = page.get_by_role("button", name="Close", exact=True)
        await expect(close_location).to_be_visible()
        await close_location.click()
        await expect(close_location).to_have_count(0)
        return page

    async def screenshot(self, name: str) -> None:
        if self.page:
            await self.page.screenshot(path=str(self.artifact_dir / f"{name}.png"))

    def _callTestMethod(self, method: Any) -> None:
        async def run_with_evidence() -> None:
            try:
                await method()
            except Exception:
                if self.page:
                    print(f"FAILED at {self.page.url}")
                    print(await self.page.locator("body").aria_snapshot())
                    await self.screenshot(f"failure-{self._testMethodName}")
                raise

        self._callAsync(run_with_evidence)
