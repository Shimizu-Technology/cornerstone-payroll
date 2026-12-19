# PR 821 account security QA

Playwright Chromium rendered both routes with the pinned Clerk development UI and a demo account. The staff API response was stubbed. The staff Layout scroll area was expanded for full-page captures. Device locations in the images use demo values.

## Landing, switching, and focus

The unenrolled account landed on Security when the URL had no hash. Both links switched sections, and browser Back and Forward restored the chosen section. The focus screenshots show the actual viewport after pressing Enter on **Set up text codes**.

| Page | Viewport | Before | Unenrolled landing | Your details and return link | Focused verification row |
| --- | --- | --- | --- | --- | --- |
| Staff | 390×844 | [Before](staff-390-before.webp) | [Security](staff-390-real-after.webp) | [Your details](staff-390-real-details.webp) | [Focused row](staff-390-real-settings.webp) |
| Staff | 1440×900 | [Before](staff-1440-before.webp) | [Security](staff-1440-real-after.webp) | [Your details](staff-1440-real-details.webp) | [Focused row](staff-1440-real-settings.webp) |
| Employee | 390×844 | [Before](employee-390-before.webp) | [Security](employee-390-real-after.webp) | [Your details](employee-390-real-details.webp) | [Focused row](employee-390-real-settings.webp) |
| Employee | 1440×900 | [Before](employee-1440-before.webp) | [Security](employee-1440-real-after.webp) | [Your details](employee-1440-real-details.webp) | [Focused row](employee-1440-real-settings.webp) |

## Simulated setup states

Only the setup summary receives mocked `useUser()` fields. The settings below it still belong to the real demo account. The backup-code action focused the real verification row. The passkey action focused a simulated passkey row and fell back to the heading when the dev instance lacked that row.

| Page | Viewport | Text codes | Text + passkey | Text + backup | All three | Authenticator | Authenticator + backup |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Staff | 390×844 | [View](staff-390-text-after.webp) | [View](staff-390-text-passkey-after.webp) | [View](staff-390-text-backup-after.webp) | [View](staff-390-text-passkey-backup-after.webp) | [View](staff-390-totp-after.webp) | [View](staff-390-totp-backup-after.webp) |
| Staff | 1440×900 | [View](staff-1440-text-after.webp) | [View](staff-1440-text-passkey-after.webp) | [View](staff-1440-text-backup-after.webp) | [View](staff-1440-text-passkey-backup-after.webp) | [View](staff-1440-totp-after.webp) | [View](staff-1440-totp-backup-after.webp) |
| Employee | 390×844 | [View](employee-390-text-after.webp) | [View](employee-390-text-passkey-after.webp) | [View](employee-390-text-backup-after.webp) | [View](employee-390-text-passkey-backup-after.webp) | [View](employee-390-totp-after.webp) | [View](employee-390-totp-backup-after.webp) |
| Employee | 1440×900 | [View](employee-1440-text-after.webp) | [View](employee-1440-text-passkey-after.webp) | [View](employee-1440-text-backup-after.webp) | [View](employee-1440-text-passkey-backup-after.webp) | [View](employee-1440-totp-after.webp) | [View](employee-1440-totp-backup-after.webp) |

## Authenticator removal comparison

The original browser check stopped at Clerk’s reverification dialog. With the same development account at 390×844 on `origin/main` (`d07e5f41b`) and the original PR head (`f7f48c820`), the dialog opened and accepted an authenticator code. Removal finished and the user resource reported that the authenticator was disabled on both versions.

| Clerk network event | Main | PR |
| --- | --- | --- |
| Remove request | `403 session_reverification_required` | `403 session_reverification_required` |
| Start session verification | `200` | `200` |
| Verify current authenticator code | `200` | `200` |
| Retry removal | `200` | `200` |

No page errors occurred during either successful removal. The development instance did not offer phone or passkey controls. Earlier checks on the same fixture verified profile edits, email verification and removal, and other-device sign-out.
