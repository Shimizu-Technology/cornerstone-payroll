# frozen_string_literal: true

require "rails_helper"

# Payroll usability 4a-ii: a bonus is often paid on one day, and staff were
# told "End date must be after start date". Bonus, commission and off-cycle
# tips runs may be a single day; every run that pays hours keeps a real span.
RSpec.describe "Single-day bonus and off-cycle runs", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:organization) { create(:organization) }
  let(:company) { Company.create!(name: "Single Day Test Company", organization: organization) }
  let(:other_company) { Company.create!(name: "Other Single Day Company", organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin") }
  let(:one_day) { { start_date: "2026-12-24", end_date: "2026-12-24", pay_date: "2026-12-24" } }

  def act_as(user, scope = company)
    stub_portal_user(Api::V1::Admin::PayPeriodsController, user, scope)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(user.id)
  end

  def create_run(purpose)
    post "/api/v1/admin/pay_periods", params: {
      pay_period: one_day.merge(run_purpose: purpose, includes_base_salary: false, includes_recurring_items: false)
    }, as: :json
  end

  context "as payroll staff" do
    before { act_as(admin) }

    %w[bonus commission off_cycle_tips].each do |purpose|
      it "creates a one-day #{purpose} run" do
        create_run(purpose)

        expect(response).to have_http_status(:created), response.body
        period = PayPeriod.find_by!(company: company, run_purpose: purpose)
        expect([ period.start_date, period.end_date ]).to eq([ Date.new(2026, 12, 24) ] * 2)
      end
    end

    %w[regular final adjustment].each do |purpose|
      it "still refuses a one-day #{purpose} run, saying which runs can be one day" do
        create_run(purpose)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.body).to include("Only a bonus, commission or off-cycle tips run can be a single day")
        expect(PayPeriod.where(company: company, run_purpose: purpose)).not_to exist
      end
    end

    it "never accepts an end before the start, whatever the run" do
      post "/api/v1/admin/pay_periods", params: {
        pay_period: { start_date: "2026-12-24", end_date: "2026-12-23", pay_date: "2026-12-24", run_purpose: "bonus",
                      includes_base_salary: false, includes_recurring_items: false }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("must be on or after start date")
    end

    it "refuses turning a one-day bonus draft into a regular run" do
      create_run("bonus")
      period = PayPeriod.find_by!(company: company, run_purpose: "bonus")

      patch "/api/v1/admin/pay_periods/#{period.id}", params: {
        pay_period: { run_purpose: "regular", includes_base_salary: true, includes_recurring_items: true }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(period.reload.run_purpose).to eq("bonus")
    end

    it "refuses shrinking a draft correction of a regular run to one day by calling it a bonus" do
      source = PayPeriod.create!(company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27),
        pay_date: Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)
      source.update_columns(correction_status: "voided", voided_at: Time.current, void_reason: "Wrong hours")
      draft = PayPeriodCorrectionService.create_correction_run!(source_pay_period: source, actor: admin, reason: "Redo it")

      patch "/api/v1/admin/pay_periods/#{draft.id}", params: { pay_period: one_day.merge(run_purpose: "bonus") }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("can be a single day")
      expect(draft.reload).to have_attributes(start_date: source.start_date, end_date: source.end_date, run_purpose: "correction")
    end

    it "can't touch another company's one-day run" do
      foreign = PayPeriod.create!(company: other_company, run_purpose: "bonus", includes_base_salary: false,
        includes_recurring_items: false, start_date: Date.new(2026, 12, 24), end_date: Date.new(2026, 12, 24),
        pay_date: Date.new(2026, 12, 24))

      patch "/api/v1/admin/pay_periods/#{foreign.id}", params: { pay_period: { notes: "Not yours" } }, as: :json

      expect(response).to have_http_status(:not_found)
      expect(foreign.reload.notes).to be_blank
    end
  end

  it "refuses a view-only client" do
    viewer = create(:user, organization: organization, company: company, role: "client", client_access_level: "viewer")
    CompanyAssignment.create!(user: viewer, company: company)
    act_as(viewer)

    create_run("bonus")

    expect(response.status).to be_in([ 401, 403 ])
    expect(PayPeriod.where(company: company)).not_to exist
  end

  it "refuses an employee" do
    worker = create(:user, organization: organization, company: company, role: "employee")
    act_as(worker)

    create_run("bonus")

    expect(response.status).to be_in([ 401, 403 ])
    expect(PayPeriod.where(company: company)).not_to exist
  end

  describe "runs that correct a one-day run" do
    let(:bonus) do
      PayPeriod.create!(company: company, run_purpose: "bonus", includes_base_salary: false, includes_recurring_items: false,
        start_date: Date.new(2026, 12, 24), end_date: Date.new(2026, 12, 24), pay_date: Date.new(2026, 12, 24))
    end
    let(:regular) do
      PayPeriod.create!(company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27),
        pay_date: Date.new(2026, 12, 31))
    end

    def correction_of(source)
      PayPeriod.new(company: company, run_purpose: "correction", run_purpose_source: "system_correction",
        correction_status: "correction", source_pay_period: source, includes_base_salary: false,
        includes_recurring_items: false, start_date: source.start_date, end_date: source.start_date, pay_date: source.pay_date)
    end

    it "lets the correction run and the corrective paycheck of a one-day bonus keep its one day" do
      expect(correction_of(bonus)).to be_single_day_allowed
      expect(correction_of(correction_of(bonus).tap { |run| run.save!(validate: false) })).to be_single_day_allowed
      supplemental = PayPeriod.new(company: company, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: bonus)
      expect(supplemental).to be_single_day_allowed
    end

    # Every purpose a draft correction can be changed to, for each kind of run it corrects.
    PayPeriod::RUN_PURPOSES.each do |purpose|
      one_time = purpose == "correction" || purpose.in?(PayPeriod::SINGLE_DAY_RUN_PURPOSES)

      it "#{one_time ? 'lets' : 'does not let'} a correction of a one-day bonus be one day as #{purpose}" do
        run = correction_of(bonus).tap { |draft| draft.run_purpose = purpose }
        expect(run.single_day_allowed?).to be(one_time)
      end

      it "never lets a correction of a regular run be one day as #{purpose}" do
        run = correction_of(regular).tap { |draft| draft.run_purpose = purpose }
        expect(run.single_day_allowed?).to be(false)
      end
    end

    it "refuses turning a saved one-day correction of a bonus into a regular run" do
      act_as(admin)
      bonus.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current, void_reason: "Wrong amount")
      draft = PayPeriodCorrectionService.create_correction_run!(source_pay_period: bonus.reload, actor: admin, reason: "Redo it")

      patch "/api/v1/admin/pay_periods/#{draft.id}", params: { pay_period: { run_purpose: "regular" } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("can be a single day")
      expect(draft.reload.run_purpose).to eq("correction")
    end

    it "does not follow a correction link into another company" do
      foreign = PayPeriod.create!(company: other_company, run_purpose: "bonus", includes_base_salary: false,
        includes_recurring_items: false, start_date: Date.new(2026, 12, 24), end_date: Date.new(2026, 12, 24),
        pay_date: Date.new(2026, 12, 24))
      expect(correction_of(foreign)).not_to be_single_day_allowed
    end

    it "does not let a correction of a regular run shrink to one day" do
      expect(correction_of(regular)).not_to be_single_day_allowed
      expect(PayPeriod.new(company: company, cycle: "supplemental", run_purpose: "correction", corrects_pay_period: regular))
        .not_to be_single_day_allowed
    end
  end
end
