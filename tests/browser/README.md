# Browser regression tests

These tests drive the real app in headless Chromium through Python Playwright.
They stub PostgREST and server-function responses at the network boundary, so
they create no incidents, send no alerts, dispatch no real responders, write no
medical history, and make no paid AI calls.

Covered rules:

- an incident owner who is not an administrator cannot dispatch shared help or
  change another responder's assignment;
- the assigned responder can update their own assignment but cannot dispatch;
- an administrator can dispatch and update any assignment;
- MedAI sends `shareMedicalHistory: false` by default and no medical details;
- after consent, MedAI sends only `shareMedicalHistory: true`, never a
  browser-built `medicalContext` or saved profile values, and records the same
  consent choice on the conversation.

The existing Vitest prompt tests complement the MedAI browser contract by
checking that saved profile fields are formatted as untrusted background. The
browser tests deliberately do not replace database authorization tests.

## Run

Start the dev server, then create a temporary test session as its own command:

```sh
lovable auth-session --json --create-test-user
bun run test:browser
```

To use an existing signed-in session instead:

```sh
lovable auth-session --json --self
bun run test:browser
```

The app URL defaults to `http://localhost:8080`; override it with
`RESQORA_TEST_APP_URL`. The session path defaults to Lovable's standard session
file; override it with `RESQORA_TEST_SESSION_FILE`.

Run one file with:

```sh
python3 -B -m unittest discover -s tests/browser -p 'test_command_center.py' -v
python3 -B -m unittest discover -s tests/browser -p 'test_medai_profile.py' -v
```

Screenshots and failure evidence are written outside the project to
`/tmp/resqora-browser-regressions/`.

The browser checks verify the consent/request contract, not the live server's
profile lookup or outbound AI prompt. Existing prompt and database tests cover
those separate boundaries; no real AI response is exercised here.
