# Employee Privacy Notice (Final — Version 2026-12-15)

- **Model:** Paired with `EmployeeTermsVersion` (`api/app/models/employee_terms_version.rb`)
- **Version:** `2026-12-15`
- **Effective Date:** December 15, 2026
- **Supersedes:** [`Version 2026-12-13`](employee-privacy-2026-12-13.md). Adds disclosure of optional phone clock-in location checks when enabled by the employer. Earlier versions (`2026-12-13` and `2026-12-11`) stay live at their own URLs so recorded `EmployeeTermsVersion` acceptances remain intact until `2026-12-15` is published via `employee_terms:publish`.
- **Status upon activation:** `approved`
- **Served HTML file:** [`web/deploy/employee/legal/employee-privacy-2026-12-15.html`](../../../web/deploy/employee/legal/employee-privacy-2026-12-15.html)
- **Root-relative URL:** `/legal/employee-privacy-2026-12-15.html` (friendly route `/privacy`)

---

## Final Text (mirrors `employee-privacy-2026-12-15.html`)

### Employee Privacy Notice
**Version 2026-12-15 · Effective date December 15, 2026**

#### Who is responsible for your information
Your employer owns and controls your payroll records. Cornerstone Accounting and Business Management ("Cornerstone") processes payroll and prepares tax statements on your employer's behalf. Shimizu Technology builds and operates the Cornerstone Payroll platform as a service provider for Cornerstone and your employer. In this notice, "we" and "us" mean Shimizu Technology acting as platform operator for your employer and Cornerstone. If you link more than one employer to your login, each employer controls access only to its own records.

#### Information we hold and collect
**Payroll records supplied by your employer and Cornerstone:** your legal name, home mailing address, phone number, email address, date of birth, Social Security number, job and employment status, hours worked, pay rates, earnings, deductions, tax withholding elections, payment method (direct deposit or check), pay stubs (including earlier historical stubs uploaded by your employer), and Form W-2GU copies. Where your Social Security number appears in the employee app, only the last four digits are shown. Bank account numbers are not displayed or editable in the employee app.

**Account and activity records created by the employee app:** your sign-in email, authentication credentials and two-step sign-in settings (including a mobile phone number if you enroll SMS verification codes), verified personal email and mobile number, up to five emergency contacts you enter (visible to your employer), home-address change requests and manager approvals, accepted Terms versions, separate electronic-delivery consent choices when offered, and security audit logs recording sign-ins, page views, PDF downloads, profile edits, IP address, and browser details.

**Phone clock-in location checks:** When your employer enables phone clock-in location checks, we use your location at clock-in to verify your work site. We retain the check result, decision, site, distance, radius, reported accuracy and check time. We do not retain your precise coordinates or continuously track your location.

**Retention and access for location-check records:** Both successful and blocked clock-in location-check records (pass or fail outcome, decision, matched site, distance, radius, reported accuracy, and check time—never raw GPS coordinates) are retained with your employer's timekeeping and audit records for the statutory payroll recordkeeping period (at least six years under Guam labor recordkeeping rules, or longer if required by law or legal hold). The app shows you the immediate outcome when you clock in (whether your clock-in succeeded or was blocked). Stored location-check records are accessible to your employer's authorized supervisors or managers reviewing assigned workers, your employer's authorized timekeeping and payroll administrators, Cornerstone, and Shimizu Technology support personnel when troubleshooting or maintaining the platform; you may request copies of your stored records through your employer.

#### How we use your information
Your employer and Cornerstone use the platform to run payroll and prepare your pay stubs and Form W-2GU copies. We use your information to operate the employee app, display and deliver those documents to you, send account and document availability emails (which never contain dollar amounts or Social Security numbers), verify your identity, enforce mandatory two-step sign-in, prevent unauthorized access or fraud, troubleshoot support requests, and support your employer's and Cornerstone's compliance with Guam and federal tax and labor laws.

We do not sell your personal information, we do not use it for advertising, and we do not use your payroll or employee-app data to train artificial-intelligence models.

#### Who can see your information and where it is stored
Access is limited to authorized personnel at your employer (who hold manager or read-only viewer permissions), Cornerstone, and Shimizu Technology as needed for payroll, security, support, or platform operation. Payroll and tax information is also shared with government agencies—such as the Guam Department of Revenue and Taxation, the Internal Revenue Service, the Social Security Administration, or the Guam Department of Labor—when required for tax filings or by law.

**Service providers and data locations:** Shimizu Technology uses vetted infrastructure providers, each receiving only the data needed for its role:

