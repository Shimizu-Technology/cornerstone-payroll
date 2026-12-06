# frozen_string_literal: true

require "digest"

module YearEnd
  # Turns the W-2GU report's review warnings into year-end checklist items.
  #
  # A warning whose data can be corrected (negative annual Box 12 amounts,
  # FICA withheld on Section 125 benefits, a tipped employee without a
  # Treasury occupation code) blocks until it is fixed. A warning that needs a reviewer's judgment (unclassified tips or
  # overtime, legacy tax bases, opening balances with no paycheck dates) needs
  # an explicit, audited acknowledgement. An acknowledgement counts only while
  # its digest matches the warning computed from current data.
  class JudgmentWarnings
    DEFINITIONS = {
      "negative_box12_amounts" => {
        kind: "blocker",
        title: "Negative annual tips or overtime",
        explanation: "A W-2 cannot report a negative Box 12 TP or TT amount. Correct the payroll for these employees before filing."
      },
      "fica_withheld_on_section_125" => {
        kind: "blocker",
        title: "Social Security and Medicare withheld on Section 125 benefits",
        explanation: "A paycheck withheld Social Security and Medicare tax on a cafeteria-plan (Section 125) benefit, so W-2 Boxes 3 and 5 no longer agree with Boxes 4 and 6 or the 941s. Correct those paychecks: refund the employee's over-withheld tax and file a 941-X for each quarter. Then reload this checklist."
      },
      "tipped_occupation_code_missing" => {
        kind: "blocker",
        title: "Tipped employees without an occupation code",
        explanation: "Box 14b needs a Treasury tipped occupation code covering every work period in which an employee earned tips (including 000 for nonqualifying occupations). Add or date-cover the code on each employee's profile."
      },
      "tip_wage_misclassification" => {
        kind: "blocker",
        title: "Wage vs tip correction needed",
        explanation: "Reviewed Box 12 classifications show amounts booked as tips (Box 7 Social Security tips) are actually mandatory service charges or non-tip wages. A reporting-only $0.00 TP review cannot move wages out of Box 7. Issue a corrective paycheck (reclassifying tips to service charge wages) or post a historical ledger adjustment and reconcile affected 941s before filing."
      },
      "tip_classification_unreviewed" => {
        kind: "blocker",
        title: "Tips without 2026 cash-tip classification",
        explanation: "These employees have tips without a reviewed 2026 Box 12 TP classification. Enter reviewed cash-tip amounts (or reviewed $0.00) with supporting evidence in Box 12 classifications before filing; acknowledging alone does not clear this gate."
      },
      "qualified_overtime_unreviewed" => {
        kind: "blocker",
        title: "Overtime without qualified-overtime amounts",
        explanation: "These employees have overtime without a reviewed 2026 Box 12 TT amount. Enter reviewed FLSA half-time premium amounts (or reviewed $0.00) with supporting evidence in Box 12 classifications before filing; acknowledging alone does not clear this gate."
      },
      "inconsistent_fit_taxable_wages" => {
        kind: "acknowledge",
        title: "Stored Guam taxable wages disagree with the paycheck",
        explanation: "For these employees, the taxable wages saved on some paychecks do not match the paycheck's own pay and pre-tax deductions. Box 1 uses the paycheck amounts. Open one affected paycheck per employee, confirm Box 1 is right and that Guam tax was withheld on the right wages, and record what you found."
      },
      "box14b_more_than_two_codes" => {
        kind: "acknowledge",
        title: "Tips received in more than two occupations",
        explanation: "Tips were received in more than two occupations. The W-2 shows two codes, as the IRS allows, and always includes 000 when any tips came from a nonqualifying occupation. Confirm these are right."
      },
      "legacy_tax_bases" => {
        kind: "history_review",
        title: "Older payroll without stored taxable wages",
        explanation: "Some payroll rows were committed before taxable wage bases were stored, so their W-2 amounts use a compatibility calculation. Confirm the reconciliation for these employees in Payroll history review."
      },
      "legacy_employer_benefit_unclassified" => {
        kind: "acknowledge",
        title: "Employer benefit history not yet classified",
        explanation: PayrollReportComponentReview::MESSAGE
      },
      "form_941_liability_residual" => {
        kind: "acknowledge",
        title: "941 tax liability differs from recorded taxes",
        explanation: "After the line 7 rounding adjustment, the recorded employee and employer Social Security and Medicare taxes still differ from line 6 on these quarters' 941s. This is usually employer rounding on each paycheck. Confirm the employer amounts and record what you checked."
      },
      "opening_balances_compare_filed_returns" => {
        kind: "acknowledge",
        title: "Opening balances to compare with filed returns",
        explanation: "Opening balances cover pay dates before this client's payroll started here. This app has no paychecks for them, so it cannot rebuild those quarters' 941s and W-1s. Compare the opening balance amounts in the reconciliation with the returns that were filed for those quarters."
      }
    }.freeze

    # The saved paycheck amounts and classifications each warning depends on.
    # Changing any of them (not only the item count) needs a new review.
    ITEM_EVIDENCE_FIELDS = {
      "tip_classification_unreviewed" => %w[id pay_period_id correction_for_payroll_item_id gross_pay tips reported_tips cash_tips_reported service_charge_wages social_security_taxable_tips],
      "tip_wage_misclassification" => %w[id pay_period_id correction_for_payroll_item_id gross_pay tips reported_tips cash_tips_reported service_charge_wages social_security_taxable_tips],
      "qualified_overtime_unreviewed" => %w[id pay_period_id correction_for_payroll_item_id gross_pay pay_rate hours_worked overtime_hours qualified_overtime_compensation],
      "inconsistent_fit_taxable_wages" => %w[id pay_period_id gross_pay fit_taxable_wages non_taxable_pay withholding_tax additional_withholding]
    }.freeze
    ROW_EVIDENCE_FIELDS = {
      "tip_classification_unreviewed" => %i[reported_tips_total box3_social_security_wages box7_social_security_tips box5_medicare_wages_tips],
      "tip_wage_misclassification" => %i[reported_tips_total box3_social_security_wages box7_social_security_tips box5_medicare_wages_tips],
      "qualified_overtime_unreviewed" => %i[box1_wages_tips_other_comp box3_social_security_wages box5_medicare_wages_tips],
      "inconsistent_fit_taxable_wages" => %i[box1_wages_tips_other_comp box2_federal_income_tax_withheld]
    }.freeze

    BOX12_CLASSIFICATION_EVIDENCE_FIELDS = %w[
      id source_scope payroll_item_id historical_paycheck_id historical_employee_ytd_balance_id
      cash_tips_reported qualified_overtime_compensation classification_method
      evidence_reference source_evidence_digest reviewed_at
    ].freeze

    FORM_941_REVIEW_EVIDENCE = %i[recorded_liability_residual employee_difference expected_employee_total recorded_employee_total
                                  recorded_employer_total recorded_total_liability line6_total_taxes].freeze

    def self.digest_for(code, evidence)
      Digest::SHA256.hexdigest(JSON.generate([ code, evidence ]))
    end

    def initialize(company:, year:, w2_report:, reconciliation: nil, acknowledgements: nil)
      @company = company
      @year = Integer(year)
      @w2_report = w2_report
      @reconciliation = reconciliation
      @acknowledgements = acknowledgements || company.year_end_acknowledgements.where(tax_year: @year).index_by(&:warning_code)
    end

    def call
      detected.map { |code, evidence| warning_payload(code, evidence) }
    end

    # Current digest by code, for validating an acknowledgement request.
    def digests
      detected.to_h { |code, evidence| [ code, self.class.digest_for(code, evidence.except(:names, :messages)) ] }
    end

    private

    attr_reader :company, :year, :w2_report, :reconciliation, :acknowledgements

    def rows
      Array(w2_report[:employees])
    end

    def tip_rules_year?
      year >= 2026
    end

    # Evidence for each code is the sorted, minimal data the reviewer saw. Any
    # new payroll for an affected employee changes it and needs a new review.
    def detected
      @detected ||= begin
        found = {}
        add(found, "negative_box12_amounts", rows.select { |row| row[:negative_box12_tp] || row[:negative_box12_tt] }) do |row|
          [ row[:employee_id], row[:negative_box12_tp], row[:negative_box12_tt] ]
        end
        add(found, "fica_withheld_on_section_125", rows.select { |row| row[:fica_withheld_on_section_125] }) do |row|
          [ row[:employee_id] ]
        end
        if tip_rules_year?
          add(found, "tipped_occupation_code_missing", rows.select do |row|
            row[:missing_box14b_occupation_code] ||
              ((row[:reported_tips_total].to_d.positive? || box12_amount(row, "TP").positive?) && row[:box14b_tipped_occupation_codes].blank?)
          end) do |row|
            [ row[:employee_id], Array(row[:box14b_tipped_occupation_codes]) ]
          end
          add(found, "tip_wage_misclassification", rows.select { |row| row[:tip_wage_misclassification] }) do |row|
            [ row[:employee_id], money(box12_amount(row, "TP")), *source_evidence("tip_wage_misclassification", row) ]
          end
          add(found, "tip_classification_unreviewed", rows.select { |row| row[:missing_tip_classification] }) do |row|
            [ row[:employee_id], money(box12_amount(row, "TP")), *source_evidence("tip_classification_unreviewed", row) ]
          end
          add(found, "qualified_overtime_unreviewed", rows.select { |row| row[:missing_qualified_overtime] }) do |row|
            [ row[:employee_id], money(box12_amount(row, "TT")), *source_evidence("qualified_overtime_unreviewed", row) ]
          end
          add(found, "box14b_more_than_two_codes", rows.select { |row| row[:excess_box14b_tipped_occupation_codes] }) do |row|
            [ row[:employee_id], Array(row[:box14b_tipped_occupation_codes]) ]
          end
        end
        add(found, "legacy_tax_bases", rows.select { |row| row[:missing_committed_tax_bases] }) do |row|
          [ row[:employee_id], row[:box3_social_security_wages], row[:box7_social_security_tips], row[:rebuild_ss] ]
        end
        add(found, "inconsistent_fit_taxable_wages", rows.select { |row| row[:inconsistent_fit_taxable_wages] }) do |row|
          [ row[:employee_id], *source_evidence("inconsistent_fit_taxable_wages", row) ]
        end
        add_review_warnings(found)
        add_form_941_residuals(found)
        add_opening_balances(found)
        found
      end
    end

    def add(found, code, affected)
      return if affected.empty?

      found[code] = {
        employees: affected.sort_by { |row| row[:employee_id] }.map { |row| yield(row) },
        names: affected.to_h { |row| [ row[:employee_id], row[:employee_name] ] }
      }
    end

    def add_review_warnings(found)
      warnings = Array(w2_report[:review_warnings]).select { |warning| warning[:code] == PayrollReportComponentReview::CODE }
      return if warnings.empty?

      names = rows.to_h { |row| [ row[:employee_id], row[:employee_name] ] }
      ids = warnings.map { |warning| warning[:employee_id] }.compact.uniq.sort
      components = benefit_component_evidence(warnings.filter_map { |warning| warning[:payroll_item_id] })
      found["legacy_employer_benefit_unclassified"] = {
        employees: ids.map do |id|
          item_ids = warnings.select { |warning| warning[:employee_id] == id }.filter_map { |warning| warning[:payroll_item_id] }.uniq.sort
          [ id, item_ids.map { |item_id| [ item_id, components.fetch(item_id, []) ] } ]
        end,
        names: ids.index_with { |id| names[id] }
      }
    end

    def add_form_941_residuals(found)
      residuals = Array(reconciliation&.dig(:form_941_reviews)).select { |review| review[:status] == "residual" }
      return if residuals.empty?

      found["form_941_liability_residual"] = {
        employees: [],
        names: {},
        # The quarter's expected and recorded tax as well as the residual: an
        # ordinary paycheck added to the quarter keeps the residual but moves
        # these, and the reviewer has not seen those numbers.
        quarters: residuals.map do |review|
          [ review[:quarter], *review.values_at(*FORM_941_REVIEW_EVIDENCE).map { |value| money(value) } ]
        end,
        messages: residuals.map { |review| review[:message] }
      }
    end

    # Per employee: the W-2 amounts the reviewer saw plus a hash of every saved
    # paycheck field (and any Box 12 classification / historical evidence) the warning depends on.
    def source_evidence(code, row)
      fields = ROW_EVIDENCE_FIELDS.fetch(code).map { |field| money(row[field]) }
      base = fields + [ payroll_item_count(row), item_digests(code)[row[:employee_id]] ]
      if code.in?(%w[tip_classification_unreviewed tip_wage_misclassification qualified_overtime_unreviewed])
        base + [ box12_classification_digests[row[:employee_id]], historical_evidence_digests[row[:employee_id]] ]
      else
        base
      end
    end

    def box12_classification_digests
      @box12_classification_digests ||= YearEndBox12Classification.for_company_year(company.id, year)
        .where(employee_id: rows.map { |row| row[:employee_id] })
        .order(:employee_id, :id)
        .pluck(:employee_id, *BOX12_CLASSIFICATION_EVIDENCE_FIELDS.map { |column| "year_end_box12_classifications.#{column}" })
        .group_by(&:first)
        .transform_values { |values| Digest::SHA256.hexdigest(JSON.generate(values.map { |value| value.drop(1).map(&:to_s) })) }
    end

    def historical_evidence_digests
      @historical_evidence_digests ||= begin
        employee_ids = rows.map { |row| row[:employee_id] }
        year_range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
        balances_by_emp = HistoricalEmployeeYtdBalance.joins(:historical_ytd_bridge)
          .where(company_id: company.id, tax_year: year, employee_id: employee_ids,
                 historical_ytd_bridges: { status: "applied" })
          .order(:employee_id, :id)
          .to_a
          .group_by(&:employee_id)
        adjustments_by_emp = HistoricalPaycheckAdjustment.joins(:historical_paycheck)
          .where(company_id: company.id, effective_pay_date: year_range,
                 historical_paychecks: { employee_id: employee_ids })
          .select("historical_paycheck_adjustments.*", "historical_paychecks.employee_id AS ledger_employee_id")
          .chronological
          .to_a
          .group_by(&:ledger_employee_id)

        (balances_by_emp.keys | adjustments_by_emp.keys).index_with do |emp_id|
          payload = {
            balances: balances_by_emp.fetch(emp_id, []).map { |balance| Box12SourceEvidence.for_historical_balance(balance) },
            adjustments: HistoricalPayroll::Ledger.digest_for(adjustments_by_emp.fetch(emp_id, []))
          }
          Digest::SHA256.hexdigest(JSON.generate(payload))
        end
      end
    end

    def item_digests(code)
      @item_digests ||= {}
      @item_digests[code] ||= begin
        columns = ITEM_EVIDENCE_FIELDS.fetch(code)
        W2PayrollItems.scope(company.id, year).where(employee_id: rows.map { |row| row[:employee_id] })
          .order(:employee_id, :id).pluck(:employee_id, *columns.map { |column| "payroll_items.#{column}" })
          .group_by(&:first)
          .transform_values { |values| Digest::SHA256.hexdigest(JSON.generate(values.map { |value| value.drop(1).map(&:to_s) })) }
      end
    end

    # The saved employer fields and deductions (with their classifications)
    # on each flagged paycheck.
    def benefit_component_evidence(item_ids)
      return {} if item_ids.empty?

      fields = PayrollItemFieldEntry.where(payroll_item_id: item_ids).order(:id)
        .pluck(:payroll_item_id, :id, :payroll_field_definition_id, :label, :kind, :category, :tax_treatment,
               :reporting_group, :employer_paid, :employee_paid, :active, :amount, :metadata)
      deductions = PayrollItemDeduction.joins(:deduction_type).where(payroll_item_id: item_ids).order(:id)
        .pluck(:payroll_item_id, :id, :deduction_type_id, :label, :category, :reporting_group, :amount,
               "deduction_types.category", "deduction_types.sub_category", "deduction_types.reporting_group")
      (fields.map { |entry| [ "field", *entry ] } + deductions.map { |entry| [ "deduction", *entry ] })
        .group_by(&:second)
        .transform_values { |entries| Digest::SHA256.hexdigest(JSON.generate(entries.map { |entry| entry.map(&:to_s) })) }
    end

    def add_opening_balances(found)
      return unless reconciliation&.dig(:opening_balances, :present)

      amounts = Array(reconciliation[:lines]).map { |line| [ line[:key], money(line[:opening_balances]) ] }
      found["opening_balances_compare_filed_returns"] = {
        employees: [],
        names: {},
        amounts: amounts,
        period: reconciliation[:opening_balances].values_at(:first_pay_date, :last_pay_date)
      }
    end

    def warning_payload(code, evidence)
      definition = DEFINITIONS.fetch(code)
      digest = self.class.digest_for(code, evidence.except(:names, :messages))
      acknowledgement = acknowledgements[code]
      ids = evidence[:employees].map(&:first)
      if code == "tipped_occupation_code_missing"
        roles = company.employees.where(id: ids).includes(:company_job_role).to_h do |employee|
          [ employee.id, employee.company_job_role ]
        end
      end
      history_reviews, history_details = legacy_basis_reviews(ids) if definition[:kind] == "history_review"
      current = if history_reviews
        ids.all? { |id| history_reviews.key?(id) }
      else
        acknowledgement && acknowledgement.warning_digest == digest
      end
      status = if definition[:kind] == "blocker"
        "blocked"
      elsif current
        "reviewed"
      else
        "needs_review"
      end

      {
        code: code,
        kind: definition[:kind],
        title: definition[:title],
        explanation: definition[:explanation],
        status: status,
        digest: digest,
        period: evidence[:period],
        details: history_details || evidence[:messages] || [],
        employees: ids.map do |id|
          resolution = history_reviews&.[](id)
          { employee_id: id, name: evidence[:names][id], edit_path: "/companies/#{company.id}/employees/#{id}",
            history_review: resolution,
            job_role: roles && { name: roles[id]&.name, occupation_code: roles[id]&.occupation_code } }.compact
        end,
        acknowledgement: definition[:kind] == "acknowledge" && acknowledgement ? acknowledgement.payload : nil,
        acknowledgement_stale: definition[:kind] == "acknowledge" && acknowledgement.present? && !current
      }
    end

    def legacy_basis_reviews(employee_ids)
      sources = PayrollHistoryReview::Sources.new(company: company, year: year, employee_ids: employee_ids)
      subjects = PayrollHistoryReview::Subjects.new(sources).gaps
      matches = PayrollHistoryReview::OpenSubjects.new(company: company, year: year).matching_resolutions(subjects)
      affected = rows.index_by { |row| row[:employee_id] }
      reviews = {}
      details = []
      subjects.each do |subject|
        row = affected.fetch(subject.employee_id)
        item = matches[subject.key]
        if item&.resolution_code == PayrollHistoryReviewItem::PROVEN_CODE
          reviews[subject.employee_id] = { by: item.reviewer_name, at: item.resolved_at }
        elsif subject.fully_proven?
          reviews[subject.employee_id] = { by: PayrollHistoryReviewItem::DETECTION_ACTOR_NAME, at: subject.proven_at }
        elsif item&.resolution_code == "legacy_basis_accepted"
          issue = legacy_bound_issue(row)
          if issue
            details << "#{row[:employee_name]}: #{issue} Review the taxable wages before filing."
          else
            reviews[subject.employee_id] = { by: item.reviewer_name, at: item.resolved_at }
          end
        end
      end
      [ reviews, details ]
    end

    def legacy_bound_issue(row)
      return "Pre-tax benefits require rebuilding Social Security wages." if row[:rebuild_ss]

      cap = w2_report.dig(:meta, :ss_wage_base) || AnnualTaxConfig.historical_ss_wage_base(year) || W2GuAggregator::SS_WAGE_BASE_BY_YEAR.fetch(year)
      wages_and_tips = row[:box3_social_security_wages].to_d + row[:box7_social_security_tips].to_d
      "Social Security wages and tips are at or above the annual wage base." if wages_and_tips >= cap.to_d
    end

    def box12_amount(row, code)
      Array(row[:box12]).select { |entry| entry[:code] == code }.sum(0.to_d) { |entry| entry[:amount].to_d }
    end

    def payroll_item_count(row)
      row.dig(:source_summary, :cornerstone_payroll_item_count).to_i
    end

    def money(value)
      BigDecimal(value.to_s.presence || "0").round(2).to_s("F")
    end
  end
end
