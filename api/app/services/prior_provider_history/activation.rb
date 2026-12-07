# frozen_string_literal: true

module PriorProviderHistory
  class Activation
    ACKNOWLEDGEMENT = "ACTIVATE VERIFIED HISTORICAL YTD"
    FILING_PARTIES = %w[external_provider cornerstone].freeze
    DEPOSIT_CUSTODIANS = %w[prior_provider client].freeze
    INVALIDATION_REASON = "Prior-provider history was activated for this tax year. Recalculate so Social Security and Medicare caps include it."

    # quarter_confirmation: when the takeover date falls mid-quarter, the
    # operator's explicit { filing_party, deposit_custody, receipt_notes } for
    # that quarter. Never assumed: history creates no payments.
    def initialize(onboarding:, actor:, acknowledgement:, quarter_confirmation: nil)
      @onboarding, @actor, @acknowledgement = onboarding, actor, acknowledgement
      @quarter_confirmation = quarter_confirmation.respond_to?(:to_h) ? quarter_confirmation.to_h.stringify_keys : {}
    end

    def call
      Authorization.ensure_authorized!(actor: actor, company_id: onboarding.company_id, admin: onboarding.requires_admin_activation?)
      raise ArgumentError, "Type #{ACKNOWLEDGEMENT} to confirm" unless acknowledgement == ACKNOWLEDGEMENT
      # Organization, Company, the register-import switch, then this history
      # and the target year's runs.
      ModuleSwitch.with_open_locks(onboarding.company, [ TaxYearScope::SWITCH_KEY ]) do |locks|
        @company = locks.fetch(:company)
        onboarding.lock!
        batch.lock!
        @actor = Authorization.ensure_authorized!(actor: actor, company_id: company.id, lock: true, admin: onboarding.requires_admin_activation?)
        next onboarding if onboarding.status == "active"
        raise ArgumentError, "Only converted history can be activated" unless onboarding.status == "converted"
        confirmation = validated_quarter_confirmation! if onboarding.mid_quarter_takeover?
        scoped = TaxYearScope.scoped?(onboarding, switch_on: locks.fetch(:activations).key?(TaxYearScope::SWITCH_KEY))
        to_invalidate = scoped ? check_target_year_runs! : check_all_runs!
        raise ArgumentError, "Retained registers must still verify before activation" unless QuickbooksHistory::SourceFileVerificationService.new(batch: batch, actor: actor).call.all_verified
        raise ArgumentError, "Retained registers are incomplete" unless batch.reload.source_files_complete_and_verified?
        checks = batch.historical_paychecks.includes(:employee).to_a
        raise ArgumentError, "History adjustments require a separate reviewed amendment" if HistoricalPayroll::Ledger.new(batch: batch).adjustments.exists?
        validate_identities!(checks)
        summary = {
          "through_pay_date" => checks.map(&:pay_date).max.iso8601,
          "through_period_end" => checks.map(&:period_end).max.iso8601,
          "employee_count" => checks.map(&:employee_id).uniq.size,
          "balance_count" => checks.map(&:employee_id).uniq.size,
          "adjustment_digest" => HistoricalPayroll::Ledger.new(batch: batch).adjustment_digest,
          "prior_provider_onboarding_id" => onboarding.id
        }
        batch.update!(status: "locked", locked_at: Time.current, locked_by: actor)
        bridge = batch.historical_ytd_bridges.create!(company: company, prior_provider_history_onboarding: onboarding,
          created_by: actor, plan_digest: onboarding.preview_digest, preview_summary: summary,
          reconciliation_summary: batch.reconciliation_summary, status: "previewed")
        checks.group_by(&:employee_id).each do |employee_id, rows|
          amounts = Amounts.totals(rows.map { |row| row.source_metadata.fetch("verified_amounts") })
          attributes = amounts.slice(*HistoricalEmployeeYtdBalance.column_names).except("company_id", "employee_id")
          source_breakdown = Amounts::BREAKDOWNS.to_h do |field|
            values = Hash.new(0.to_d)
            rows.each { |row| row.public_send(field).each { |component| values[component.fetch("label")] += component.fetch("amount").to_d } }
            [ field, values.transform_values { |value| value.to_s("F") } ]
          end
          # Preserve explicit classification even when the provider uses a label
          # different from QuickBooks' deduction-label convention.
          source_breakdown["prior_provider_verified"] = true
          bridge.historical_employee_ytd_balances.create!(attributes.merge(
            company: company, employee_id: employee_id, tax_year: onboarding.tax_year,
            through_pay_date: rows.map(&:pay_date).max, through_period_end: rows.map(&:period_end).max,
            employee_taxes: rows.sum(0.to_d, &:employee_taxes), source_breakdown: source_breakdown
          ))
        end
        bridge.update!(status: "applied", applied_at: Time.current, applied_by: actor, apply_acknowledgement: acknowledgement)
        before = company.payroll_filing_responsibilities.for_year(onboarding.tax_year).map(&:attributes)
        record_filing_responsibilities!(summary.fetch("through_pay_date"), confirmation)
        after = company.payroll_filing_responsibilities.for_year(onboarding.tax_year).map(&:attributes)
        onboarding.update!(status: "active", activated_at: Time.current, activated_by: actor, filing_before: before, filing_after: after,
          **confirmation_attributes(confirmation))
        # After activation so the runs validate against the new opening balances.
        to_invalidate.each { |period| period.invalidate_calculation!(reason: INVALIDATION_REASON) }
        audit!("activate", bridge_id: bridge.id, through_pay_date: summary.fetch("through_pay_date"), tax_year: onboarding.tax_year,
          year_scoped: scoped, requires_admin_activation: onboarding.requires_admin_activation?,
          recalculation_required_pay_period_ids: to_invalidate.map(&:id),
          takeover_quarter_confirmation: confirmation&.except("receipt_notes"))
        onboarding
      end
    end

    private

    attr_reader :onboarding, :actor, :acknowledgement, :quarter_confirmation
    def company = @company || onboarding.company
    def batch = onboarding.historical_import_batch

    # Single-year history: every other run must be resolved first.
    def check_all_runs!
      raise ArgumentError, "Resolve other payroll runs before activating the opening balances" if company.pay_periods.where.not(status: "retired_history").exists?

      []
    end

    # Year-scoped history: only the target year's runs matter, locked in id
    # order after the switch. Returns calculated runs to recalculate.
    def check_target_year_runs!
      year = onboarding.tax_year
      runs = company.pay_periods.where(pay_date: TaxYearScope.year_range(year)).where.not(status: "retired_history").order(:id).lock.to_a
      if runs.any? { |run| run.committed? || run.committed_at.present? }
        raise ArgumentError, "#{year} already has committed payroll; this history needs a reviewed correction instead of activation"
      end
      through_pay = batch.historical_paychecks.maximum(:pay_date)
      through_end = batch.historical_paychecks.maximum(:period_end)
      overlapping = runs.select { |run| run.pay_date < onboarding.takeover_on || run.start_date <= through_end || run.pay_date <= through_pay }
      if overlapping.any?
        raise ArgumentError, "#{year} pay periods #{dates(overlapping)} overlap the recorded history; resolve them before activating"
      end
      approved = runs.select(&:approved?)
      if approved.any?
        raise ArgumentError, "Unapprove the #{year} pay periods #{dates(approved)} (superseding any published review package) before activating, so they recalculate with this history"
      end
      runs.select(&:calculated?)
    end

    def dates(runs) = runs.map { |run| run.pay_date.iso8601 }.join(", ")

    def validated_quarter_confirmation!
      party = quarter_confirmation["filing_party"].to_s
      custody = quarter_confirmation["deposit_custody"].to_s
      notes = quarter_confirmation["receipt_notes"].to_s.strip
      unless FILING_PARTIES.include?(party) && DEPOSIT_CUSTODIANS.include?(custody) && notes.length.in?(1..2_000)
        raise ArgumentError, "The takeover date #{onboarding.takeover_on.iso8601} falls mid-quarter. Confirm who files Q#{onboarding.takeover_quarter} " \
          "#{onboarding.tax_year}, who remitted its deposits before the takeover, and the deposit receipt notes (up to 2,000 characters)"
      end
      { "filing_party" => party, "deposit_custody" => custody, "receipt_notes" => notes }
    end

    def confirmation_attributes(confirmation)
      return {} unless confirmation

      { takeover_quarter_filing_party: confirmation.fetch("filing_party"), takeover_quarter_deposit_custody: confirmation.fetch("deposit_custody"),
        takeover_quarter_receipt_notes: confirmation.fetch("receipt_notes"), takeover_quarter_confirmed_at: Time.current,
        takeover_quarter_confirmed_by: actor }
    end

    def validate_identities!(checks)
      payload = onboarding.evidence.fetch("payload")
      checks.each do |check|
        identity = payload.fetch("identities").fetch(check.employee_id.to_s)
        unless check.employee&.company_id == company.id && check.employee.full_name.squish.downcase == identity.fetch("source_name").squish.downcase && check.employee.ssn_last_four == identity.fetch("ssn_last4")
          raise ArgumentError, "Employee identity changed after conversion; reverse and reconcile the roster again"
        end
      end
    end

    def record_filing_responsibilities!(cutoff, confirmation)
      (1..4).each do |quarter|
        quarter_end = Date.new(onboarding.tax_year, quarter * 3, -1)
        party = quarter_end < onboarding.takeover_on ? "external_provider" : "cornerstone"
        notes = "#{batch.source_label}: paid history through #{cutoff}; takeover #{onboarding.takeover_on}. Reconcile prior-provider returns and deposits; history creates no payments."
        if confirmation && quarter == onboarding.takeover_quarter
          party = confirmation.fetch("filing_party")
          custodian = confirmation.fetch("deposit_custody") == "client" ? "the client" : "the previous provider"
          notes = "#{notes} Takeover quarter confirmed: deposits before #{onboarding.takeover_on} were remitted by #{custodian}, " \
            "not Cornerstone. Receipts: #{confirmation.fetch('receipt_notes')}".truncate(2_000)
        end
        PayrollFilingResponsibilityRecorder.new(company: company, actor: actor, tax_year: onboarding.tax_year, quarter: quarter,
          filing_types: PayrollFilingResponsibility::QUARTERLY_FILING_TYPES, responsible_party: party,
          imported_payroll_inclusion: "included", source_cutoff_date: cutoff, notes: notes).call
      end
      PayrollFilingResponsibilityRecorder.new(company: company, actor: actor, tax_year: onboarding.tax_year,
        filing_types: [ "w2_gu" ], responsible_party: "cornerstone", imported_payroll_inclusion: "included",
        source_cutoff_date: cutoff, notes: "Cornerstone owns full-year W-2GU/W-3SS, including the verified prior-provider history exactly once.").call
    end

    def audit!(action, metadata)
      AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "prior_provider_history##{action}", record_type: "prior_provider_history_onboardings", record_id: onboarding.id,
        subject_name: batch.source_label, metadata: metadata)
    end
  end
end
