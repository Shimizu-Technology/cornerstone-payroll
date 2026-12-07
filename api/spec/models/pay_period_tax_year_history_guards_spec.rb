# frozen_string_literal: true

require "rails_helper"

# p3.02 (#867): recorded, imported or undone history holds payroll only in its
# own tax year (the pay date's year). A 2027 batch never blocks 2026 draft
# saves, 2026 calculations or 2026 corrective paychecks.
RSpec.describe "PayPeriod history guards scoped by pay-date tax year" do
  include ActiveSupport::Testing::TimeHelpers

  around { |example| travel_to(Time.utc(2027, 2, 10, 2)) { example.run } }

  def build_period(company, pay_date, start_date: pay_date - 13, end_date: pay_date - 5)
    company.pay_periods.build(start_date: start_date, end_date: end_date, pay_date: pay_date, status: "draft")
  end

  describe "prior-provider history recorded for 2027" do
    before do
      @company, @actor, @employees, @runs, @payload = history_fixture(period_count: 1, year: 2027, ss_wage_base: 192_300)
    end

    after do
      HistoricalImportSourceFile.where(company: @company).find_each { |file| R2StorageService.new.delete(file.storage_key) }
    end

    it "holds only 2027 runs while the history waits for activation" do
      onboarding = convert_history(@company, @actor, @payload)
      expect(onboarding).to have_attributes(status: "converted", tax_year: 2027)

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

    it "holds unbridged 2027 history only for 2027 runs, even after 2026 runs exist" do
      locked_batch!(year: 2027)

      earlier = build_period(company, Date.new(2026, 12, 18))
      expect(earlier).to be_valid
      earlier.save!

      target = build_period(company, Date.new(2027, 3, 12))
      expect(target).not_to be_valid
      expect(target.errors[:base]).to include(/Activate the verified historical YTD opening balances before starting live payroll/)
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

    def record_target_year_history!(active:)
      batch = HistoricalImportBatch.create!(company: company, created_by: actor, applied_by: actor, applied_at: Time.current,
        status: "applied", source_system: "prior_provider", source_label: "Previous Payroll Provider",
        bundle_digest: SecureRandom.hex(32), importer_version: PriorProviderHistory::SourceAdapter::VERSION)
      HistoricalPayPeriod.create!(company: company, historical_import_batch: batch, external_key: "provider-2027-01",
        source_label: batch.source_label, period_type: "regular", paycheck_count: 0,
        start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 14), pay_date: Date.new(2027, 1, 20))
      onboarding = PriorProviderHistoryOnboarding.create!(company: company, historical_import_batch: batch, created_by: actor,
        tax_year: 2027, takeover_on: Date.new(2027, 2, 1), preview_digest: SecureRandom.hex(32),
        idempotency_key: "target-year-#{SecureRandom.hex(6)}", evidence: { "payload" => {}, "source_run_ids" => [] })
      return onboarding unless active

      batch.update!(status: "locked", locked_at: Time.current, locked_by: actor)
      batch.historical_ytd_bridges.create!(company: company, prior_provider_history_onboarding: onboarding, created_by: actor,
        plan_digest: onboarding.preview_digest, status: "applied", applied_at: Time.current, applied_by: actor,
        apply_acknowledgement: PriorProviderHistory::Activation::ACKNOWLEDGEMENT, reconciliation_summary: {},
        preview_summary: { "through_period_end" => "2027-01-14", "through_pay_date" => "2027-01-20" })
      onboarding.update!(status: "active", activated_at: Time.current, activated_by: actor)
      onboarding
    end

    it "issues a 2026 corrective paycheck while 2027 history waits for activation, and still holds 2027 runs" do
      original!
      record_target_year_history!(active: false)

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
      record_target_year_history!(active: true)

      correction = issue(hours_worked: 70)
      expect(correction).to be_persisted
      expect(correction.pay_period.pay_date.year).to eq(2026)

      inside = build_period(company, Date.new(2027, 1, 16), start_date: Date.new(2027, 1, 2), end_date: Date.new(2027, 1, 9))
      expect(inside).not_to be_valid
      expect(inside.errors[:pay_date]).to include(/must be after the recorded prior-provider history/)
    end
  end
end
