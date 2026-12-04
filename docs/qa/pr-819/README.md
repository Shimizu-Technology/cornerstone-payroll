# PR 819 account security QA

Playwright Chromium rendered the staff Layout and Account & security page at `/app/account-security` and the employee Sign-in & security page at `/security`, using the pinned Clerk UI and a development test identity. The staff API response was stubbed and device locations were replaced with demo values. No extra height was added inside Clerk.

## Full-page captures

The staff Layout main was expanded for the capture so Playwright could show its full scroll range in a single image. The scroll checks used the original viewport and layout before that capture-only change. The footer labeled Development mode is part of Clerk’s development UI.

| Page | Viewport | Security, closed | Security, open | Profile, closed | Profile, open | Account menu |
| --- | --- | --- | --- | --- | --- | --- |
| Staff | 390×844 | [Closed](staff-390-security-closed.webp) | [Open](staff-390-security-open.webp) | [Closed](staff-390-profile-closed.webp) | [Open](staff-390-profile-open.webp) | [Menu](staff-390-menu.webp) |
| Staff | 1440×900 | [Closed](staff-1440-security-closed.webp) | [Open](staff-1440-security-open.webp) | [Closed](staff-1440-profile-closed.webp) | [Open](staff-1440-profile-open.webp) | — |
| Employee | 390×844 | [Closed](employee-390-security-closed.webp) | [Open](employee-390-security-open.webp) | [Closed](employee-390-profile-closed.webp) | [Open](employee-390-profile-open.webp) | [Menu](employee-390-menu.webp) |
| Employee | 1440×900 | [Closed](employee-1440-security-closed.webp) | [Open](employee-1440-security-open.webp) | [Closed](employee-1440-profile-closed.webp) | [Open](employee-1440-profile-open.webp) | — |

## Scroll measurements

The table shows the vertical offset in CSS pixels after attempting to scroll both page containers to the end. The offsets for the Clerk card, its scroll box, and its page pane were all zero in every case. The card’s bottom edge was visible at the end of each page. The Account menu received pointer input and switched between Security and Profile at 390px on both pages.

| Page | Width | Tab | Guide | Layout main | Document |
| --- | --- | --- | --- | ---: | ---: |
| Staff | 390 | Security | Closed | 800 | 0 |
| Staff | 390 | Security | Open | 1021 | 0 |
| Staff | 390 | Profile | Closed | 94 | 0 |
| Staff | 390 | Profile | Open | 315 | 0 |
| Staff | 1440 | Security | Closed | 490 | 0 |
| Staff | 1440 | Security | Open | 605 | 0 |
| Staff | 1440 | Profile | Closed | 0 | 0 |
| Staff | 1440 | Profile | Open | 0 | 0 |
| Employee | 390 | Security | Closed | 0 | 998 |
| Employee | 390 | Security | Open | 0 | 1291 |
| Employee | 390 | Profile | Closed | 0 | 55 |
| Employee | 390 | Profile | Open | 0 | 348 |
| Employee | 1440 | Security | Closed | 0 | 515 |
| Employee | 1440 | Security | Open | 0 | 660 |
| Employee | 1440 | Profile | Closed | 0 | 0 |
| Employee | 1440 | Profile | Open | 0 | 0 |

At 1440px the staff guide and card both ran from x=261 to x=1179. The desktop card edge fell about 30 CSS pixels below the final Clerk row, including Clerk’s normal bottom padding.