- **Render** (United States, Oregon): runs the application servers and employee API.
- **Neon** (United States, Oregon): hosts the PostgreSQL database with company-level row isolation.
- **Amazon Web Services (AWS)** (United States): stores encrypted backup copies of uploaded documents and generated PDFs in Oregon and runs non-PII uptime checks.
- **Cloudflare** (United States or other countries): provides DNS, network security, and private file storage for generated pay stubs, tax forms, and documents.
- **Netlify** (United States or other countries): hosts the static website files your browser loads.
- **Clerk** (United States or other countries): handles sign-in, invitations, sessions, and mandatory two-step verification (including SMS verification codes to Guam numbers, authenticator app, passkeys, and backup codes).
- **Resend** (United States or other countries): delivers transactional emails such as invitations and tax-form or corrected-stub notices.
- **Google** (United States or other countries): supports optional "Sign in with Google" if you choose it and serves web fonts.
- **PostHog** (United States): optional privacy-scrubbed anonymous usage analytics, only when enabled.
- **Sentry** (United States): optional technical error reporting to diagnose software bugs, only when enabled.

Because our application servers, primary database, and document backups are hosted in the United States (Oregon) and other service providers operate in the United States or other countries, your information is stored and processed outside Guam.

#### Support sessions ("Sign in as")
To investigate a problem you report, authorized Cornerstone super-administrators with support-view permission can open a time-limited, view-only support session to see the employee app as you see it. Starting a support session requires a fresh two-step security check and a written reason, lasts at most 30 minutes, shows a persistent "View only" banner, technically blocks all edits or submissions, turns off analytics and frontend error capture during the session, and is recorded in our audit log and in your employer's Support access log.

If acting-for-user support is ever added in the future, it will require your employer to enable it, record who acted for you, and notify you. Even then, staff will remain blocked from accepting terms, giving or withdrawing delivery consents, signing tax or onboarding forms, or changing banking or sign-in security settings on your behalf.

#### Product analytics and error tracking
**Product analytics (PostHog):** When enabled for the employee app, PostHog collects anonymous device-level usage events using a random browser identifier never linked to your name, email, employer, or user account. Route paths remove IDs and employer subdomains, page text and form inputs are masked, session recordings are off, IP addresses are discarded, and browser Do Not Track and Global Privacy Control signals are honored. Analytics are always disabled during support sessions and assisted tax-form signing.

**Error tracking (Sentry):** When enabled, Sentry receives scrubbed technical error reports to help fix crashes. IP address storage is turned off, sensitive payroll and identity fields are scrubbed before sending, and frontend error capture is disabled during support sessions and assisted tax-form signing. Sign-in and security audit logs are maintained separately.

#### Security, breach notification, and retention
We protect your records using HTTPS encryption in transit, field-level encryption in the database for Social Security numbers, bank account numbers, and sensitive tokens, database-level row separation between employers, mandatory two-step sign-in with 10-minute re-verification for sensitive actions, role-based access controls, and tamper-resistant audit logs.

No system is completely immune to risk. If a security incident compromises unencrypted personal information, Shimizu Technology notifies Cornerstone and your employer as soon as practicable under Guam law (9 GCA § 48.30(c)), and the responsible parties notify affected Guam residents without unreasonable delay (9 GCA § 48.30(a)) and federal authorities when required (16 CFR 314.4(j)).

Payroll and pay-statement records are retained for at least six years to satisfy Guam labor recordkeeping rules (17 GAR § 4104(b); 22 GCA § 3212(a)) and at least four years for employment tax records under IRS rules, or longer if required by law or legal hold. Terminated employees retain read-only access for the period set by their employer (two years by default for pay stubs, and at least through October 15 of the following year for posted Form W-2GUs; profile information access ends at the employer's original cutoff). Ending app access does not delete required archival payroll records.

#### View or correct your information
In My info, you can update your mobile phone number, personal email (with code verification), and emergency contacts, or submit a home-address change for your employer to approve. To correct your legal name or Social Security number, ask your manager to connect you with Cornerstone. Do not send a full Social Security number or bank account number by ordinary email.

#### Electronic delivery, text messages, and contact details
Pay statements and Form W-2GU each have a separate opt-in consent when electronic-only delivery is offered, and paper copies continue during the pilot. If you enroll a mobile phone number for two-step sign-in, Clerk sends one-time SMS verification codes to that number (standard carrier rates may apply); you can switch to an authenticator app in your account security settings instead. Cornerstone Payroll does not send payroll, schedule, or marketing text messages today.

For questions or requests about your payroll records or privacy, contact the people listed in Help or ask your manager. Your employer can connect you with Cornerstone Accounting and Business Management (671-482-8671) when needed. For technical platform questions, Shimizu Technology's published support contact is `support@shimizu-technology.com` (671-483-0219). We post updates to this notice here with a new version number and effective date.
