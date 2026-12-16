"""Chromium regressions for Command Centre dispatch and assignment permissions."""

from playwright.async_api import expect

from browser_support import (
    ASSIGNMENT_ID,
    EMERGENCY_ID,
    OTHER_USER_ID,
    RESOURCE_ID,
    BackendStub,
    BrowserRegression,
    test_user_id,
)


class CommandCentrePermissionsTest(BrowserRegression):
    async def open_command_centre(self, stub: BackendStub):
        page = await self.open_page(stub, "/command-center")
        await expect(page.get_by_role("heading", name="Command Centre", exact=True)).to_be_visible()
        await expect(page.get_by_role("button", name="RQ-TEST-001", exact=False)).to_be_visible()
        await expect(page.get_by_text("Test Ambulance", exact=True).first).to_be_visible()
        return page

    async def test_incident_owner_cannot_dispatch_or_update_someone_elses_assignment(self) -> None:
        stub = BackendStub(user_id=test_user_id(), is_admin=False)
        page = await self.open_command_centre(stub)

        await expect(
            page.get_by_text(
                "Only a coordinator can send responders. Help assigned to this incident appears below.",
                exact=True,
            )
        ).to_be_visible()
        await expect(page.get_by_role("button", name="Dispatch", exact=True)).to_have_count(0)
        await expect(page.get_by_label("Available help", exact=True)).to_have_count(0)
        await expect(page.get_by_role("combobox")).to_have_count(0)
        self.assertEqual(
            [
                name
                for name, _ in stub.rpc_calls
                if name in {"dispatch_resource", "update_assignment_status"}
            ],
            [],
        )
        self.assertEqual(self.page_errors, [])
        await self.screenshot("command-centre-incident-owner")
        print("check ok: incident owner can neither dispatch nor release another responder's unit")

    async def test_assigned_responder_can_update_own_assignment_but_cannot_dispatch(self) -> None:
        user_id = test_user_id()
        stub = BackendStub(user_id=user_id, is_admin=False, assignment_responder_id=user_id)
        page = await self.open_command_centre(stub)

        await expect(page.get_by_role("button", name="Dispatch", exact=True)).to_have_count(0)
        status = page.get_by_role(
            "combobox", name="Update status for Test Ambulance", exact=True
        )
        await expect(status).to_be_visible()
        await status.click()
        await page.get_by_role("option", name="En route", exact=True).click()
        await expect(page.get_by_text("Assignment updated", exact=True)).to_be_visible()

        self.assertIn(
            (
                "update_assignment_status",
                {"_assignment_id": ASSIGNMENT_ID, "_status": "en_route"},
            ),
            stub.rpc_calls,
        )
        self.assertNotIn("dispatch_resource", [name for name, _ in stub.rpc_calls])
        self.assertEqual(self.page_errors, [])
        await self.screenshot("command-centre-assigned-responder")
        print("check ok: assigned responder can update status but cannot dispatch")

    async def test_admin_can_dispatch_and_update_any_assignment(self) -> None:
        stub = BackendStub(
            user_id=test_user_id(),
            is_admin=True,
            assignment_responder_id=OTHER_USER_ID,
        )
        page = await self.open_command_centre(stub)

        await page.get_by_label("Available help", exact=True).click()
        await page.get_by_role(
            "option", name="Test Ambulance · Ambulance", exact=True
        ).click()
        await page.get_by_label("Arrives in (min)", exact=True).fill("12")
        await page.get_by_role("button", name="Dispatch", exact=True).click()
        await expect(page.get_by_text("Test Ambulance is on the way", exact=True)).to_be_visible()

        self.assertIn(
            (
                "dispatch_resource",
                {
                    "_emergency_id": EMERGENCY_ID,
                    "_resource_id": RESOURCE_ID,
                    "_eta_minutes": 12,
                },
            ),
            stub.rpc_calls,
        )

        status = page.get_by_role(
            "combobox", name="Update status for Test Ambulance", exact=True
        )
        await expect(status).to_be_visible()
        await status.click()
        await page.get_by_role("option", name="En route", exact=True).click()
        await expect(page.get_by_text("Assignment updated", exact=True)).to_be_visible()
        self.assertIn(
            (
                "update_assignment_status",
                {"_assignment_id": ASSIGNMENT_ID, "_status": "en_route"},
            ),
            stub.rpc_calls,
        )
        self.assertEqual(self.page_errors, [])
        await self.screenshot("command-centre-admin")
        print("check ok: administrator can dispatch and update another responder's assignment")
