# Employee App Terms of Use (Final — Version 2026-12-11)

- **Model:** `EmployeeTermsVersion` (`api/app/models/employee_terms_version.rb`)
- **Version:** `2026-12-11` (≤ 80 chars, unique)
- **Effective Date:** December 11, 2026
- **Status upon activation:** `approved` (current production row remains unchanged until the operator runs `employee_terms:publish`)
- **Served HTML file:** [`web/deploy/employee/legal/employee-terms-2026-12-11.html`](../../../web/deploy/employee/legal/employee-terms-2026-12-11.html)
- **Root-relative URL:** `/legal/employee-terms-2026-12-11.html` (friendly route `/terms`)
- **Companion Privacy Notice URL:** `/legal/employee-privacy-2026-12-11.html` (friendly route `/privacy`)

### Activation Command (run only after deploying the employee site)

```bash
cd api && \
VERSION=2026-12-11 \
STATUS=approved \
TERMS_URL=/legal/employee-terms-2026-12-11.html \
PRIVACY_URL=/legal/employee-privacy-2026-12-11.html \
TERMS_FILE=../web/deploy/employee/legal/employee-terms-2026-12-11.html \
bundle exec rails employee_terms:publish
```

> Verify after Netlify deploy that the SHA-256 hash of `https://<tenant>.shimizu-technology.com/legal/employee-terms-2026-12-11.html` matches `shasum -a 256 web/deploy/employee/legal/employee-terms-2026-12-11.html`.

---

## Final Text (mirrors `employee-terms-2026-12-11.html`)

### Employee App Terms of Use
**Version 2026-12-11 · Effective date December 11, 2026**

#### Who can use the app
The Cornerstone Payroll employee app is for employees whose employer invites them to view their own payroll records. Your employer owns and controls your payroll records. Cornerstone Accounting and Business Management ("Cornerstone") provides payroll services to your employer, and Shimizu Technology builds and operates the platform as a service provider. In these terms, "we" and "us" mean Shimizu Technology acting as platform operator on behalf of your employer and Cornerstone; references to "your employer" or "Cornerstone" identify their respective responsibilities.

These terms govern your use of the employee app. They do not create, change, or guarantee an employment contract, pay rate, or employment term.

#### Your payroll records and access
Depending on what your employer enables, you can view and download available pay stubs (including corrected stubs and earlier payroll history uploaded by your employer) and Form W-2GU copies (Copies B and C). You may freely download, save, and print any PDF posted to your account.

If more than one employer using Cornerstone Payroll links your account, select the employer whose records you want to view. Each employer independently controls access to its own records. After your employment ends, your former employer may provide read-only access for a limited period (two years by default), and posted Form W-2GU copies remain available through at least October 15 of the year following the tax year. Ask your employer or Cornerstone if you need copies after app access ends.

You cannot add or change direct-deposit bank accounts in the employee app. The app shows your payment method read-only; ask your employer if you want to change how you are paid.

#### Account setup, two-step sign-in, and security
To activate your account, you must use a personal email address (not a shared work or family inbox), verify your date of birth and the last four digits of your Social Security number using your email invite link or a one-time printed sign-up code issued by Cornerstone staff, and set up mandatory two-step sign-in.

Keep your sign-in credentials, verification codes, and single-use backup codes private, and sign out on shared devices. Protected actions—such as updating contact details, submitting a home-address change, linking an employer record, or recording electronic-delivery consent—require a fresh second-factor confirmation within 10 minutes. Tell your employer or Cornerstone immediately if you believe someone else accessed your account.

Do not use the app to view or attempt to access anyone else's records, bypass security controls, share your sign-in with another person, or interfere with the service.

#### Contact details and address changes
In My info, you can update your mobile phone number, verify a new personal email address by code, and manage up to five emergency contacts. Requests to change your home mailing address are sent to an authorized manager at your employer for review and approval (nobody can approve their own address change). Keep your contact details accurate so pay notices and tax forms reach you. To correct your legal name or Social Security number, ask your manager to connect you with Cornerstone—never send a full Social Security number or bank account number by ordinary email.

#### Paper delivery, electronic consents, and security text messages
Accepting these terms does not enroll you in electronic-only delivery of pay statements or Form W-2GU. Paper pay statements and paper Form W-2GUs continue during the pilot. If your employer later offers electronic-only delivery, you will be asked separately for pay statements and Form W-2GU after reading a dedicated disclosure, and you may decline or withdraw consent at any time at no charge.

**Account security text messages:** If you enroll a mobile phone number for two-step sign-in, our sign-in provider (Clerk) sends one-time security verification codes by SMS to that number when you sign in or confirm sensitive actions. Standard carrier message and data rates may apply. If you prefer not to receive SMS codes, you can switch your second step to an authenticator app in your account security settings at any time. Cornerstone Payroll does not send payroll, shift, schedule, or marketing text messages today; any future non-security text messages would require your separate opt-in consent.

#### Availability, support, and privacy
Scheduled maintenance, internet issues, security holds, or changes to your employer's settings can temporarily make the app unavailable. For help with sign-in, pay amounts, or payroll records, contact the people listed in Help or ask your manager; your employer can coordinate with Cornerstone when needed. The Employee Privacy Notice (`/privacy`) explains how your information is handled and how authorized Cornerstone staff may use a logged, time-limited, view-only support session to troubleshoot problems.

#### Changes to these terms and governing law
These terms are governed by the laws of Guam. We may update these terms by posting a new version with a new version number and effective date. When the app asks you to accept terms at sign-up, account linking, or reactivation, it shows the current version and records the version and cryptographic digest you accept.
