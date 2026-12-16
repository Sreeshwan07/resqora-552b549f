"""Chromium regressions for MedAI consent and server-side saved-profile context."""

from playwright.async_api import expect

from browser_support import (
    ALLERGY_CANARY,
    BLOOD_CANARY,
    BackendStub,
    BrowserRegression,
    test_user_id,
)


class MedAiSavedProfileTest(BrowserRegression):
    async def ask_about_headache(self, stub: BackendStub, *, share: bool) -> None:
        page = await self.open_page(stub, "/medai")
        await expect(page.get_by_role("heading", name="RESQORA MedAI", exact=True)).to_be_visible()
        toggle = page.get_by_role("switch", name="Share medical history with MedAI", exact=True)
        await expect(toggle).to_be_visible()
        if share:
            await expect(toggle).not_to_be_checked()
            await toggle.click()
            await expect(toggle).to_be_checked()
        else:
            await expect(toggle).not_to_be_checked()

        await page.get_by_placeholder("Describe the symptoms…", exact=True).fill(
            "I have a mild headache."
        )
        async with page.expect_response(
            lambda response: "/rest/v1/medai_conversations" in response.url
            and response.request.method == "POST"
        ):
            await page.get_by_role("button", name="Ask MedAI", exact=True).click()
        await expect(
            page.get_by_text(
                "Your symptoms sound mild. Rest and monitor how you feel.", exact=True
            )
        ).to_be_visible()

        self.assertEqual(len(stub.medai_requests), 1)
        request = stub.medai_requests[0]
        self.assertEqual(
            set(request),
            {"language", "message", "history", "imageDataUrl", "shareMedicalHistory"},
        )
        self.assertIs(request["shareMedicalHistory"], share)
        self.assertEqual(request["message"], "I have a mild headache.")
        self.assertNotIn("medicalContext", request)
        self.assertNotIn(ALLERGY_CANARY, stub.medai_raw_requests[0])
        self.assertNotIn(BLOOD_CANARY, stub.medai_raw_requests[0])
        self.assertGreaterEqual(stub.profile_reads, 1)
        self.assertEqual(len(stub.conversation_inserts), 1)
        self.assertIs(stub.conversation_inserts[0]["shared_medical_history"], share)
        self.assertEqual(self.page_errors, [])

    async def test_profile_context_is_not_requested_or_sent_without_consent(self) -> None:
        stub = BackendStub(user_id=test_user_id())
        await self.ask_about_headache(stub, share=False)
        await self.screenshot("medai-profile-sharing-off")
        print("check ok: MedAI leaves saved-profile sharing off and sends no medical details")

    async def test_consent_requests_saved_profile_context_without_browser_medical_fields(self) -> None:
        stub = BackendStub(user_id=test_user_id())
        await self.ask_about_headache(stub, share=True)
        await self.screenshot("medai-profile-sharing-on")
        print("check ok: MedAI sends consent only; saved medical details stay server-side")
