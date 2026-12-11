# Client Password and Email Policy + Security Training Record (WISP Gap G-11)

**Status:** **DRAFT for Cornerstone's CPA / Qualified Individual and counsel review** (not yet adopted).
**Date:** December 6, 2026.
**Covers:** Cornerstone Accounting and Business Management staff, Shimizu Technology personnel, and client-facing guidance for Cornerstone Payroll.
**Related docs:** [WISP Platform Security Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) (§3.1, §11, §12 G-11) · [Guam Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) (Q6, Q8, Part 5) · [Technical Recovery Drill Runbook](../runbooks/RECOVERY_DRILL.md) (§7–8)

This is an operational policy draft, not legal advice. Once Cornerstone's CPA / Qualified Individual and Shimizu Technology's Qualified Individual adopt it (and counsel reviews any client-facing notices), it closes WISP Gap G-11.

---

## 1. Client password and credential rules

Cornerstone Payroll has **no database column** for client bank, EFTPS, GuamTax, or other agency passwords (`api/db/schema.rb`; [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §3.1). Because the software does not technically block someone from typing a password into a free-text note or portal message, every staff member must follow these rules:

1. **Never put passwords in Cornerstone Payroll:** Do not type, paste, or upload client bank logins, EFTPS passwords/PINs, GuamTax logins, SSA BSO credentials, or email passwords into Payroll employee notes, client notes, portal messages, file uploads, or support tickets.
2. **Never send or request passwords by email, text, or chat:** Do not email or text client agency/bank passwords, Payroll passwords, two-step verification codes, or single-use backup codes (remediating the email-exchange risk flagged in [Guam Legal Compliance Research](../GUAM_PAYROLL_HR_LEGAL_COMPLIANCE_RESEARCH_2026-11-19.md) Part 5, "Logins and passwords"). If a client emails a password unprompted, move it into the firm password manager (or ask the client to reset it after secure handoff), delete the email, and remind the client not to email passwords.
3. **Store agency credentials in an MFA-protected password manager:** Keep authorized client EFTPS, GuamTax, and SSA BSO logins only in Cornerstone's MFA-protected firm password manager (`docs/runbooks/RECOVERY_DRILL.md` §7), scoped to staff who need them — never in spreadsheets, Word documents, sticky notes, or email folders. Where agencies offer firm-level processor or reporting-agent access (such as a GuamTax payroll processor account or IRS Form 8655), review transition options with Cornerstone's CPA / Qualified Individual and counsel (research Part 4A/4B).
4. **Never ask employees for personal account passwords:** Guam's Right to Privacy in the Workplace Act (22 GCA § 3501) prohibits employers from asking employees or applicants for personal email or social-media passwords (research Q6 `[Confirmed]`).

---

## 2. How to share sensitive files and payroll information

1. **Use the authenticated Payroll portal first:** Exchange timesheets, W-4/W-9 forms, payroll registers, pay stubs, and year-end forms through Cornerstone Payroll's authenticated portal (**Documents** / file requests). Uploaded and generated files are stored in private Cloudflare R2 storage and delivered only through authenticated API endpoints or short-lived signed URLs (`api/app/services/r2_storage_service.rb:183-193`).
2. **No sensitive data in email bodies:** Never include full SSNs, EINs (for individuals/contractors), bank routing/account numbers, dates of birth, or employee pay amounts in email text. This matches the platform's own email design (`api/app/services/employee_documents/tax_form_notice.rb:19,147-160`; `api/app/services/employee_links/activation_notice_email.rb:8`).
3. **Emergency encrypted-file fallback:** If a sensitive file must be sent outside the portal (for example, during an authorized payday/filing fallback under `docs/runbooks/RECOVERY_DRILL.md` §8):
   - Encrypt the file (for example, password-protected PDF or AES-256 ZIP) before sending.
   - Share the file password over a **separate channel** (phone call or in person — never in the same email thread or text chain).
   - Confirm receipt, archive the file in restricted storage, and delete the email copy from Sent/Inbox when no longer needed.
4. **Double-check recipients:** Verify the recipient's exact email address before sending any client message, especially when auto-complete suggests similar names or shared inboxes (see also the platform's shared-inbox checks in `api/app/services/employee_contact_hygiene/`).

---

## 3. Phishing and "Is this really from us?" guidance

Share this plain-language checklist with Cornerstone staff, client admins, and employees.

### What Cornerstone and Shimizu Technology will NEVER ask for

- Your Payroll password, email password, SMS verification code, authenticator code, or backup codes — by email, text, or phone.
- A client's bank, EFTPS, or GuamTax password sent over email or typed into a Payroll message.
- A direct-deposit or bank-account change submitted only by email or text (note: employee bank changes are locked off in Milestone 4, `api/app/services/company_features.rb:9,170`; any real bank change requires out-of-band employer verification, research Q8).
- An urgent wire transfer, off-cycle payroll check, or W-2 bulk export requested solely by email without a callback to a known phone number on file.

