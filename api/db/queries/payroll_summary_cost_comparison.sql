-- Read-only release check. Run against an authorized reporting replica.
-- The old PDF, QB matrix and on-screen report used old_report_total.
-- The old Employee and Contractor Summary columns summed to old_workbook_total.
-- Null totals identify payrolls whose saved display components need review.
WITH finished AS (
  SELECT p.id, p.company_id, p.pay_date
  FROM pay_periods p
  WHERE p.status = 'committed'
    AND (p.correction_status IS NULL OR p.correction_status = 'correction')
    AND NOT EXISTS (
      SELECT 1 FROM prior_provider_history_onboardings h
      WHERE h.company_id = p.company_id AND h.evidence->'source_run_ids' @> jsonb_build_array(p.id)
    )
), qualifying_postings AS (
  SELECT posting.pay_period_id
  FROM payroll_liability_postings posting JOIN finished p ON p.id = posting.pay_period_id
  GROUP BY posting.pay_period_id
  HAVING NOT bool_or(posting.metadata ?| ARRAY[
    'employer_contribution_ledger_version', 'lifecycle_legacy_capture', 'legacy_capture',
    'ambiguous_employer_contribution_history', 'ambiguous_insurance_history'
  ])
), items AS (
  SELECT i.*, qualifying.pay_period_id IS NOT NULL AS has_qualifying_posting,
    NOT i.calculation_context_snapshot ?| ARRAY['built_in_employer_match_mirrors', 'corrective_paycheck'] AS legacy_context,
    (i.calculation_context_snapshot->>'version' = '1'
      AND jsonb_typeof(i.calculation_context_snapshot->'employee_deductions') = 'array'
      AND jsonb_typeof(i.calculation_context_snapshot->'payroll_field_assignments') = 'array'
      AND i.calculation_context_snapshot->'employee' ?& ARRAY[
        'employment_type', 'salary_type', 'pay_frequency', 'filing_status', 'allowances',
        'w4_form_version', 'w4_step2_multiple_jobs', 'w4_dependent_credit', 'w4_step4a_other_income',
        'w4_step4b_deductions', 'additional_withholding', 'retirement_rate',
        'roth_retirement_rate', 'employer_retirement_match_rate', 'employer_roth_retirement_match_rate'
      ]) AS retained_context
  FROM payroll_items i JOIN finished p ON p.id = i.pay_period_id
  LEFT JOIN qualifying_postings qualifying ON qualifying.pay_period_id = p.id
  WHERE i.payroll_reversed_at IS NULL
    AND NOT EXISTS (SELECT 1 FROM payroll_item_legacy_dispositions excluded WHERE excluded.payroll_item_id = i.id)
), groups AS (
  SELECT unnest(ARRAY['401k_pre_tax', '401k_after_tax', '401k_non_roth_after_tax', 'retirement_other']) AS name
), fields AS (
  SELECT f.*, groups.name AS normalized_group, nullif(f.metadata->'deduction_mirror', 'null'::jsonb) AS identity
  FROM payroll_item_field_entries f JOIN items i ON i.id = f.payroll_item_id
  LEFT JOIN groups ON groups.name = f.reporting_group
  WHERE f.active
), deductions AS (
  SELECT d.*, t.name AS type_name, t.company_id AS type_company_id,
    t.category AS type_category, t.sub_category, groups.name AS normalized_group,
    EXISTS (
      SELECT 1 FROM jsonb_array_elements(
        CASE WHEN jsonb_typeof(i.calculation_context_snapshot->'employee_deductions') = 'array'
          THEN i.calculation_context_snapshot->'employee_deductions' ELSE '[]'::jsonb END
      ) assignment
      WHERE assignment#>>'{deduction_type,id}' = d.deduction_type_id::text
    ) AS independent,
    CASE
      WHEN d.category = 'employer_contribution' AND t.sub_category = 'retirement' AND d.amount <> 0
        AND d.label = '401(k) Employer Match' AND d.amount = i.employer_retirement_match
        AND coalesce(match_group.name, '401k_pre_tax') = '401k_pre_tax' THEN 'employer_retirement_match'
      WHEN d.category = 'employer_contribution' AND t.sub_category = 'retirement' AND d.amount <> 0
        AND d.label = 'Roth 401(k) Employer Match' AND d.amount = i.employer_roth_retirement_match
        AND coalesce(match_group.name, '401k_after_tax') = '401k_after_tax' THEN 'employer_roth_retirement_match'
    END AS match_field
  FROM payroll_item_deductions d JOIN items i ON i.id = d.payroll_item_id
  JOIN deduction_types t ON t.id = d.deduction_type_id
  LEFT JOIN groups ON groups.name = d.reporting_group
  LEFT JOIN groups match_group ON match_group.name = coalesce(nullif(btrim(d.reporting_group), ''), t.reporting_group)
), field_candidates AS (
  SELECT f.id AS field_id, d.id AS deduction_id,
    (d.type_company_id = i.company_id AND (
      f.identity IS NOT NULL OR d.category <> 'employer_contribution' OR (
        i.legacy_context AND i.retained_context AND i.has_qualifying_posting
        AND d.type_name = f.label AND d.type_category = 'employer_contribution' AND d.sub_category = f.category
        AND (SELECT count(*) FROM fields peer WHERE peer.payroll_item_id = i.id
          AND peer.label = f.label AND peer.tax_treatment = f.tax_treatment) = 1
        AND (
          SELECT count(*) FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(i.calculation_context_snapshot->'payroll_field_assignments') = 'array'
              THEN i.calculation_context_snapshot->'payroll_field_assignments' ELSE '[]'::jsonb END
          ) assignment
          WHERE assignment#>>'{definition,id}' IS NOT DISTINCT FROM f.payroll_field_definition_id::text
            AND assignment#>>'{definition,company_id}' = i.company_id::text
            AND assignment#>>'{definition,name}' = f.label AND assignment#>>'{definition,kind}' = f.kind
            AND assignment#>>'{definition,tax_treatment}' = f.tax_treatment
            AND assignment#>>'{definition,category}' = f.category
            AND (SELECT name FROM groups WHERE name = assignment#>>'{definition,reporting_group}')
              IS NOT DISTINCT FROM f.normalized_group
        ) = 1
      )
    )) AS confirmed,
    (f.identity IS NULL AND d.category = 'employer_contribution' AND d.type_company_id = i.company_id
      AND i.legacy_context AND NOT i.has_qualifying_posting) AS compatible_legacy
  FROM fields f JOIN items i ON i.id = f.payroll_item_id
  JOIN deductions d ON d.payroll_item_id = i.id AND d.label = f.label AND NOT d.independent
  WHERE f.amount <> 0 AND f.normalized_group IS NOT DISTINCT FROM d.normalized_group
    AND ((f.tax_treatment = 'employer_contribution' AND d.category = 'employer_contribution' AND f.amount = d.amount)
      OR (f.tax_treatment = d.category || '_deduction' AND d.category IN ('pre_tax', 'post_tax')
          AND (d.type_name ~ '^Payroll Field([[:space:]]|:)' OR f.identity->>'deduction_type_id' = d.deduction_type_id::text)))
    AND (f.identity IS NULL OR (f.identity->'version' = '1'::jsonb
      AND f.identity->>'payroll_field_definition_id' IS NOT DISTINCT FROM f.payroll_field_definition_id::text
      AND f.identity->>'deduction_type_id' = d.deduction_type_id::text))
), field_resolution AS (
  SELECT f.payroll_item_id, f.id AS field_id, min(c.deduction_id) AS deduction_id,
    coalesce((count(c.deduction_id) = 1 AND bool_and(c.confirmed))
      OR (count(c.deduction_id) = 0 AND f.identity IS NULL), false) AS confirmed,
    coalesce((count(c.deduction_id) = 1 AND bool_and(c.confirmed OR c.compatible_legacy))
      OR (count(c.deduction_id) = 0 AND f.identity IS NULL), false) AS readable,
    count(c.deduction_id) AS candidates
  FROM fields f LEFT JOIN field_candidates c ON c.field_id = f.id
  WHERE f.amount <> 0 AND f.tax_treatment IN ('employer_contribution', 'pre_tax_deduction', 'post_tax_deduction')
  GROUP BY f.payroll_item_id, f.id, f.identity
), distinct_mirrors AS (
  SELECT payroll_item_id, deduction_id, count(*) = 1 AS unique_mirror
  FROM field_resolution
  WHERE readable AND candidates = 1
  GROUP BY payroll_item_id, deduction_id
), per_item AS (
  SELECT i.pay_period_id,
    coalesce(i.gross_pay, 0) + coalesce(i.employer_social_security_tax, 0) + coalesce(i.employer_medicare_tax, 0) +
      coalesce(i.employer_retirement_match, 0) + coalesce(i.employer_roth_retirement_match, 0) +
      coalesce(field_totals.employer, 0) AS old_workbook_cost,
    coalesce(deduction_totals.other_contributions, 0) AS other_contributions,
    CASE WHEN i.correction_for_payroll_item_id IS NOT NULL
      THEN coalesce(i.net_pay, 0) - coalesce(i.gross_pay, 0) + coalesce(i.total_deductions, 0)
      ELSE coalesce(i.non_taxable_pay, 0) + coalesce(field_totals.reimbursements, 0) + coalesce(adjustments.amount, 0)
    END AS reimbursements,
    CASE WHEN history.confirmed AND coalesce(deduction_totals.matches_confirmed, true)
      THEN coalesce(deduction_totals.independent_matches, 0) ELSE 0 END AS independent_matches,
    history.readable AND NOT EXISTS (
      SELECT 1 FROM distinct_mirrors m WHERE m.payroll_item_id = i.id AND NOT m.unique_mirror
    ) AS readable,
    history.confirmed AND coalesce(deduction_totals.matches_confirmed, true) AS confirmed
  FROM items i
  LEFT JOIN LATERAL (
    SELECT sum(f.amount) FILTER (WHERE f.tax_treatment = 'employer_contribution') AS employer,
      sum(f.amount) FILTER (WHERE f.tax_treatment = 'non_taxable_addition') AS reimbursements
    FROM fields f WHERE f.payroll_item_id = i.id
  ) field_totals ON true
  LEFT JOIN LATERAL (
    SELECT coalesce(bool_and(r.confirmed), true) AS confirmed, coalesce(bool_and(r.readable), true) AS readable
    FROM field_resolution r WHERE r.payroll_item_id = i.id
  ) history ON true
  LEFT JOIN LATERAL (
    SELECT sum(d.amount) FILTER (WHERE d.match_field IS NULL) AS other_contributions,
      sum(d.amount) FILTER (WHERE d.match_field IS NOT NULL AND d.independent) AS independent_matches,
      bool_and(coalesce(d.type_company_id = i.company_id AND (
        (i.calculation_context_snapshot#>'{built_in_employer_match_mirrors,version}' = '1'::jsonb
         AND i.calculation_context_snapshot->'built_in_employer_match_mirrors'->'sources'->>d.match_field = d.deduction_type_id::text)
        OR (i.legacy_context AND i.retained_context AND i.has_qualifying_posting AND d.type_name = d.label
          AND NOT EXISTS (SELECT 1 FROM fields f WHERE f.payroll_item_id = i.id AND f.label = d.label))
      ), false)) FILTER (WHERE d.match_field IS NOT NULL AND NOT d.independent) AS matches_confirmed
    FROM deductions d
    WHERE d.payroll_item_id = i.id AND d.category = 'employer_contribution'
      AND NOT EXISTS (SELECT 1 FROM distinct_mirrors m WHERE m.deduction_id = d.id)
  ) deduction_totals ON true
  LEFT JOIN LATERAL (
    SELECT sum(round(saved.amount, 2)) AS amount
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(i.payroll_adjustments) = 'array'
      THEN i.payroll_adjustments ELSE '[]'::jsonb END) adjustment
    CROSS JOIN LATERAL (
      SELECT CASE WHEN btrim(adjustment->>'amount') ~ '^[+]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d+)?$'
        THEN (adjustment->>'amount')::numeric END AS amount
    ) saved
    WHERE adjustment->>'treatment' = 'non_taxable_addition' AND btrim(adjustment->>'label') <> ''
      AND coalesce(lower(adjustment->>'active'), 'true') NOT IN ('0', 'f', 'false', 'off')
      AND saved.amount > 0
  ) adjustments ON true
)
SELECT p.company_id, p.id AS pay_period_id, p.pay_date,
  CASE WHEN coalesce(bool_and(i.readable), true) THEN coalesce(sum(i.old_workbook_cost + i.other_contributions), 0) END AS old_report_total,
  CASE WHEN coalesce(bool_and(i.readable), true) THEN coalesce(sum(i.old_workbook_cost), 0) END AS old_workbook_total,
  CASE WHEN coalesce(bool_and(i.readable), true)
    THEN coalesce(sum(i.old_workbook_cost + i.other_contributions + i.reimbursements + i.independent_matches), 0) END AS new_total,
  count(*) FILTER (WHERE NOT i.readable OR NOT i.confirmed) AS paychecks_needing_component_review
FROM finished p LEFT JOIN per_item i ON i.pay_period_id = p.id
GROUP BY p.company_id, p.id, p.pay_date
ORDER BY p.company_id, p.pay_date, p.id;
