# frozen_string_literal: true

require "rails_helper"

# A test, practice or promoted copy drops the link to the run a correction
# corrects, so the one-day rule follows the run it was copied from. The copies
# take regular-cycle runs only, so a corrective paycheck is never copied.
RSpec.describe "One-day correction runs in test, practice and promoted copies" do
  let(:organization) { create(:organization) }
  let(:source_company) { create(:company, organization: organization, name: "Single Day Copy Source") }
  let(:actor) { create(:user, company: source_company, organization: organization, role: "admin") }
  let(:maps) { { pay_schedules: {}, workweeks: {}, employees: {} } }
  let(:one_day) { Date.new(2026, 12, 24) }

  def practice_cloner
    TrainingReplay::Cloner.new(company: workspace("training_replay"), actor: actor)
  end

  def workspace(purpose)
    batch = if purpose == "migration_rehearsal"
      create(:historical_import_batch, company: source_company, status: "locked", importer_version: "legacy-test-importer")
    end
    create(:company, organization: organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: purpose,
      migration_rehearsal_status: "pending", migration_source_company: source_company, migration_source_batch: batch)
  end

  # A rehearsal's runs are never committed; promotion takes calculated ones.
  def finished(company)
    company.payroll_environment == "migration_rehearsal" ? { status: "calculated" } : { status: "committed", committed_at: Time.current }
  end

  def bonus_in(company)
    PayPeriod.create!(company: company, run_purpose: "bonus", includes_base_salary: false, includes_recurring_items: false,
      start_date: one_day, end_date: one_day, pay_date: one_day, **finished(company))
  end

  def correction_of(source)
    PayPeriod.create!(company: source.company, run_purpose: "correction", run_purpose_source: "system_correction",
      source_pay_period: source, correction_status: "correction", includes_base_salary: false, includes_recurring_items: false,
      start_date: source.start_date, end_date: source.end_date, pay_date: source.pay_date, **finished(source.company))
  end

  def regular_in(company)
    PayPeriod.create!(company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27),
      pay_date: Date.new(2026, 12, 31), **finished(company))
  end

  def expect_one_day_refused(copy)
    copy.end_date = copy.start_date
    expect(copy).not_to be_valid
    expect(copy.errors[:end_date].join).to include("Only a bonus, commission or off-cycle tips run can be a single day")
  end

  describe TestWorkspace::Cloner do
    let(:target) { workspace("sandbox") }
    let(:cloner) { described_class.new(company: target, actor: actor) }

    it "copies a one-day bonus correction run" do
      correction = correction_of(bonus_in(source_company))
      copy = cloner.send(:create_period!, correction, maps)
      expect(copy).to be_persisted
      expect(copy).to have_attributes(start_date: one_day, end_date: one_day, source_pay_period_id: nil,
        test_workspace_source_pay_period_id: correction.id)
    end

    it "still refuses a one-day copy of a regular run or its correction" do
      regular = regular_in(source_company)
      expect_one_day_refused(cloner.send(:create_period!, regular, maps))
      expect_one_day_refused(cloner.send(:create_period!, correction_of(regular), maps))
    end
  end

  describe TrainingReplay::Cloner do
    let(:target) { workspace("training_replay") }
    let(:cloner) { described_class.new(company: target, actor: actor) }

    it "copies a one-day bonus correction run as a practice run" do
      copy = cloner.send(:create_period!, correction_of(bonus_in(source_company)), maps, role: "practice", status: "draft")
      expect(copy).to be_persisted
      expect(copy).to have_attributes(start_date: one_day, end_date: one_day, source_pay_period_id: nil)
    end

    it "still refuses a one-day copy of a regular run or its correction" do
      regular = regular_in(source_company)
      expect_one_day_refused(cloner.send(:create_period!, regular, maps, role: "practice", status: "draft"))
      expect_one_day_refused(cloner.send(:create_period!, correction_of(regular), maps, role: "practice", status: "draft"))
    end
  end

  describe MigrationPromotion::Apply do
    let(:rehearsal) { workspace("migration_rehearsal") }
    let(:apply) do
      described_class.new(rehearsal: rehearsal, actor: actor, acknowledgement: "", payment_dispositions: {})
    end

    it "promotes a one-day bonus correction run from a rehearsal" do
      correction = correction_of(bonus_in(rehearsal))
      copy = apply.send(:copy_period!, correction, maps, payment_disposition: "record_only")
      expect(copy).to be_persisted
      expect(copy).to have_attributes(company_id: source_company.id, start_date: one_day, end_date: one_day,
        source_pay_period_id: nil, promotion_source_pay_period_id: correction.id)
    end

    it "still refuses a one-day promoted copy of a regular run or its correction" do
      regular = regular_in(rehearsal)
      expect_one_day_refused(apply.send(:copy_period!, correction_of(regular), maps, payment_disposition: "record_only"))
      expect_one_day_refused(apply.send(:copy_period!, regular, maps, payment_disposition: "record_only"))
    end
  end

  # Approving or noting a copy runs scoped to its own company, where the run it
  # came from (another company's) can't be read.
  it "keeps a saved one-day copy editable without reading the run it came from" do
    correction = correction_of(bonus_in(source_company))
    copy = practice_cloner.send(:create_period!, correction, maps, role: "practice", status: "draft").reload
    allow(copy).to receive(:single_day_allowed?).and_return(false)

    expect(copy.update(notes: "Checked")).to be(true)
    copy.run_purpose = "regular"
    expect(copy).not_to be_valid
    expect(copy.errors[:end_date]).to be_present
  end

  it "stops at a loop of copy links" do
    first = correction_of(bonus_in(source_company))
    second = correction_of(first)
    first.update_columns(source_pay_period_id: nil, promotion_source_pay_period_id: second.id)
    second.update_columns(source_pay_period_id: nil, promotion_source_pay_period_id: first.id)

    expect(second.reload).not_to be_single_day_allowed
  end

  it "stops at a loop of correction links" do
    first = bonus_in(source_company)
    second = correction_of(first)
    first.update_columns(run_purpose: "correction", source_pay_period_id: second.id)
    second.update_columns(end_date: second.start_date)

    expect(second.reload).not_to be_single_day_allowed
  end
end
