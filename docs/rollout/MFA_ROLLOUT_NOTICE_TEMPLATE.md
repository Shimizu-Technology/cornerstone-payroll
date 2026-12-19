# Two-step sign-in notices (templates)

Two-step sign-in is required for everyone once it's turned on: Cornerstone staff, client users and employees. Send each group its version at least 48 hours before the switch. See [MFA_ROLLOUT_RUNBOOK.md](MFA_ROLLOUT_RUNBOOK.md).

- **Version A** goes to Cornerstone staff and client users (and dual-role users).
- **Version B** goes to employees of each company whose employee app is on, through that company's usual channel (or the employee app's email), with the company's name in it.

Replace every `[PLACEHOLDER]`. Keep it as plain text so it reads well on a phone. Before sending, open the account link on a test account and check that it works (runbook, Step 5).

---

## Version A: staff and client users

**Subject:** Action needed by [DATE]: set up two-step sign-in for Cornerstone Payroll

Hi [FIRST NAME],

On **[DATE]** we're adding a second step to signing in to Cornerstone Payroll. After your password (or Google sign-in), you'll enter a code texted to your phone. Once text codes are set up, you can also add a passkey (Face ID, Touch ID, Windows Hello, or fingerprint) so you don't need a text each time.

**Why:** Payroll holds pay, bank and tax details. A password alone isn't enough to protect that. The second step stops someone who has only your password.

**What you need:** your mobile phone (able to receive text messages) and about 3 minutes. You don't need to install any extra app, and you can do this today.

### Set it up

**1. Open your account settings.** Sign in to Cornerstone Payroll as you do today, then open **Account & security**. Or go straight to:
[ACCOUNT LINK]

**2. Add your mobile number for text codes.** Tap **Security**, then **Two-step verification** (or **Add two-step verification**), choose **SMS code** (text message), and enter your mobile number.

**3. Enter the texted code.** Type the code sent to your phone and tap **Continue**.

**4. Save your backup codes. Don't skip this.** You'll see a list of backup codes. Each works once if you ever lose your phone. Do one of these now:
- Save them in your password manager, or
- Write them down and keep them somewhere safe, **not** on the same phone.

Tap **Finish**.

**5. (Optional) Add a passkey to skip the text next time.** Now that text codes are set up, stay under **Security**, select **Passkeys**, and add a passkey using Face ID, Touch ID, Windows Hello, or your fingerprint. Set up text codes **first** — a passkey by itself doesn't satisfy two-step sign-in.

**6. Try it.** Sign out, then sign in again using your texted code (or your passkey if you added one). If you get in, you're done.

### What changes after [DATE]

- Each time you sign in on a new browser or after you sign out, you'll enter a code texted to your phone — or use your passkey if you added one.
- If you haven't set it up yet, sign-in will ask you to set it up before you continue: follow steps 2 to 4 above. If you see a screen titled **"Set up two-step sign-in"** instead, tap **Open account settings**, do the same, then select **Check verification** (or **Sign out and sign back in**).
- Before some changes (like turning on a company's employee app), you'll be asked to confirm with a fresh text code or passkey.
- If you open Payroll with an old sign-in that predates [DATE], you may see that screen on your next click. Anything you hadn't saved may be lost, so save your work before then.

### If something goes wrong

- **Lost or new phone:** sign in with your password, choose **Use another method**, and enter one backup code. Then update your mobile number for text codes and make new backup codes.
- **No backup codes and no phone:** contact us (or ask your Cornerstone administrator). We'll check it's really you and reset your two-step sign-in so you can set it up again.
- **Text didn't arrive:** check cell reception, confirm your mobile number, and tap **Resend code** after a minute. (If you prefer not to use texts, an optional authenticator app is also available under **Two-step verification**.)
- **Anything else:** contact **[SUPPORT NAME]** at **[SUPPORT EMAIL OR PHONE]**, **[SUPPORT HOURS, e.g. weekends included during [DATE]]**.

We will never ask you for your verification code or backup codes by text, email or phone. If someone does, don't share them and tell us.

Thank you for helping keep everyone's pay information safe.

[SENDER NAME]
[ROLE], [ORGANIZATION]

---

## Version B: employees

**Subject:** Set up a second sign-in step for your [COMPANY NAME] pay app by [DATE]

Hi [FIRST NAME],

On **[DATE]**, the app where you see your pay stubs and tax forms from **[COMPANY NAME]** will ask for a second step when you sign in: a code texted to your phone after your password, Google or emailed code. Once text codes are set up, you can also add a passkey (Face ID, Touch ID, Windows Hello, or fingerprint) so you don't need a text each time.

**Why:** your pay stubs and W-2 show private details. The second step stops someone who only has your password.

**What you need:** your mobile phone and about 3 minutes. No extra app needed. You can do it today.

**1. In the pay app,** sign in as usual, then tap **My info**, then **Sign-in & security**.

**2. Tap Security, then Two-step verification, then SMS code (text message).** Enter your mobile number.

**3. Type the code texted to your phone**, then tap **Continue**.

**4. Save your backup codes.** Each one works once if you lose your phone. Write them down and keep them somewhere other than this phone.

**5. (Optional) Add a passkey** under **Security → Passkeys** after setting up text codes, so you can use Face ID, Touch ID, Windows Hello, or your fingerprint instead of a text next time.

**After [DATE]:** each time you sign in on a new phone or after signing out, enter the code texted to your phone (or use your passkey if you added one). If you haven't set it up, the app will ask you to before it shows your pay. Before you change your phone number, email, address or how you get your pay stubs, you'll be asked to confirm with a fresh text code or passkey.

**Lost your phone?** Sign in, choose **Use another method**, and enter a backup code. No backup codes? Ask **[MANAGER OR CONTACT AT COMPANY]**. They'll get Cornerstone to check it's really you and reset it.

We will never ask for your code or backup codes by text, email or phone. If someone does, don't share them.

[SENDER NAME], [COMPANY NAME]

---

## Notes for the sender

- **Staff and client users** get Version A. **Dual-role users** (staff or client who also have an employee login) get Version A too; one setup covers both sites.
- **Employees** get Version B, company by company. Tell each company's managers first so they can answer questions.
- Add the same two or three lines to the sign-in invitation email for people invited after [DATE] ("you'll set up two-step sign-in before your first visit").
- Send a shorter reminder the day before: "Tomorrow, [DATE], Payroll will ask for a texted code (or passkey) when you sign in. Set it up now: [ACCOUNT LINK]." For employees: "Tomorrow, [DATE], the pay app will ask for a texted code (or passkey) when you sign in. Set it up now in My info → Sign-in & security."
- Don't schedule a payroll cutoff or print run for the hour of the switch.