### How to verify ("Is this really from us?")

1. **Check the exact web address before signing in:**
   - Staff and client portal: `https://payroll.shimizu-technology.com`
   - Employee app: `https://<company>.shimizu-technology.com` (for example, `https://mosas.shimizu-technology.com`)
   - Watch for lookalike domains: Shimizu Technology's domain has a hyphen (`shimizu-technology.com`; `shimizutechnology.com` is not ours).
2. **Know what real notices look like:**
   - Official W-2GU availability emails use the subject line `IMPORTANT TAX RETURN DOCUMENT AVAILABLE`, show **no** SSNs or dollar amounts, and link only to the employer's `.shimizu-technology.com` address (`api/app/services/employee_documents/tax_form_notice.rb:19,147-160`).
   - Two-step sign-in resets require a live out-of-band identity check (in person or callback to a phone number already on file — never email or text alone, `api/app/services/two_step_sign_in_reset.rb`, [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §6.2).
3. **Report suspicious requests immediately:**
   - **Whenever anything looks off** — an unexpected password reset, an SMS two-step code you did not trigger, a spoofed email claiming to be from Cornerstone, Shimizu Technology, Clerk, IRS/DRT, or a client owner asking for W-2s or bank changes — **stop**: do not click links, do not download attachments, and do not reply.
   - Report it right away by phone or verified in-person/direct channel to **Cornerstone's CPA / Qualified Individual** and **Shimizu Technology's Qualified Individual**. If an account or link may have been touched, follow [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §10 (Sign out everywhere, reset two-step sign-in, or revoke the employee link immediately).

---

## 4. Annual security training program (16 CFR 314.4(e))

Both organizations maintain annual documented security training:

- **Cornerstone staff:** Annual training covering IRS Pubs 4557, 5708 (WISP), 5709, and 5417 (scheduled March 2026 — Cornerstone's CPA / Qualified Individual to confirm completion and annual repeat month in [WISP Addendum](WISP_PLATFORM_SECURITY_ADDENDUM_2026-12-11.md) §13), plus this policy (client passwords, secure file sharing, phishing/impersonation, out-of-band MFA reset checks, and breach reporting).
- **Shimizu Technology personnel:** Annual developer and operator security training covering FTC Safeguards Rule / Guam breach duties (9 GCA § 48.30), secure coding and OWASP web/API risks, key/credential handling ([G-3](G3_KEY_AND_CREDENTIAL_PROCEDURE_DRAFT.md)), developer-machine data rules ([G-14](G14_PRODUCTION_DATA_ON_DEVELOPER_MACHINES_DRAFT.md)), phishing resistance, and incident/recovery runbooks.
- **Timing:** Required during onboarding before production access is granted, annually thereafter, and after any material security incident or policy update.

---

## 5. Annual security training record template

Store completed records in the **private WISP evidence folder** (never commit personal employee/staff names or contact details to Git).

```markdown
# Annual Security Training Record — [YYYY]

- **Organization:** [Cornerstone Accounting and Business Management / Shimizu Technology]
- **Qualified Individual:** [Name / role]
- **Training cycle / date(s):** [YYYY-MM-DD]
- **Next annual renewal due:** [Month YYYY]

## Topics covered (check all completed)
- [ ] WISP overview and Qualified Individual contact / escalation path
- [ ] IRS Pubs 4557, 5708, 5709, 5417 (tax & payroll data safeguards)
- [ ] Prohibition on client passwords in Payroll, email, text, or chat
- [ ] Secure file sharing (authenticated portal vs. encrypted fallback)
- [ ] Phishing, business email compromise (W-2 / direct-deposit scams), and "Is this really from us?" verification
- [ ] Mandatory two-step sign-in (MFA) and out-of-band verification for MFA resets
- [ ] Incident detection and immediate reporting (9 GCA § 48.30 / 16 CFR 314.4(j))
- [ ] Developer/operator addendum (Shimizu Technology only): key handling (G-3), access reviews (G-9), local data rules (G-14), secure coding

## Attendance and acknowledgment
| Person (stored privately only) | Role | Date completed | Materials / quiz verified? | Acknowledgment signature / initials |
|---|---|---|---|---|
| | | YYYY-MM-DD | [ ] Yes | |
| | | YYYY-MM-DD | [ ] Yes | |
| | | YYYY-MM-DD | [ ] Yes | |

## Qualified Individual sign-off
- **Name / Role:** ______________________  **Signature:** ______________________  **Date:** __________
```
