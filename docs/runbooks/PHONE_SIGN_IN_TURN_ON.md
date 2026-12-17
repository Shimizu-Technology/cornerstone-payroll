# Turning on phone sign-in

> **Not ready. Don't start this in production.** The Dec 17, 2026 rehearsal found that an employee with no email can't finish phone sign-up, and that Clerk resets such an account's password by text (`docs/EMPLOYEE_APP_PHONE_SIGN_IN.md` §14). Step 0 has to pass first. Steps 2 to 4 describe the current design and need rechecking once the fix is chosen.

Phone sign-in lets an employee with no email use the employee app: printed code, phone number and password, then a text code. It is off for every company until staff turn it on. The Clerk settings apply to **everyone**, not one company; only the company setting is per company.

## 0. Before touching production

- [ ] The §14 design choice is made, built and merged.
- [ ] On the **development** instance, with step 2 applied, `python3 -I scripts/clerk_phone_password_probe.py --create` (**without** `--with-email`) shows `reserve for second factor: 200` and refuses `reset prepare (reset_password_phone_code)`. If the fix changes what Payroll creates, change the probe to match and agree what counts as a pass.
- [ ] Every case in §14 passes on a local copy, including sign out and in, a wrong code, the 1-hour window, and Replace phone login then signing up again.
- [ ] **Cost and reach confirmed with Clerk.** Its allowlist page showed Guam at **$0.10 a text** (United States $0.01) on Dec 17, 2026. One sign-in a week is about $0.43 per employee a month, about $17 for 40 people. Northern Mariana Islands wasn't listed: get Clerk's answer on +1 670, or set `PHONE_SIGN_IN_REGIONS=US,GU` on the API so those numbers are refused at sign-up.
- [ ] Production has `REQUIRE_MFA=true`. Phone sign-up stays off without it.
- [ ] The owner has approved the production change.

## 1. Pre-check: unreserved phones (hard gate)

Once phone sign-in is on, anyone with a phone that isn't reserved for two-step sign-in may have their password reset by text. Check every Clerk user first. This only reads; it prints counts and Clerk user IDs, no names or numbers. Run it with Ruby where the production `CLERK_SECRET_KEY` is already set; don't paste the key anywhere.

```ruby
require "net/http"; require "json"
users = []; offset = 0
Net::HTTP.start("api.clerk.com", 443, use_ssl: true) do |http|
  loop do
    res = http.get("/v1/users?limit=500&offset=#{offset}&order_by=%2Bcreated_at", "Authorization" => "Bearer #{ENV.fetch("CLERK_SECRET_KEY")}")
    abort "Clerk answered HTTP #{res.code}; the check did NOT run." unless res.code == "200"
    page = JSON.parse(res.body); users.concat(page); offset += page.size
    break if page.size < 500
  end
end
open = users.select { |u| u["phone_numbers"].any? { |p| !p["reserved_for_second_factor"] } }
puts "users checked: #{users.size}", "with any phone: #{users.count { |u| u["phone_numbers"].any? }}", "with an unreserved phone: #{open.size}"
puts open.map { |u| u["id"] }
```

Go on only if it says `with an unreserved phone: 0`. Otherwise, for each ID, have the person set up text codes as their two-step method (which reserves the phone) or remove the phone, then run it again. If it stops with "did NOT run", nothing was checked.

Run it again right after step 2, since someone may have added a phone in between, and at each MFA evidence review.

## 2. Clerk dashboard, in this order

Choose the Cornerstone Payroll app and the **Production** instance. Write down each setting before changing it; rollback uses that record.

1. **Restrictions → Access mode:** confirm **Invite-only**. Stop if it isn't.
2. **User & authentication → Password:** confirm it is on.
3. **Multi-factor:** confirm **SMS verification code**, **Authenticator application**, **Backup codes** and **Require multi-factor authentication** are on.
4. **Phone → Manage allowlist settings:** confirm United States and Guam are selected, plus Northern Mariana Islands if Clerk offers it.
5. **Email → Require email address:** **off**. Email stays on as a way to sign in.
6. **Phone → Sign-in with phone:** **on**, and in the same save **SMS verification code** (under sign-in) **off** and **Require phone** off. Sign-up with phone comes on with it; leave it.
7. Reload the page and confirm each value. Never leave SMS verification code on as a sign-in method: a text code alone would then be a first step.

Then check, before turning on any company:

- A staff user and an email employee can sign in as before. Everyone's sign-in form now has a **Use phone** link; tell staff to expect it.
- The step 1 check still finds no unreserved phones.

## 3. Turn it on for one company

1. Pick one company that isn't a demo and already uses the employee app.
2. Open the company's **Operating profile**, turn on **Employees can sign in with a phone number**, and save.
3. With one employee in person, print a sign-up code from their **Employee app** panel. They choose **Use my phone number instead**, sign in with the number and password, and enter the text code. They have 1 hour to finish; after that they start again with the same checks.
4. Confirm the panel shows **Signs in with phone ending** and the right last 4 digits, and that they can sign out and back in.
5. Watch the audit log for `mfa_required_denied` from phone logins, and Clerk's SMS usage, for a week before adding a company.

## 4. Roll back

**Stop new phone sign-ups (one company):** turn the company setting off. Phone logins that already exist **keep working**.

**Stop all phone sign-in (every company):**

1. Turn the setting off for every company that has it.
2. In Clerk, turn **Phone → Sign-in with phone** off. Payroll then refuses every phone login, within about 2 minutes (it remembers a passing settings check that long). Email users and text codes as a second step aren't affected.
3. Put the other settings back as recorded. Before turning **Require email address** back on, check that no phone-only Clerk users remain; how Clerk treats them then hasn't been tested.
4. Sign in as a staff user and an email employee to confirm.

Employees who had phone logins need another way to see their pay until they're set up again, so tell their manager first.

**One employee's phone is lost or compromised:** an organization admin uses **Replace phone login** in the Employee app panel after checking who the person is in person.
