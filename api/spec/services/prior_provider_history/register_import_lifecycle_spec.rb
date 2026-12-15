# frozen_string_literal: true

require "rails_helper"

# p3.03 (#869): payroll.register_import gates history for a second tax year,
# every lifecycle step is scoped to the history's own tax year, and history
# recorded under the switch keeps needing client administration to activate
# or reverse after the switch is turned off.
RSpec.describe "Prior-provider register import across tax years" do
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { ModuleSwitch::REGISTER_IMPORT_KEY }

  before do
    ActiveJob::Base.queue_adapter = :test
    # Native 2026 payroll is committed in December 2026; the 2027 history
    # (January 14 paid by the previous provider, takeover February 1) is
    # recorded in February 2027.
    travel_to(Time.utc(2026, 12, 10, 2))
    @company, @admin, @employees, @runs, @payload = history_fixture(period_count: 1, year: 2027, ss_wage_base: 192_300)
    @payload["takeover_on"] = "2027-02-01"
    @accountant = create(:user, company: @company, organization: @company.organization, role: "accountant")
    CompanyAssignment.create!(user: @accountant, company: @company, granted_by: @admin)
  end

  after do
    travel_back
    HistoricalImportSourceFile.where(company: @company).find_each { |file| R2StorageService.new.delete(file.storage_key) }
  end

  def commit_2026!
    @committed_2026 = commit_native_run!(@company, @admin, @employees, start_date: Date.new(2026, 12, 1),
      end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 18))
  end

  def february!
    travel_to(Time.utc(2027, 2, 10, 2))
  end

  def post_takeover_run!(status)
    run = create(:pay_period, company: @company, start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 18))
    run.update_columns(status: status, calculated_at: Time.current, approved_at: (Time.current if status == "approved"))
    run
  end

  def confirmation(**overrides)
    history_quarter_confirmation(**overrides)
  end

  describe "the switch" do
    it "is off by default, toggles on and off repeatedly on a live client, and never turns on in a practice copy" do
      expect(ModuleSwitch.on?(@company, key)).to be(false)
      first = register_import_on!(@company, @admin)
      expect(ModuleSwitch.on?(@company, key)).to be(true)
      register_import_off!(@company, @admin)
      expect(ModuleSwitch.on?(@company, key)).to be(false)
      second = register_import_on!(@company, @admin)
      register_import_off!(@company, @admin, reason: "Second pause")
      expect(ModuleSwitch.on?(@company, key)).to be(false)
      expect(CompanyModuleSwitch.where(company: @company, key: key).order(:id).pluck(:id)).to eq([ first.id, second.id ])

      practice = create(:company, organization: @company.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: @company, migration_rehearsal_status: "ready")
      practice_admin = create(:user, company: practice, organization: @company.organization, role: "org_admin")
      expect { ModuleSwitch.turn_on!(practice, key, actor: practice_admin, expected_id: nil) }
        .to raise_error(ModuleSwitch::Invalid, /practice copies/)
      expect(ModuleSwitch.on?(practice, key)).to be(false)
      expect(PriorProviderHistory::TaxYearScope.switch_on?(practice)).to be(false)
    end

    it "toggles on a demo company with advisory entitlements whether or not the organization's Firm Operations switch is on" do
      demo = create(:company, organization: @company.organization, demo: true, payroll_environment: "live")
      demo_admin = create(:user, company: demo, organization: @company.organization, role: "org_admin")
      expect(OrganizationModuleSwitch.where(organization_id: demo.organization_id, key: OrganizationModuleSwitch::FIRM_OPS_KEY)).not_to exist
      expect(PlatformEntitlements.for_company(demo).permits_switch?(key)).to be(true)
      register_import_on!(demo, demo_admin)
      expect(ModuleSwitch.on?(demo, key)).to be(true)
      register_import_off!(demo, demo_admin)
      expect(ModuleSwitch.on?(demo, key)).to be(false)
    end
  end

  describe "with committed 2026 payroll" do
    before { commit_2026! }

    it "refuses a 2027 import while the switch is off, through every starting endpoint" do
      february!
      plan = PriorProviderHistory::Plan.new(company: @company, payload: @payload).call
      expect(plan.errors.join).to include("Resolve every other payroll run")
      expect(PriorProviderHistory::Discovery.available?(@company)).to be(false)
      expect(PriorProviderHistory::Discovery.available?(@company, period: @runs.first)).to be(false)
      expect {
        PriorProviderHistory::Conversion.new(company: @company, actor: @admin, payload: @payload, preview_digest: plan.digest,
          idempotency_key: "off-history-2027", files: [ history_upload ], acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT).call
      }.to raise_error(ArgumentError, /Resolve every other payroll run/)
      expect(PriorProviderHistoryOnboarding.where(company: @company)).to be_empty
      expect(@runs.first.reload).to be_calculated
    end

    it "plans, converts, activates and reverses 2027 history under the switch without touching or being blocked by 2026" do
      register_import_on!(@company, @admin)
      february!
      uncommitted_2026 = create(:pay_period, company: @company, start_date: Date.new(2026, 12, 15), end_date: Date.new(2026, 12, 28), pay_date: Date.new(2026, 12, 31))
      before_2026 = tax_year_snapshot(@company, 2026)

      expect(PriorProviderHistory::Discovery.available?(@company, period: @runs.first)).to be(true)
      expect(PriorProviderHistory::Discovery.candidates(@company, tax_year: 2026)).to be_empty
      onboarding = convert_history(@company, @accountant, @payload)
      expect(onboarding).to have_attributes(tax_year: 2027, status: "converted", requires_admin_activation: true)
      expect(tax_year_snapshot(@company, 2026)).to eq(before_2026)

      activate_history(onboarding, @admin, quarter_confirmation: confirmation)
      expect(onboarding.reload.status).to eq("active")
      expect(HistoricalEmployeeYtdBalance.where(company: @company).pluck(:tax_year).uniq).to eq([ 2027 ])
      expect(tax_year_snapshot(@company, 2026)).to eq(before_2026)

      # Another year's uncommitted run never blocks the reversal either.
      expect(uncommitted_2026.reload).to be_draft
      reverse_history(onboarding, @admin)
      expect(onboarding.reload.status).to eq("reversed")
      expect(@runs.first.reload).to be_calculated
      expect(tax_year_snapshot(@company, 2026)).to eq(before_2026)
      # The undone history holds 2027 only.
      expect(PriorProviderHistoryOnboarding.unresolved_reversed_for(@company.id, tax_year: 2027)).to exist
      expect(uncommitted_2026.reload).to be_valid
      expect(@company.pay_periods.build(start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 18), status: "draft"))
        .not_to be_valid
    end

    it "keeps requiring client administration, and stays year-scoped, after the switch is turned off" do
      register_import_on!(@company, @admin)
      february!
      onboarding = convert_history(@company, @accountant, @payload)
      register_import_off!(@company, @admin)
      expect(onboarding.reload.requires_admin_activation).to be(true)

      expect { activate_history(onboarding, @accountant, quarter_confirmation: confirmation) }
        .to raise_error(PriorProviderHistory::Authorization::NotAuthorized, PriorProviderHistory::Authorization::ADMIN_ERROR_MESSAGE)
      expect { reverse_history(onboarding, @accountant) }
        .to raise_error(PriorProviderHistory::Authorization::NotAuthorized, PriorProviderHistory::Authorization::ADMIN_ERROR_MESSAGE)
      expect(onboarding.reload.status).to eq("converted")

      # No new cross-year starts while the switch is off.
      expect { PriorProviderHistory::TaxYearScope.ensure_cross_year_allowed!(@company, 2028, switch_on: PriorProviderHistory::TaxYearScope.switch_on?(@company)) }
        .to raise_error(ArgumentError, PriorProviderHistory::TaxYearScope::CROSS_YEAR_OFF_ERROR)

      # An administrator can still finish it, despite the committed 2026 run.
      activate_history(onboarding, @admin, quarter_confirmation: confirmation)
      expect(onboarding.reload.status).to eq("active")
      expect { reverse_history(onboarding, @accountant) }.to raise_error(PriorProviderHistory::Authorization::NotAuthorized)
      reverse_history(onboarding, @admin)
      expect(onboarding.reload.status).to eq("reversed")
      expect(PriorProviderHistoryOnboarding.unresolved_reversed_for(@company.id, tax_year: 2027)).to exist
      expect(PriorProviderHistoryOnboarding.unresolved_reversed_for(@company.id, tax_year: 2026)).not_to exist
    end
  end

  describe "activation checks in the target year" do
    before do
      register_import_on!(@company, @admin)
      february!
    end

    it "refuses an already-approved 2027 run upfront at plan and conversion, and lets an approved post-conversion run be unapproved through the lifecycle service" do
      approved = post_takeover_run!("approved")
      plan = PriorProviderHistory::Plan.new(company: @company, payload: @payload).call
      expect(plan.errors.join).to include("Unapprove the 2027 pay periods 2027-02-18")
      expect {
        PriorProviderHistory::Conversion.new(company: @company, actor: @admin, payload: @payload, preview_digest: plan.digest,
          idempotency_key: "approved-2027-blocked", files: [ history_upload ],
          acknowledgement: PriorProviderHistory::Conversion::ACKNOWLEDGEMENT).call
      }.to raise_error(ArgumentError, /Unapprove the 2027 pay periods 2027-02-18/)
      expect(PriorProviderHistoryOnboarding.where(company: @company)).to be_empty

      # Unapprove before conversion so conversion succeeds, then simulate an approved run existing at activation.
      PayPeriodLifecycleService.new(pay_period: approved, actor: @admin).unapprove!(reason: "Unapprove before history import")
      onboarding = convert_history(@company, @admin, @payload)
      approved.update_columns(status: "approved", approved_at: Time.current, approved_by_id: @admin.id)

      expect { activate_history(onboarding, @admin, quarter_confirmation: confirmation) }
        .to raise_error(ArgumentError, /Unapprove the 2027 pay periods 2027-02-18/)
      expect(onboarding.reload.status).to eq("converted")
      expect(HistoricalYtdBridge.where(company: @company)).to be_empty

      # Unapproving through the real lifecycle service succeeds even while the converted onboarding holds 2027.
      PayPeriodLifecycleService.new(pay_period: approved, actor: @admin).unapprove!(reason: "Recalculate after history activation")
      expect(approved.reload).to be_calculated

      activate_history(onboarding, @admin, quarter_confirmation: confirmation)
      expect(onboarding.reload.status).to eq("active")
      expect(approved.reload).to have_attributes(status: "draft", calculated_at: nil)
    end

    it "sends an already-calculated 2027 run back to draft during activation even when an earlier tax year still has a converted onboarding" do
      calculated = post_takeover_run!("calculated")
      other_year_batch = HistoricalImportBatch.create!(company: @company, created_by: @admin, applied_by: @admin, applied_at: Time.current,
        status: "applied", source_system: "prior_provider", source_label: "Earlier provider", bundle_digest: SecureRandom.hex(32),
        importer_version: PriorProviderHistory::SourceAdapter::VERSION)
      PriorProviderHistoryOnboarding.create!(company: @company, historical_import_batch: other_year_batch, created_by: @admin,
        tax_year: 2026, takeover_on: Date.new(2026, 7, 1), preview_digest: SecureRandom.hex(32), idempotency_key: "converted-2026",
        status: "converted", requires_admin_activation: true, evidence: { "payload" => {}, "source_run_ids" => [] })

      onboarding = convert_history(@company, @admin, @payload)
      expect(calculated.valid?(:payroll_calculation)).to be(false)

      activate_history(onboarding, @admin, quarter_confirmation: confirmation)
      expect(onboarding.reload.status).to eq("active")
      expect(calculated.reload).to have_attributes(status: "draft", calculated_at: nil)
      audit = AuditLog.find_by!(action: "prior_provider_history#activate", record_id: onboarding.id)
      expect(audit.metadata).to include("recalculation_required_pay_period_ids" => [ calculated.id ], "year_scoped" => true)
      # Forward transitions remain blocked while the earlier year's history is still unactivated.
      expect(calculated.valid?(:payroll_calculation)).to be(false)
    end

    it "refuses a 2027 run that overlaps the recorded history" do
      onboarding = convert_history(@company, @admin, @payload)
      overlapping = @company.pay_periods.build(start_date: Date.new(2027, 1, 10), end_date: Date.new(2027, 1, 24), pay_date: Date.new(2027, 2, 2), status: "draft")
      overlapping.save!(validate: false)
      expect { activate_history(onboarding, @admin, quarter_confirmation: confirmation) }
        .to raise_error(ArgumentError, /2027 pay periods 2027-02-02 overlap the recorded history/)
      expect(onboarding.reload.status).to eq("converted")
    end

    it "refuses a mid-quarter takeover without the filing and deposit custody confirmation, and records it when given" do
      onboarding = convert_history(@company, @admin, @payload)
      expect(onboarding.mid_quarter_takeover?).to be(true)
      expect { activate_history(onboarding, @admin, quarter_confirmation: nil) }.to raise_error(ArgumentError, /falls mid-quarter/)
      expect { activate_history(onboarding, @admin, quarter_confirmation: confirmation.merge("receipt_notes" => " ")) }.to raise_error(ArgumentError, /falls mid-quarter/)
      expect { activate_history(onboarding, @admin, quarter_confirmation: confirmation(deposit_custody: "cornerstone")) }.to raise_error(ArgumentError, /falls mid-quarter/)
      expect(onboarding.reload.status).to eq("converted")

      activate_history(onboarding, @admin, quarter_confirmation: confirmation(filing_party: "external_provider", deposit_custody: "client"))
      expect(onboarding.reload).to have_attributes(status: "active", takeover_quarter_filing_party: "external_provider",
        takeover_quarter_deposit_custody: "client", takeover_quarter_confirmed_by: @admin)
      expect(onboarding.takeover_quarter_receipt_notes).to include("deposit confirmations")
      q1 = @company.payroll_filing_responsibilities.find_by!(tax_year: 2027, quarter: 1, filing_type: PayrollFilingResponsibility::QUARTERLY_FILING_TYPES.first)
      expect(q1.responsible_party).to eq("external_provider")
      expect(q1.notes).to include("remitted by the client, not Cornerstone")
      expect(@company.payroll_filing_responsibilities.where(tax_year: 2027, quarter: 2).pluck(:responsible_party).uniq).to eq([ "cornerstone" ])
    end

    it "needs no confirmation when the takeover starts a quarter" do
      @payload["takeover_on"] = "2027-04-01"
      onboarding = convert_history(@company, @admin, @payload)
      expect(onboarding.mid_quarter_takeover?).to be(false)
      activate_history(onboarding, @admin, quarter_confirmation: nil)
      expect(onboarding.reload).to have_attributes(status: "active", takeover_quarter_confirmed_at: nil)
      expect(@company.payroll_filing_responsibilities.where(tax_year: 2027, quarter: 1).pluck(:responsible_party).uniq).to eq([ "external_provider" ])
    end
  end

  it "keeps single-year history unbound and unscoped when the switch stays off" do
    february!
    onboarding = convert_history(@company, @accountant, @payload)
    expect(onboarding.requires_admin_activation).to be(false)
    activate_history(onboarding, @accountant)
    expect(onboarding.reload.status).to eq("active")
  end

  it "refuses a cross-year start for history-only clients while the switch is off" do
    february!
    prior = HistoricalImportBatch.create!(company: @company, created_by: @admin, applied_by: @admin, applied_at: Time.current,
      status: "applied", source_system: "prior_provider", source_label: "Earlier provider", bundle_digest: SecureRandom.hex(32),
      importer_version: PriorProviderHistory::SourceAdapter::VERSION)
    create(:historical_paycheck, company: @company, employee: @employees.first, historical_import_batch: prior,
      pay_date: Date.new(2026, 6, 30), period_start: Date.new(2026, 6, 16), period_end: Date.new(2026, 6, 29))
    expect(PriorProviderHistory::TaxYearScope.other_year_activity?(@company, 2027)).to be(true)
    expect(PriorProviderHistory::Plan.new(company: @company, payload: @payload).call.errors.join)
      .to include(PriorProviderHistory::TaxYearScope::CROSS_YEAR_OFF_ERROR)
    register_import_on!(@company, @admin)
    expect(PriorProviderHistory::Plan.new(company: @company, payload: @payload).call.errors).to be_empty
  end
end
