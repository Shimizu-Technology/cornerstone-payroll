# PR 821 account security QA

## Full-page captures

Playwright Chromium rendered both routes with the pinned Clerk development UI and a demo account. The staff API response was stubbed. The staff Layout scroll area was expanded for the full-page captures. Device locations in the images use demo values.

The before views and the real after views use the same Clerk account. In the simulated views, only the app’s summary receives mocked `useUser()` fields. The settings below it still belong to the real demo account. The earlier page did not display enrollment status, so there is one before capture per page and viewport.

| Page | Viewport | Before | Real setup status | Real settings handoff | Text codes | Text codes + passkey | Text codes + backup codes | All three |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Staff | 390×844 | [Before](staff-390-before.webp) | [After](staff-390-real-after.webp) | [Settings](staff-390-real-settings.webp) | [Simulated](staff-390-text-after.webp) | [Simulated](staff-390-text-passkey-after.webp) | [Simulated](staff-390-text-backup-after.webp) | [Simulated](staff-390-text-passkey-backup-after.webp) |
| Staff | 1440×900 | [Before](staff-1440-before.webp) | [After](staff-1440-real-after.webp) | [Settings](staff-1440-real-settings.webp) | [Simulated](staff-1440-text-after.webp) | [Simulated](staff-1440-text-passkey-after.webp) | [Simulated](staff-1440-text-backup-after.webp) | [Simulated](staff-1440-text-passkey-backup-after.webp) |
| Employee | 390×844 | [Before](employee-390-before.webp) | [After](employee-390-real-after.webp) | [Settings](employee-390-real-settings.webp) | [Simulated](employee-390-text-after.webp) | [Simulated](employee-390-text-passkey-after.webp) | [Simulated](employee-390-text-backup-after.webp) | [Simulated](employee-390-text-passkey-backup-after.webp) |
| Employee | 1440×900 | [Before](employee-1440-before.webp) | [After](employee-1440-real-after.webp) | [Settings](employee-1440-real-settings.webp) | [Simulated](employee-1440-text-after.webp) | [Simulated](employee-1440-text-passkey-after.webp) | [Simulated](employee-1440-text-backup-after.webp) | [Simulated](employee-1440-text-passkey-backup-after.webp) |

## Browser checks

- At both capture sizes, the app action opened Clerk’s Security settings and **Edit your name and email** returned to Profile. Clerk’s desktop navigation and mobile Account menu were hidden on both surfaces.
- The 320px and 430px checks showed no horizontal page overflow on either route.
- On the development account, Clerk saved a profile name, verified a secondary email, removed the test email, and signed out another test device.
- The development settings offered an authenticator app. SMS and passkey enrollment were unavailable, so the SMS and passkey rows above verify display and action labels with simulated status.
- Clerk accepted an authenticator enrollment on the demo account. Backup codes were unavailable in that flow. The removal dialog opened, but removal did not complete in the browser. The test account’s authenticator was restored to its original state through Clerk’s development API. [Clerk’s authenticator reset endpoint](https://clerk.com/docs/reference/backend/user/delete-user-totp)
