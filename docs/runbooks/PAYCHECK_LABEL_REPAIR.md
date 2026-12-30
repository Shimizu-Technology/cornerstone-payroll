# Repair a paycheck's reporting label

Use this when a final paycheck was paid correctly and either employee wages were marked as contractor pay or pay for earlier contract work was marked as non-taxable. Confirm the paycheck against the issued payment and check whether a W-2, 1099, or quarterly return has already been filed, including filings made outside the app. If a form was filed, use the filing correction process.

From `api/` on the approved Rails environment, supply the saved amounts in dollars and cents. Use `0` for each tax that wasn't taken out or owed. Use the exact saved line label and amount for `contractor_pay`. Omit both line inputs for `employee_wages`.

```sh
export COMPANY_ID='<company id>' PAYROLL_ITEM_ID='<paycheck id>'
export ACTOR_ID='<active payroll staff user id>' REASON='<reason for repairing this paycheck>'
export REPAIR='<employee_wages or contractor_pay>'
export EXPECTED_GROSS_PAY='<amount>' EXPECTED_NET_PAY='<amount>'
export EXPECTED_WITHHOLDING_TAX='<amount>' EXPECTED_ADDITIONAL_WITHHOLDING='<amount>'
export EXPECTED_SOCIAL_SECURITY_TAX='<amount>' EXPECTED_MEDICARE_TAX='<amount>'
export EXPECTED_ADDITIONAL_MEDICARE_TAX='<amount>'
export EXPECTED_EMPLOYER_SOCIAL_SECURITY_TAX='<amount>' EXPECTED_EMPLOYER_MEDICARE_TAX='<amount>'
# For contractor_pay only
export LINE_LABEL='<exact saved line label>' LINE_AMOUNT='<amount>'

APPLY=0 bin/rails payroll:repair_paycheck_label
```

Check the before and after columns for the check, the worker's year, W-2, 1099, 941 and SWICA. Keep the output in the company's private records. Confirm the take-home pay, taxes and payment details match what was issued. When the figures have been reviewed, run the same command with apply enabled.

```sh
APPLY=1 bin/rails payroll:repair_paycheck_label
```

Review the audit entry and download the pay stub. Check that the earnings, deductions and take-home pay add up. Refresh the year-end checklist, review any existing sign-off, and use newly generated reports for filing. Previously issued payment and approval records remain evidence of what was issued or approved at the time. The same repair command reports that the repair was already saved if run again.
