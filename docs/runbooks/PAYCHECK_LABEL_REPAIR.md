# Repair a paycheck's reporting label

Use this when a final paycheck was paid correctly and either employee wages were marked as contractor pay or pay for earlier contract work was marked as non-taxable. Confirm the paycheck and worker against the issued payment. Check which forms were filed, including filings made outside the app. A recorded W-2, W-3, or 1099 blocks this repair. Use the annual filing correction process in that case.

From `api/` on the approved Rails environment, supply the saved amounts in dollars and cents. Use `0` for each tax that wasn't taken out or owed. Use the exact saved line label and amount for `contractor_pay`. Omit both line inputs for `employee_wages`.

```sh
export COMPANY_ID='<company id>' PAYROLL_ITEM_ID='<paycheck id>' EMPLOYEE_ID='<worker id>'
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

If the command names recorded quarterly filings, review them with the payroll lead. Copy the full list from the refusal into `FILED_QUARTER_ACK` for both the dry run and apply. Keep the form names, tax years, quarters and comma-space separators exactly as shown. The audit entry records the acknowledgement when you apply the repair.

```sh
export FILED_QUARTER_ACK='<complete list printed by the refusal>'
APPLY=0 bin/rails payroll:repair_paycheck_label
```

Check the before and after figures and confirm that the take-home pay, taxes and payment details match what was issued. Keep the output in the company's private records. For an employee wage repair affecting a past-due quarter, check whether it was filed outside the app. If filed, use the before and after amounts to review the 941-X and any related changes to SWICA, Form 500 and W-1. The repair prepares the figures. Handle amended filings through the filing correction process.

For a prior-year paycheck, confirm whether the W-2 or 1099 was filed outside the app before applying the repair. Follow the annual filing correction process if it was filed.

The preview lists prepared, unprinted checks whose saved figures will change. If any were already handed out, mark them printed before applying the repair. For the others, make a new check package after applying it.

When the figures have been reviewed, run the same command with apply enabled.

```sh
APPLY=1 bin/rails payroll:repair_paycheck_label
```

Review the audit entry and download the repaired pay stub and the worker's next stub, if available. Check that the earnings, deductions and take-home pay add up. Recalculate any open payrolls listed in the output before finishing them. Refresh the year-end checklist, review any existing sign-off, and use newly generated reports for filing. Previously issued payment and approval records are evidence of what was issued or approved at the time. The same repair command reports that the repair was already saved if run again.
