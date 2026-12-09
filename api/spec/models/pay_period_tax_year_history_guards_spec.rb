# frozen_string_literal: true

require "rails_helper"

# p3.02 (#867): recorded, imported or undone history never holds payroll in an
# earlier tax year (the pay date's year). A 2027 batch never blocks 2026 draft
# saves, 2026 calculations or 2026 corrective paychecks. History still waiting
# for activation also holds later years. Since p3.03 (#869) converted history
# bound to admin activation (recorded under payroll.register_import) is
# activated and reversed within its own tax year, so it allows earlier-year
# runs; unbound single-year history still holds every year, because its
# activation and reversal refuse while any run exists. Unbridged imported
# history of any year holds a client's first run, since the bridge preview
# also refuses once any run exists.
RSpec.describe "PayPeriod history guards scoped by pay-date tax year" do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2027, 2, 10, 2)) { example.run } }

  def build_period(company, pay_date, start_date: pay_date - 13, end_date: pay_date - 5)
    company.pay_periods.build(start_date: start_date, end_date: end_date, pay_date: pay_date, status: "draft")
  end

  # Recorded prior-provider history for one tax year, converted or active
  # (opening balances bridged through the given period end and pay date).
  # bound: recorded with the admin-activation binding, as Conversion always
  # records history for a client with payroll in another year.
  def record_history!(company, actor, year:, active:, through: [ Date.new(year, 1, 14), Date.new(year, 1, 20) ], bound: false)
    batch = HistoricalImportBatch.create!(company: company, created_by: actor, applied_by: actor, applied_at: Time.current,
      status: "applied", source_system: "prior_provider", source_label: "Previous Payroll Provider",
      bundle_digest: SecureRandom.hex(32), importer_version: PriorProviderHistory::SourceAdapter::VERSION)
    HistoricalPayPeriod.create!(company: company, historical_import_batch: batch, external_key: "provider-#{year}",
      source_label: batch.source_label, period_type: "regular", paycheck_count: 0,
      start_date: Date.new(year, 1, 1), end_date: through.first, pay_date: through.last)
    onboarding = PriorProviderHistoryOnboarding.create!(company: company, historical_import_batch: batch, created_by: actor,
      tax_year: year, takeover_on: through.last + 1, preview_digest: SecureRandom.hex(32), requires_admin_activation: bound,
      idempotency_key: "history-#{year}-#{SecureRandom.hex(6)}", evidence: { "payload" => {}, "source_run_ids" => [] })
    return onboarding unless active

    batch.update!(status: "locked", locked_at: Time.current, locked_by: actor)
    batch.historical_ytd_bridges.create!(company: company, prior_provider_history_onboarding: onboarding, created_by: actor,
      plan_digest: onboarding.preview_digest, status: "applied", applied_at: Time.current, applied_by: actor,
      apply_acknowledgement: PriorProviderHistory::Activation::ACKNOWLEDGEMENT, reconciliation_summary: {},
      preview_summary: { "through_period_end" => through.first.iso8601, "through_pay_date" => through.last.iso8601 })
    onboarding.update!(status: "active", activated_at: Time.current, activated_by: actor)
    onboarding
  end

  describe "prior-provider history recorded for 2027" do
    before do
      @company, @actor, @employees, @runs, @payload = history_fixture(period_count: 1, year: 2027, ss_wage_base: 192_300)
    end

    after do
      HistoricalImportSourceFile.where(company: @company).find_each { |file| R2StorageService.new.delete(file.storage_key) }
    end

    it "holds only 2027 runs while history bound to admin activation waits for activation" do
      ModuleSwitch.turn_on!(@company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: @actor, expected_id: nil)
      onboarding = convert_history(@company, @actor, @payload)
      expect(onboarding).to have_attributes(status: "converted", tax_year: 2027, requires_admin_activation: true)

      earlier = build_period(@company, Date.new(2026, 12, 18))
      expect(earlier).to be_valid
      earlier.save!
      expect(earlier).to be_valid(:payroll_calculation)

      target = build_period(@company, Date.new(2027, 3, 12))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Activate or reverse the converted prior-provider history/)
      expect(earlier.update(start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 26), pay_date: Date.new(2027, 3, 5))).to be(false)
      expect(earlier.errors[:base]).to include(/Activate or reverse the converted prior-provider history/)
    end

    it "holds every year while unbound single-year history waits for activation" do
      onboarding = convert_history(@company, @actor, @payload)
      expect(onboarding).to have_attributes(status: "converted", requires_admin_activation: false)

      earlier = build_period(@company, Date.new(2026, 12, 18))
      expect(earlier).not_to be_valid
      expect(earlier.errors[:base]).to include(/Activate or reverse the converted prior-provider history/)
    end

    it "bounds only 2027 pay dates once the opening balances are active" do
      onboarding = convert_history(@company, @actor, @payload)
      activate_history(onboarding, @actor)
      through_pay_date = @runs.first.pay_date

      expect(build_period(@company, Date.new(2026, 12, 18))).to be_valid
      expect(build_period(@company, Date.new(2026, 12, 18))).to be_valid(:payroll_calculation)

      inside = build_period(@company, through_pay_date, start_date: through_pay_date - 20, end_date: through_pay_date - 10)
      expect(inside).not_to be_valid
      expect(inside.errors[:pay_date]).to include(/must be after the recorded prior-provider history/)
      expect(build_period(@company, Date.new(2027, 2, 26), start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14))).to be_valid
    end

    it "keeps the undone-history hold on 2027 only" do
      onboarding = convert_history(@company, @actor, @payload)
      activate_history(onboarding, @actor)
      reverse_history(onboarding.reload, @actor)
      expect(PriorProviderHistoryOnboarding.unresolved_reversed_for(@company.id, tax_year: 2027)).to exist

      expect(build_period(@company, Date.new(2026, 12, 18))).to be_valid
      target = build_period(@company, Date.new(2027, 3, 12))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Record and activate replacement prior-provider history/)
    end
  end

  describe "earlier-year history waiting for activation or a bridge" do
    let(:company) { create(:company, historical_payroll_enabled: true) }
    let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }

    it "holds a 2027 pay period while 2026 history is converted, and releases it once active" do
      onboarding = record_history!(company, actor, year: 2026, active: false)

      target = build_period(company, Date.new(2027, 1, 22))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Activate or reverse the converted prior-provider history/)

      onboarding.update!(status: "active", activated_at: Time.current, activated_by: actor)
      expect(build_period(company, Date.new(2027, 1, 22))).to be_valid
    end
  end

  describe "two active years of recorded history (J3.1)" do
    let(:company) { create(:company, historical_payroll_enabled: true) }
    let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }

    before do
      record_history!(company, actor, year: 2025, active: true, through: [ Date.new(2025, 6, 30), Date.new(2025, 6, 30) ])
      record_history!(company, actor, year: 2026, active: true, through: [ Date.new(2026, 6, 30), Date.new(2026, 6, 30) ])
    end

    it "saves a July 2025 draft after the 2025 history while June 2025 and January 2026 stay blocked" do
      july = build_period(company, Date.new(2025, 7, 20), start_date: Date.new(2025, 7, 1), end_date: Date.new(2025, 7, 15))
      expect(july).to be_valid
      july.save!

      june = build_period(company, Date.new(2025, 7, 3), start_date: Date.new(2025, 6, 16), end_date: Date.new(2025, 6, 30))
      expect(june).not_to be_valid
      expect(june.errors[:start_date]).to include(/must be after the recorded prior-provider history ending 06\/30\/2025/)

      january = build_period(company, Date.new(2026, 1, 20), start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 15))
      expect(january).not_to be_valid
      expect(january.errors[:pay_date]).to include(/must be after the recorded prior-provider history paid through 06\/30\/2026/)
    end
  end

  describe "locked imported history" do
    let(:company) { create(:company, historical_payroll_enabled: true) }
    let(:actor) { create(:user, company: company, organization: company.organization, role: "admin") }
    let(:employee) { create(:employee, company: company) }

    def locked_batch!(year:, bridge_through: nil, adjusted: false)
      batch = create(:historical_import_batch, company: company, status: "locked", locked_at: Time.current, tax_wage_reconciliation: { "passed" => true })
      paycheck = create(:historical_paycheck, employee: employee, company: company, historical_import_batch: batch,
        pay_date: Date.new(year, 1, 20), period_start: Date.new(year, 1, 1), period_end: Date.new(year, 1, 14))
      if bridge_through
        bootstrap = create(:historical_client_bootstrap, company: company, historical_import_batch: batch, status: "applied")
        HistoricalYtdBridge.create!(company: company, historical_import_batch: batch, historical_client_bootstrap: bootstrap,
          status: "applied", plan_digest: SecureRandom.hex(16),
          preview_summary: { "through_period_end" => bridge_through.first.iso8601, "through_pay_date" => bridge_through.last.iso8601 },
          reconciliation_summary: { "passed" => true }, applied_at: Time.current, applied_by: actor,
          apply_acknowledgement: QuickbooksHistory::YtdBridgeApplyService::ACKNOWLEDGEMENT)
      end
      adjust!(paycheck) if adjusted
      batch
    end

    def adjust!(paycheck)
      HistoricalPaycheckAdjustment.create!(company: company, historical_paycheck: paycheck, created_by: actor, kind: "correction",
        effective_pay_date: paycheck.pay_date, filing_year: paycheck.pay_date.year, filing_quarter: 1,
        reason: "Correct source wages after review", idempotency_key: "tax-year-guard-#{paycheck.id}",
        gross_pay: 100, adjusted_gross: 100, net_pay: 100, total_payroll_cost: 100)
    end

    it "holds a first run of either year while 2027 history is unbridged, then never holds a 2026 run" do
      locked_batch!(year: 2027)

      # A first run in any year would leave the 2027 bridge unpreparable.
      [ Date.new(2027, 3, 12), Date.new(2026, 12, 18) ].each do |pay_date|
        first_run = build_period(company, pay_date)
        expect(first_run).not_to be_valid
        expect(first_run.errors[:base]).to include(/Activate the verified historical YTD opening balances before starting live payroll/)
      end

      # A client that already runs payroll keeps saving 2026 runs.
      build_period(company, Date.new(2026, 11, 20)).save!(validate: false)
      expect(build_period(company, Date.new(2026, 12, 18))).to be_valid
    end

    it "holds the first 2027 pay period while 2026 history is unbridged, as before for a client with runs" do
      locked_batch!(year: 2026)

      target = build_period(company, Date.new(2027, 3, 12))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Activate the verified historical YTD opening balances before starting live payroll/)

      # A client that already runs payroll keeps running it; the bridge
      # preview refuses once any run exists, so a hold could never lift.
      build_period(company, Date.new(2026, 12, 18)).save!(validate: false)
      expect(build_period(company, Date.new(2027, 3, 12))).to be_valid
    end

    it "requires the revised bridge only for pay dates in the adjusted year" do
      locked_batch!(year: 2027, bridge_through: [ Date.new(2027, 1, 14), Date.new(2027, 1, 20) ], adjusted: true)

      expect(build_period(company, Date.new(2026, 12, 18))).to be_valid(:payroll_calculation)

      target = build_period(company, Date.new(2027, 3, 12))
      target.save!
      expect(target).not_to be_valid(:payroll_calculation)
      expect(target.errors[:base]).to include(/revised historical YTD bridge/)
    end

    it "still refuses a work period that starts inside an earlier year's history" do
      locked_batch!(year: 2026, bridge_through: [ Date.new(2026, 12, 31), Date.new(2026, 12, 31) ])

      crossing = build_period(company, Date.new(2027, 1, 8), start_date: Date.new(2026, 12, 28), end_date: Date.new(2027, 1, 3))
      expect(crossing).not_to be_valid
      expect(crossing.errors[:start_date]).to include(/must be after the imported QuickBooks history/)
      expect(build_period(company, Date.new(2027, 1, 15), start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 10))).to be_valid
    end

    it "keeps every batch in force for a pay period without a pay date" do
      locked_batch!(year: 2027, bridge_through: [ Date.new(2027, 1, 14), Date.new(2027, 1, 20) ])

      undated = company.pay_periods.build(start_date: Date.new(2027, 1, 5), end_date: Date.new(2027, 1, 12), status: "draft")
      undated.valid?
      expect(undated.errors[:start_date]).to include(/must be after the imported QuickBooks history/)
    end
  end

  describe "2026 corrective paychecks while 2027 history is pending or active" do
    include_context "corrective payroll ledger fixtures", tax_year: 2026, correction_date: Date.new(2026, 2, 2)

    it "issues a 2026 corrective paycheck while 2027 history waits for activation, and still holds 2027 runs" do
      original!
      record_history!(company, actor, year: 2027, active: false, bound: true)

      correction = issue(hours_worked: 70)
      expect(correction).to be_persisted
      expect(correction.pay_period.pay_date).to eq(Date.new(2026, 2, 2))
      expect(build_period(company, Date.new(2026, 12, 18))).to be_valid

      target = build_period(company, Date.new(2027, 3, 12))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Activate or reverse the converted prior-provider history/)
    end

    it "issues a 2026 corrective paycheck after 2027 history is active, and still bounds 2027 runs" do
      original!
      record_history!(company, actor, year: 2027, active: true)

      correction = issue(hours_worked: 70)
      expect(correction).to be_persisted
      expect(correction.pay_period.pay_date.year).to eq(2026)

      inside = build_period(company, Date.new(2027, 1, 16), start_date: Date.new(2027, 1, 2), end_date: Date.new(2027, 1, 9))
      expect(inside).not_to be_valid
      expect(inside.errors[:pay_date]).to include(/must be after the recorded prior-provider history/)
    end
  end
end
