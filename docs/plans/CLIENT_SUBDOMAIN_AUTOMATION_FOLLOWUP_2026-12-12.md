# Follow-up: set up a client's web address from the app

**Status:** future goal, not scheduled. Leon asked for it on December 12, 2026, after the MoSa's go-live demo.
**Today:** turning on **Company web address** (Turn employee app on or off) only sets `subdomain_enabled`. Shimizu Technology then sets up DNS, the Netlify alias and Clerk by hand, following [Activate a client employee subdomain](../CLIENT_SUBDOMAIN_ACTIVATION.md). Until `<slug>.shimizu-technology.com` actually opens the employee app, `EmployeeLinks::SubdomainReadiness` keeps invites and emails on the main employee app address, and the switch page says "Not live yet".

## Goal

Turning the address on does the whole setup, with no hand steps:

1. **DNS.** Create the DNS-only (grey cloud) CNAME for `<slug>.shimizu-technology.com` to the employee Netlify site's target through the Cloudflare DNS API. Remove it when the address is turned off or the slug is retired.
2. **Netlify alias.** Add the hostname as a domain alias on the employee Netlify site. Reuse `WebsitePublisher::Netlify#attach_domain`, which already adds an alias to a site's `domain_aliases` and handles a race with another request.
3. **HTTPS.** Wait for Netlify to issue the certificate. Reuse the polling in `WebsiteDomainVerifier.poll_ssl!` and `WebsiteDomainSslJob`, which already check every few minutes until the certificate is issued, fails or the claim expires.
4. **Clerk.** Add the exact hostname to Clerk's **Allowed subdomains** through the Clerk Backend API, and remove it on turn-off. Keep `payroll.shimizu-technology.com` on the list.
5. **Confirm.** Mark the address live when `SubdomainReadiness` sees the employee app over HTTPS, then tell the staff member who turned it on.

## What to reuse from the Website module

| Need | Website module piece |
|---|---|
| Ownership and DNS checks, run without holding a database connection | `WebsiteDomainVerifier` (`check!`) |
| Netlify alias | `WebsitePublisher::Netlify#attach_domain` |
| Certificate polling | `WebsiteDomainVerifier.poll_ssl!`, `WebsiteDomainSslJob` |
| A fake host for tests | `WebsitePublisher::Memory` |

The subdomain case is simpler than a client's own domain: the root domain is ours, so there's no TXT ownership record to prove.

## Before building

- Cloudflare and Clerk API tokens with the smallest scope that works (one DNS zone; Clerk instance settings), kept in Render and never in the repo.
- Turn-off and slug-rename paths that undo each step in the reverse order the runbook gives (Clerk, DNS, then the Netlify alias).
- Leon's approval for each production vendor change while it's being tested (see `application-qa`, "Outside-service dashboards").
