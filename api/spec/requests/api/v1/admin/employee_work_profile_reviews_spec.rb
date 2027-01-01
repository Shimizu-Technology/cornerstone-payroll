# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::EmployeeWorkProfileReviews", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:org_admin) { create(:user, company: company, organization: company.organization, role: :org_admin, name: "Olive Admin") }
  let(:manager) { create(:user, company: company, organization: company.organization, role: :manager, name: "Mara Manager") }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: :accountant, name: "Abe Accountant") }
  let(:current_user) { manager }
  let(:rate_average) { EmployeeWorkProfile::WEIGHTED_AVERAGE_PAY_BASIS }

  # Thursday Dec 24, 2026. The open pay period starts Wednesday Dec 16, so
  # its first legal workweek (Sunday start) begins Dec 13.
  let(:today) { Date.new(2026, 12, 24) }
  let(:coverage_start) { "2026-12-13" }

  let!(:hourly) do
    create(:employee, company: company, department: nil, first_name: "Hana", last_name: "Hourly",
      employment_type: "hourly", pay_rate: 18.5, hire_date: Date.new(2026, 3, 2))
  end
  let!(:salaried) do
    create(:employee, :salary, company: company, department: nil, first_name: "Sam", last_name: "Salary",
      hire_date: Date.new(2026, 1, 5))
  end
  let!(:confirmed) do
    create(:employee, company: company, department: nil, first_name: "Cora", last_name: "Confirmed",
      employment_type: "hourly", hire_date: Date.new(2025, 6, 1))
  end
  let!(:inactive) do
    create(:employee, company: company, department: nil, first_name: "Ina", last_name: "Inactive", status: "inactive")
  end

  around { |example| travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 24, 10)) { example.run } }

  before do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 12, 2), end_date: Date.new(2026, 12, 15), pay_date: Date.new(2026, 12, 18))
    create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29), pay_date: Date.new(2027, 1, 1))
    create(:employee_work_profile, employee: confirmed, confirmed_by: manager)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController)
      .to receive(:current_user).and_return(current_user)
  end

  def hourly_fields(overrides = {})
    {
      effective_on: coverage_start, pay_basis: "hourly", overtime_status: "nonexempt",
      timekeeping_mode: "manual", source: "operator_confirmed"
    }.merge(overrides)
  end

  def exempt_salary_fields(overrides = {})
    {
      effective_on: coverage_start, pay_basis: "salary", overtime_status: "exempt",
      exemption_category: "administrative",
      exemption_reason: "Owner confirmed the administrative duties and salary tests.",
      standard_weekly_hours: 40, timekeeping_mode: "schedule_with_exceptions", source: "operator_confirmed",
      daily_schedule: { sunday: 0, monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0 }
    }.merge(overrides)
  end

  def needs_review_salary_profile!(employee = salaried, effective_on: Date.new(2026, 1, 5), **attrs)
    create(:employee_work_profile, employee: employee, overtime_status: "needs_review", exemption_category: nil,
      exemption_reason: nil, effective_on: effective_on, **attrs)
  end

  # A contractor waiting on their W-9 (the database keeps them inactive with no pay).
  def w9_intake_attributes
    { employment_type: "contractor", status: "inactive", pay_rate: 0, w9_intake_pending: true }
  end

  def confirm!(rows)
    post "/api/v1/admin/employee_work_profile_reviews/confirm", params: { rows: rows }, as: :json
  end

  def list_rows
    get "/api/v1/admin/employee_work_profile_reviews"
    response.parsed_body.dig("data", "rows").index_by { |row| row["employee_id"] }
  end

  describe "GET /api/v1/admin/employee_work_profile_reviews" do
    it "shows distinct rates in effect today and excludes another company's workers" do
      create(:employee_wage_rate, employee: hourly, rate: 20, is_primary: true)
      create(:employee_wage_rate, employee: hourly, rate: 20)
      create(:employee_wage_rate, employee: hourly, rate: nil)
      create(:employee_wage_rate, employee: confirmed, rate: 20, is_primary: true)
      create(:employee_wage_rate, employee: confirmed, rate: 30, active: false)
      outsider = create(:employee, company: create(:company, organization: company.organization))

      rows = list_rows
      expect(rows.fetch(hourly.id)).to include("multiple_hourly_rates" => false)
      expect(rows.fetch(confirmed.id)).to include("multiple_hourly_rates" => false)
      expect(rows).not_to have_key(outsider.id)

      create(:employee_wage_rate, employee: hourly, rate: 30)
      expect(list_rows.fetch(hourly.id)).to include("multiple_hourly_rates" => true)
    end

    it "lists active workers with their status and a suggestion starting at the open pay period's first workweek" do
      create(:employee, company: company, department: nil, first_name: "Wren", last_name: "Intake", **w9_intake_attributes)

      get "/api/v1/admin/employee_work_profile_reviews"

      expect(response).to have_http_status(:ok)
      data = response.parsed_body["data"]
      rows = data["rows"].index_by { |row| row["employee_id"] }
      expect(rows.keys).to contain_exactly(hourly.id, salaried.id, confirmed.id)
      expect(data).to include("counts" => { "suggested" => 2, "confirmed" => 1 }, "can_confirm" => true, "max_rows" => 200,
        "open_period_start" => "2026-12-16", "coverage_start" => coverage_start)

      hourly_row = rows.fetch(hourly.id)
      expect(hourly_row).to include("status" => "suggested", "fixable" => true, "current_profile" => nil,
        "earliest_effective_on" => "2026-03-02", "suggested_effective_on" => coverage_start)
      expect(hourly_row["pay_rate"].to_d).to eq(18.5.to_d)
      expect(hourly_row["suggestion"]).to include("effective_on" => coverage_start, "pay_basis" => "hourly",
        "overtime_status" => "nonexempt", "timekeeping_mode" => "manual", "salary_covers_weekly_hours" => nil)

      salary_suggestion = rows.fetch(salaried.id)["suggestion"]
      expect(salary_suggestion).to include("pay_basis" => "salary", "overtime_status" => "needs_review",
        "timekeeping_mode" => "schedule_with_exceptions", "effective_on" => coverage_start, "exemption_category" => nil)
      expect(salary_suggestion["standard_weekly_hours"]).to eq(40)
      expect(salary_suggestion["daily_schedule"]["monday"]).to eq(8)

      expect(rows.fetch(confirmed.id)).to include("status" => "confirmed", "suggestion" => nil, "fixable" => false)
      expect(rows.fetch(confirmed.id).dig("current_profile", "confirmed_by_name")).to eq("Mara Manager")
    end

    it "reads the company's legal workweeks once, however many workers are listed" do
      3.times { |index| create(:employee, company: company, department: nil, first_name: "Extra#{index}", hire_date: Date.new(2026, 1, 5)) }
      queries = []
      counter = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("company_workweeks") }

      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get "/api/v1/admin/employee_work_profile_reviews" }

      expect(response).to have_http_status(:ok)
      expect(queries.size).to eq(1)
    end

    def usage_queries
      queries = []
      counter = lambda do |*, payload|
        # Column lookups on first load (SCHEMA) aren't history reads.
        queries << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].match?(/payroll_items|timekeeping_shift_review_decisions/)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get "/api/v1/admin/employee_work_profile_reviews" }
      expect(response).to have_http_status(:ok)
      queries
    end

    it "reads no payroll or time-review history when a replacement clears every row" do
      # Older unconfirmed profiles could be confirmed in place, but a
      # replacement from Dec 13 already clears each row.
      3.times do |index|
        extra = create(:employee, company: company, department: nil, first_name: "Extra#{index}", hire_date: Date.new(2026, 1, 5))
        create(:employee_work_profile, employee: extra, effective_on: Date.new(2026, 1, 5), confirmation_status: "needs_confirmation",
          confirmed_by: nil, confirmed_at: nil)
      end

      expect(list_rows.values.map { |row| row["mode"] }.uniq).to eq([ "replace" ])
      expect(usage_queries).to be_empty
    end

    it "reads payroll and time-review history once for every row that needs the in-place check" do
      [ hourly, salaried ].each do |employee|
        create(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 12, 13), confirmation_status: "needs_confirmation",
          confirmed_by: nil, confirmed_at: nil)
      end

      queries = usage_queries

      expect(list_rows.values_at(hourly.id, salaried.id).map { |row| row["mode"] }).to eq(%w[confirm_existing confirm_existing])
      expect(queries.count { |sql| sql.include?("timekeeping_shift_review_decisions") }).to eq(1)
      expect(queries.count { |sql| sql.include?("payroll_items") }).to eq(1)
    end

    it "saves nothing while listing" do
      expect { get "/api/v1/admin/employee_work_profile_reviews" }.not_to change(EmployeeWorkProfile, :count)
    end

    it "needs action for a confirmed salary profile whose overtime status still needs review, without pre-filling exempt" do
      needs_review_salary_profile!

      row = list_rows.fetch(salaried.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => true,
        "earliest_effective_on" => "2026-01-06", "suggested_effective_on" => coverage_start)
      expect(row["status_reason"]).to match(/overtime status still needs review/i)
      expect(row["suggestion"]).to include("overtime_status" => "needs_review", "exemption_category" => nil, "exemption_reason" => nil)
    end

    it "never pre-fills exempt from an unconfirmed profile" do
      create(:employee_work_profile, employee: salaried, effective_on: Date.new(2026, 1, 5), confirmation_status: "needs_confirmation",
        confirmed_by: nil, confirmed_at: nil)

      row = list_rows.fetch(salaried.id)
      expect(row["status_reason"]).to match(/never confirmed/)
      expect(row["suggestion"]).to include("overtime_status" => "needs_review", "exemption_category" => nil, "exemption_reason" => nil)
    end

    it "always suggests eligible for overtime for an hourly worker, even from a needs-review profile" do
      create(:employee_work_profile, employee: hourly, overtime_status: "needs_review", effective_on: Date.new(2026, 3, 2))

      row = list_rows.fetch(hourly.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => true)
      expect(row["suggestion"]).to include("overtime_status" => "nonexempt", "effective_on" => coverage_start)
    end

    it "does not call a profile confirmed when it starts after the open pay period's first workweek" do
      mid_period = create(:employee, company: company, department: nil, first_name: "Mia", last_name: "Midperiod", hire_date: Date.new(2026, 1, 5))
      future = create(:employee, company: company, department: nil, first_name: "Fia", last_name: "Future", hire_date: Date.new(2026, 1, 5))
      on_time = create(:employee, company: company, department: nil, first_name: "Tia", last_name: "Ontime", hire_date: Date.new(2026, 1, 5))
      create(:employee_work_profile, employee: mid_period, effective_on: today)
      create(:employee_work_profile, employee: future, effective_on: Date.new(2027, 1, 4))
      create(:employee_work_profile, employee: on_time, effective_on: Date.new(2026, 12, 13))

      rows = list_rows
      expect(rows.fetch(mid_period.id)).to include("status" => "needs_confirmation", "fixable" => false, "suggestion" => nil)
      expect(rows.fetch(mid_period.id)["status_reason"]).to match(/starts on Dec 24, 2026, after the open pay period's first workweek \(Dec 13, 2026\)/)
      expect(rows.fetch(mid_period.id)["status_reason"]).to match(/existing profile's dates need correcting/)
      # The floor is Dec 25, but a new profile has to start on a workweek
      # boundary, so the date that decides it is Dec 27.
      expect(rows.fetch(mid_period.id)["status_reason"]).to match(/no earlier than Dec 27, 2026, so it can't cover Dec 13, 2026/)
      expect(rows.fetch(future.id)).to include("status" => "needs_confirmation", "fixable" => false)
      expect(rows.fetch(on_time.id)["status"]).to eq("confirmed")
    end

    it "starts after ended history instead of the hire date" do
      create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 3, 2), ends_on: Date.new(2026, 11, 30))

      row = list_rows.fetch(hourly.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => true,
        "earliest_effective_on" => "2026-12-01", "suggested_effective_on" => coverage_start)
      expect(row["status_reason"]).to match(/ended on Nov 30, 2026/)
    end

    it "starts at today's workweek when no pay period is open" do
      PayPeriod.where(company: company, status: "draft").delete_all

      get "/api/v1/admin/employee_work_profile_reviews"

      expect(response.parsed_body["data"]).to include("open_period_start" => nil, "coverage_start" => "2026-12-20")
      expect(response.parsed_body.dig("data", "rows").find { |row| row["employee_id"] == hourly.id }["suggested_effective_on"]).to eq("2026-12-20")
    end

    it "does not call a worker confirmed when two profiles split a workweek in a way payroll can't price" do
      split = create(:employee, :salary, company: company, department: nil, first_name: "Sid", last_name: "Split", hire_date: Date.new(2026, 1, 5))
      aligned = create(:employee, :salary, company: company, department: nil, first_name: "Al", last_name: "Aligned", hire_date: Date.new(2026, 1, 5))
      hourly_split = create(:employee, company: company, department: nil, first_name: "Hal", last_name: "Hourlysplit", hire_date: Date.new(2026, 1, 5))
      # Exempt through Wednesday Dec 16, eligible for overtime from Thursday Dec 17: one workweek, two treatments.
      create(:employee_work_profile, employee: split, effective_on: Date.new(2026, 1, 5), ends_on: Date.new(2026, 12, 16))
      create(:employee_work_profile, employee: split, effective_on: Date.new(2026, 12, 17), overtime_status: "nonexempt",
        exemption_category: nil, exemption_reason: nil)
      # The same change on a workweek boundary after the open pay period's
      # legal workweeks (Dec 13 to Jan 2) is fine.
      create(:employee_work_profile, employee: aligned, effective_on: Date.new(2026, 1, 5), ends_on: Date.new(2027, 1, 2))
      create(:employee_work_profile, employee: aligned, effective_on: Date.new(2027, 1, 3), overtime_status: "nonexempt",
        exemption_category: nil, exemption_reason: nil)
      # Two hourly profiles price the same way, so a mid-week change doesn't block.
      create(:employee_work_profile, employee: hourly_split, effective_on: Date.new(2026, 1, 5), ends_on: Date.new(2026, 12, 16))
      create(:employee_work_profile, employee: hourly_split, effective_on: Date.new(2026, 12, 17), timekeeping_mode: "imported")

      rows = list_rows
      expect(rows.fetch(split.id)).to include("status" => "needs_confirmation", "fixable" => false, "suggestion" => nil)
      expect(rows.fetch(split.id)["status_reason"]).to match(
        /split the workweek of Dec 13, 2026: one ends on Dec 16, 2026 and the next starts on Dec 17, 2026/
      )
      expect(rows.fetch(aligned.id)["status"]).to eq("confirmed")
      expect(rows.fetch(hourly_split.id)["status"]).to eq("confirmed")
    end

    def worker!(trait = nil, name:)
      create(:employee, *[ trait ].compact, company: company, department: nil, first_name: name, last_name: "Synthetic", hire_date: Date.new(2026, 1, 5))
    end

    def handover!(employee, ends_on:, starts_on:, before: {}, after: {})
      # The ended profile records the pay type it had, which may differ from
      # the employee record now (saved the way a replacement closes it).
      first = build(:employee_work_profile, employee: employee, effective_on: Date.new(2026, 1, 5), ends_on: ends_on, **before)
      first.save!(context: EmployeeWorkProfile::CLOSE_FOR_REPLACEMENT)
      second = create(:employee_work_profile, employee: employee, effective_on: starts_on, **after)
      [ first, second ]
    end

    def salary_nonexempt
      { overtime_status: "nonexempt", exemption_category: nil, exemption_reason: nil }
    end

    it "holds back a salaried worker whose profile changes inside the open pay period, even on a workweek boundary" do
      # Salary time allocation refuses more than one profile across the open
      # period's legal workweeks (Dec 13 to Jan 2), boundary or not.
      boundary = worker!(:salary, name: "Bo")
      handover!(boundary, ends_on: Date.new(2026, 12, 19), starts_on: Date.new(2026, 12, 20), after: salary_nonexempt)

      row = list_rows.fetch(boundary.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false, "suggestion" => nil)
      expect(row["status_reason"]).to match(/changes inside the open pay period \(Dec 16, 2026 to Dec 29, 2026\)/)
      expect(row["status_reason"]).to match(/next pay period's first workweek \(Jan 3, 2027\), or handle this pay period manually/)
    end

    # The worksheet only mixes pay types from worked days, so a boundary
    # handover with no clocked time is payable; with clocked days on both
    # sides it is held (spec/requests/work_profile_worked_time_hold_spec.rb).
    it "doesn't hold an hourly-to-contractor change on a workweek boundary when no clocked time uses both" do
      switched = worker!(:contractor, name: "Cam")
      handover!(switched, ends_on: Date.new(2026, 12, 19), starts_on: Date.new(2026, 12, 20), before: { pay_basis: "hourly" })
      later = worker!(:contractor, name: "Lee")
      handover!(later, ends_on: Date.new(2027, 1, 2), starts_on: Date.new(2027, 1, 3), before: { pay_basis: "hourly" })

      rows = list_rows
      expect(rows.fetch(switched.id)["status"]).to eq("confirmed")
      expect(rows.fetch(later.id)["status"]).to eq("confirmed")
    end

    it "holds back a split workweek with days between the two profiles" do
      gap = worker!(:contractor, name: "Gia")
      # Hourly through Monday Dec 14, contractor from Wednesday Dec 16: the
      # worksheet scans the whole week of Dec 13 and blocks it.
      handover!(gap, ends_on: Date.new(2026, 12, 14), starts_on: Date.new(2026, 12, 16), before: { pay_basis: "hourly" })

      row = list_rows.fetch(gap.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false)
      expect(row["status_reason"]).to match(/split the workweek of Dec 13, 2026: one ends on Dec 14, 2026 and the next starts on Dec 16, 2026/)
    end

    it "holds back hourly-to-contractor and salary exempt-to-exempt splits in a later workweek" do
      contractor = worker!(:contractor, name: "Kit")
      handover!(contractor, ends_on: Date.new(2027, 1, 5), starts_on: Date.new(2027, 1, 6), before: { pay_basis: "hourly" })
      exempt = worker!(:salary, name: "Eve")
      handover!(exempt, ends_on: Date.new(2027, 1, 5), starts_on: Date.new(2027, 1, 6), after: { exemption_category: "executive" })

      rows = list_rows
      [ contractor, exempt ].each do |employee|
        expect(rows.fetch(employee.id)).to include("status" => "needs_confirmation", "fixable" => false)
        expect(rows.fetch(employee.id)["status_reason"]).to match(/split the workweek of Jan 3, 2027/)
      end
    end

    context "with a Monday legal workweek" do
      before do
        company.company_workweeks.create!(starts_on_weekday: 1, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Employer confirmed workweek")
      end

      it "reads workweeks from Monday" do
        # Open period Dec 16 to 29: legal workweeks Mon Dec 14 to Sun Jan 3.
        on_boundary = worker!(:salary, name: "Mo")
        handover!(on_boundary, ends_on: Date.new(2027, 1, 3), starts_on: Date.new(2027, 1, 4), after: { exemption_category: "executive" })
        sunday = worker!(:salary, name: "Sun")
        handover!(sunday, ends_on: Date.new(2027, 1, 9), starts_on: Date.new(2027, 1, 10), after: { exemption_category: "executive" })

        get "/api/v1/admin/employee_work_profile_reviews"
        expect(response.parsed_body.dig("data", "coverage_start")).to eq("2026-12-14")
        rows = response.parsed_body.dig("data", "rows").index_by { |row| row["employee_id"] }
        expect(rows.fetch(on_boundary.id)["status"]).to eq("confirmed")
        # Sunday Jan 10 is the last day of the Monday Jan 4 workweek.
        expect(rows.fetch(sunday.id)).to include("status" => "needs_confirmation", "fixable" => false)
        expect(rows.fetch(sunday.id)["status_reason"]).to match(/split the workweek of Jan 4, 2027/)
      end
    end

    context "with a Wednesday legal workweek" do
      before do
        company.company_workweeks.create!(starts_on_weekday: 3, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: org_admin, confirmed_at: Time.current, notes: "Employer confirmed workweek")
      end

      it "reads workweeks from Wednesday" do
        # Open period Wed Dec 16 to Tue Dec 29: legal workweeks Dec 16 to Dec 29.
        on_boundary = worker!(:contractor, name: "Wes")
        handover!(on_boundary, ends_on: Date.new(2027, 1, 5), starts_on: Date.new(2027, 1, 6), before: { pay_basis: "hourly" })
        monday = worker!(:contractor, name: "Mia")
        handover!(monday, ends_on: Date.new(2027, 1, 3), starts_on: Date.new(2027, 1, 4), before: { pay_basis: "hourly" })

        get "/api/v1/admin/employee_work_profile_reviews"
        expect(response.parsed_body.dig("data", "coverage_start")).to eq("2026-12-16")
        rows = response.parsed_body.dig("data", "rows").index_by { |row| row["employee_id"] }
        expect(rows.fetch(on_boundary.id)["status"]).to eq("confirmed")
        expect(rows.fetch(monday.id)["status_reason"]).to match(/split the workweek of Dec 30, 2026/)
      end
    end

    it "offers to confirm an unconfirmed profile in place when a replacement can't cover its start" do
      profile = create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 12, 13),
        confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil)

      row = list_rows.fetch(hourly.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => true, "mode" => "confirm_existing",
        "profile_id" => profile.id, "suggested_effective_on" => "2026-12-13")
      expect(row["status_reason"]).to match(/keep its start date of Dec 13, 2026/)
      expect(row["suggestion"]).to include("effective_on" => "2026-12-13", "pay_basis" => "hourly", "overtime_status" => "nonexempt")
    end

    it "does not offer to confirm in place a profile committed payroll already used" do
      committed = PayPeriod.find_by!(company: company, status: "committed")
      create(:payroll_item, pay_period: committed, employee: hourly)
      create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 12, 13),
        confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil)

      row = list_rows.fetch(hourly.id)
      expect(row).to include("fixable" => false, "mode" => "replace", "suggestion" => nil)
      expect(row["status_reason"]).to match(/Committed payroll already used this profile/)
    end

    it "does not suggest a mid-workweek start after a profile that ended mid-workweek" do
      create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 3, 2), ends_on: Date.new(2026, 12, 16))

      row = list_rows.fetch(hourly.id)
      expect(row).to include("status" => "needs_confirmation", "fixable" => false, "suggestion" => nil,
        "earliest_effective_on" => "2026-12-17", "suggested_effective_on" => "2026-12-20")
      expect(row["status_reason"]).to match(/ended on Dec 16, 2026/)
      expect(row["status_reason"]).to match(/no earlier than Dec 20, 2026, so it can't cover Dec 17, 2026/)
    end

    it "finds a practice copy's open pay period, which always runs in parallel" do
      allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true)
      allow_any_instance_of(Company).to receive(:contained?).and_return(false)
      PayPeriod.where(company: company, status: "draft").delete_all
      rehearsal = create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 29),
        pay_date: Date.new(2027, 1, 1))
      expect(rehearsal.reload.parallel_run).to be(true)

      get "/api/v1/admin/employee_work_profile_reviews"

      expect(response.parsed_body["data"]).to include("open_period_start" => "2026-12-16", "coverage_start" => coverage_start)
    end

    context "when signed in as an accountant without client management" do
      let(:current_user) { accountant }

      it "can read the list but is told it cannot confirm" do
        get "/api/v1/admin/employee_work_profile_reviews"

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", "can_confirm")).to be(false)
      end
    end

    it "says it cannot confirm in a read-only practice company" do
      allow_any_instance_of(Company).to receive(:test_workspace?).and_return(true)
      allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true)
      allow_any_instance_of(Company).to receive(:test_workspace_read_only?).and_return(true)
      allow_any_instance_of(Company).to receive(:contained?).and_return(false)

      get "/api/v1/admin/employee_work_profile_reviews"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "can_confirm")).to be(false)
    end
  end

  describe "POST /api/v1/admin/employee_work_profile_reviews/confirm" do
    it "confirms every row in one go and audits each profile like the single endpoint" do
      expect {
        confirm!([
          { employee_id: hourly.id, expected_current_profile_id: nil, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) },
          { employee_id: salaried.id, expected_current_profile_id: nil, work_profile: exempt_salary_fields }
        ])
      }.to change(EmployeeWorkProfile, :count).by(2)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "confirmed").map { |row| row["employee_id"] }).to contain_exactly(hourly.id, salaried.id)
      [ hourly, salaried ].each do |employee|
        expect(employee.employee_work_profiles.find_by!(ends_on: nil))
          .to have_attributes(confirmation_status: "confirmed", confirmed_by_id: manager.id, source: "operator_confirmed")
      end

      audits = AuditLog.where(action: "employee_work_profiles#create").order(:id)
      expect(audits.map(&:record_id)).to match_array(EmployeeWorkProfile.where(employee: [ hourly, salaried ]).ids)
      expect(audits.map(&:subject_name)).to contain_exactly("Hana Hourly", "Sam Salary")
      audits.each do |audit|
        expect(audit).to have_attributes(record_type: "employee_work_profiles", company_id: company.id,
          user_id: manager.id, actor_name: "Mara Manager")
        expect(audit.metadata).to include("bulk_confirmation" => true, "bulk_row_count" => 2)
        expect(audit.metadata["changed_fields"]).to include("work_profile.overtime_status", "work_profile.effective_on")
      end
      expect(AuditLog.where(action: "employee_work_profile_reviews#confirm")).to be_empty
      hourly_profile = hourly.employee_work_profiles.sole
      expect(hourly_profile).to be_verified_weighted_mixed_rate
      expect(audits.find { |audit| audit.record_id == hourly_profile.id }.metadata).to include("mixed_rate_pay_basis" => rate_average)
    end

    it "saves nothing when a worker is ineligible for the two-rate choice" do
      old = create(:employee_work_profile, employee: hourly)
      expect {
        confirm!([
          { employee_id: hourly.id, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) },
          { employee_id: salaried.id, work_profile: exempt_salary_fields(mixed_rate_pay_basis: rate_average) }
        ])
      }.not_to change(EmployeeWorkProfile, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("row_errors", 0, "error")).to match(/only available for hourly employees eligible for overtime/)
      expect(old.reload.ends_on).to be_nil
      expect(AuditLog.where(action: "employee_work_profiles#create")).to be_empty
    end

    it "closes a current unconfirmed profile the same way the single endpoint does" do
      old = needs_review_salary_profile!

      confirm!([ { employee_id: salaried.id, expected_current_profile_id: old.id, work_profile: exempt_salary_fields } ])

      expect(response).to have_http_status(:ok)
      expect(old.reload.ends_on).to eq(Date.new(2026, 12, 12))
      expect(salaried.employee_work_profiles.find_by!(ends_on: nil).overtime_status).to eq("exempt")
    end

    it "replaces an hourly profile after the worker moves to salary" do
      old = create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 3, 2))
      hourly.update_columns(employment_type: "salary", salary_type: "annual", pay_rate: 52_000)

      confirm!([ { employee_id: hourly.id, expected_current_profile_id: old.id, work_profile: exempt_salary_fields } ])

      expect(response).to have_http_status(:ok)
      expect(old.reload).to have_attributes(ends_on: Date.new(2026, 12, 12), pay_basis: "hourly")
      expect(hourly.employee_work_profiles.find_by!(ends_on: nil).pay_basis).to eq("salary")
    end

    it "saves nothing when one row fails, and returns that row's error" do
      expect {
        confirm!([
          { employee_id: hourly.id, work_profile: hourly_fields },
          { employee_id: salaried.id, work_profile: exempt_salary_fields(exemption_reason: "short") }
        ])
      }.not_to change(EmployeeWorkProfile, :count)

      expect(response).to have_http_status(:unprocessable_content)
      body = response.parsed_body
      expect(body["error"]).to match(/nothing was saved/i)
      expect(body["row_errors"].map { |row| row["employee_id"] }).to eq([ salaried.id ])
      expect(body["row_errors"].first.dig("details", "exemption_reason")).to be_present
      expect(AuditLog.where(action: "employee_work_profiles#create")).to be_empty
    end

    it "rejects an overtime status that still needs review" do
      confirm!([ { employee_id: salaried.id, work_profile: exempt_salary_fields(overtime_status: "needs_review", exemption_category: nil, exemption_reason: nil) } ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("row_errors", 0, "error")).to match(/exempt from overtime or eligible/)
      expect(EmployeeWorkProfile.where(employee: salaried)).to be_empty
    end

    it "rejects an exempt worker without a listed exemption category" do
      confirm!([
        { employee_id: salaried.id, work_profile: exempt_salary_fields(exemption_category: nil) },
        { employee_id: hourly.id, work_profile: hourly_fields }
      ])
      expect(response.parsed_body["row_errors"].map { |row| row["error"] }).to eq([ "Choose the exemption category for an exempt worker" ])

      confirm!([ { employee_id: salaried.id, work_profile: exempt_salary_fields(exemption_category: "seasonal") } ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("row_errors", 0, "error")).to eq("Choose a listed exemption category")
      expect(EmployeeWorkProfile.where(employee: [ salaried, hourly ])).to be_empty
    end

    it "rejects a salaried worker eligible for overtime without the covered hours and their basis" do
      confirm!([ { employee_id: salaried.id, work_profile: exempt_salary_fields(overtime_status: "nonexempt", exemption_category: nil, exemption_reason: nil) } ])

      expect(response).to have_http_status(:unprocessable_content)
      details = response.parsed_body.dig("row_errors", 0, "details")
      expect(details["salary_covers_weekly_hours"].join).to match(/must be confirmed/)
      expect(details["salary_coverage_reason"]).to be_present
    end

    it "keeps the single path's exemption rules: an hourly worker cannot be exempt" do
      confirm!([ { employee_id: hourly.id, work_profile: hourly_fields(overtime_status: "exempt", exemption_category: "administrative", exemption_reason: "Reviewed by the owner in December.") } ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("row_errors", 0, "details", "overtime_status").join).to match(/cannot be exempt/)
    end

    it "keeps the single path's date rule and reports every failing row" do
      w9_intake = create(:employee, company: company, department: nil, **w9_intake_attributes)

      confirm!([
        { employee_id: confirmed.id, work_profile: hourly_fields(effective_on: "2025-06-01") },
        { employee_id: hourly.id, work_profile: hourly_fields(pay_basis: "salary") },
        { employee_id: inactive.id, work_profile: hourly_fields },
        { employee_id: w9_intake.id, work_profile: hourly_fields }
      ])

      expect(response).to have_http_status(:unprocessable_content)
      errors = response.parsed_body["row_errors"].index_by { |row| row["employee_id"] }
      expect(errors.keys).to contain_exactly(confirmed.id, hourly.id, inactive.id, w9_intake.id)
      expect(errors[confirmed.id]["error"]).to match(/must begin after the current profile/)
      expect(errors[hourly.id]["details"]["pay_basis"].join).to match(/must match/)
      expect(errors[inactive.id]["error"]).to match(/no longer active/)
      expect(errors[w9_intake.id]["error"]).to match(/no longer active/)
    end

    it "rejects a worker listed twice, a malformed row, an empty request and more than 200 rows" do
      confirm!([ { employee_id: hourly.id, work_profile: hourly_fields }, { employee_id: hourly.id, work_profile: hourly_fields } ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["row_errors"].map { |row| row["error"] }.uniq).to eq([ "This worker is listed more than once." ])

      confirm!([ { employee_id: hourly.id, work_profile: hourly_fields }, "bad" ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["row_errors"].map { |row| row["error"] }).to eq([ "This row does not name a worker." ])

      confirm!([])
      expect(response).to have_http_status(:unprocessable_content)

      confirm!(Array.new(201) { |index| { employee_id: index + 1, work_profile: hourly_fields } })
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Confirm at most 200 workers at a time.")
      expect(EmployeeWorkProfile.where(employee: hourly)).to be_empty
    end

    describe "confirming in place" do
      let!(:copy) do
        create(:employee_work_profile, employee: hourly, effective_on: Date.new(2026, 12, 13), overtime_status: "needs_review",
          confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil, source: "production_migration")
      end

      def confirm_in_place!(overrides = {})
        confirm!([ { employee_id: hourly.id, mode: "confirm_existing", profile_id: copy.id, expected_current_profile_id: copy.id,
          work_profile: { overtime_status: "nonexempt", mixed_rate_pay_basis: rate_average } }.merge(overrides) ])
      end

      it "audits the fields that actually changed, not the submitted keys" do
        confirm_in_place!

        audit = AuditLog.find_by!(action: "employee_work_profiles#confirm")
        expect(audit.metadata["changed_fields"]).to include("confirmation_status", "confirmed_at", "confirmed_by_id", "overtime_status")
        expect(audit.metadata["changed_fields"]).not_to include(a_string_starting_with("work_profile."))
      end

      it "keeps note text out of the bulk audit, recording only that notes changed" do
        copy.update_columns(notes: "Restricted lifecycle note before")

        confirm_in_place!(work_profile: { overtime_status: "nonexempt", notes: "Restricted lifecycle note after" })

        expect(response).to have_http_status(:ok)
        audit = AuditLog.find_by!(action: "employee_work_profiles#confirm")
        expect(audit.metadata.to_json).not_to include("Restricted lifecycle note")
        expect(audit.metadata).to include("notes_changed" => true)
      end

      it "takes the payroll commit lock order (organization, then company) before the workers and the usage read" do
        sql = []
        counter = ->(*, payload) { sql << payload[:sql] unless payload[:name] == "SCHEMA" }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { confirm_in_place! }

        expect(response).to have_http_status(:ok)
        order = [
          sql.index { |q| q.match?(/FROM "organizations".*FOR SHARE/m) },
          sql.index { |q| q.match?(/FROM "companies".*FOR SHARE/m) },
          sql.index { |q| q.match?(/FROM "employees".*FOR UPDATE/m) },
          sql.index { |q| q.include?(%(FROM "payroll_items")) }
        ]
        expect(order).to all(be_an(Integer))
        expect(order).to eq(order.sort)
      end

      it "confirms the profile where it stands, keeps its start date, and audits before and after" do
        confirm_in_place!

        expect(response).to have_http_status(:ok)
        expect(copy.reload).to have_attributes(effective_on: Date.new(2026, 12, 13), confirmation_status: "confirmed",
          overtime_status: "nonexempt", confirmed_by_id: manager.id, source: "production_migration")
        expect(hourly.employee_work_profiles.count).to eq(1)
        audit = AuditLog.find_by!(action: "employee_work_profiles#confirm")
        expect(audit).to have_attributes(user_id: manager.id, record_id: copy.id)
        expect(audit.metadata).to include("confirmed_in_place" => true, "bulk_confirmation" => true, "effective_on" => "2026-12-13")
        expect(audit.metadata.dig("before", "confirmation_status")).to eq("needs_confirmation")
        expect(audit.metadata.dig("before", "overtime_status")).to eq("needs_review")
        expect(audit.metadata.dig("after", "confirmation_status")).to eq("confirmed")
        expect(audit.metadata.dig("after", "overtime_status")).to eq("nonexempt")
        expect(audit.metadata.dig("after", "mixed_rate_pay_basis")).to eq(rate_average)
        expect(list_rows.fetch(hourly.id)["status"]).to eq("confirmed")
      end

      it "only records the overtime decision: a start date, hours or schedule in the row are ignored" do
        confirm_in_place!(work_profile: { overtime_status: "nonexempt", effective_on: "2026-12-20", timekeeping_mode: "imported" })

        expect(response).to have_http_status(:ok)
        expect(copy.reload).to have_attributes(effective_on: Date.new(2026, 12, 13), timekeeping_mode: "manual")
      end

      it "keeps the same rules as a new profile" do
        confirm_in_place!(work_profile: { overtime_status: "needs_review" })
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].first["error"]).to match(/exempt from overtime or eligible/)

        confirm_in_place!(work_profile: { overtime_status: "exempt", exemption_reason: "Owner confirmed the duties test." })
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].first["error"]).to match(/exemption category/)
        expect(copy.reload.confirmation_status).to eq("needs_confirmation")
      end

      it "is refused once committed payroll used the profile" do
        committed = PayPeriod.find_by!(company: company, status: "committed")
        create(:payroll_item, pay_period: committed, employee: hourly)

        confirm_in_place!

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].first["error"]).to match(/Committed payroll already used this profile/)
        expect(copy.reload.confirmation_status).to eq("needs_confirmation")
      end

      it "answers a stale current profile with 409 and saves nothing" do
        confirm_in_place!(expected_current_profile_id: copy.id + 1000)

        expect(response).to have_http_status(:conflict)
        expect(copy.reload.confirmation_status).to eq("needs_confirmation")
      end

      it "refuses an unknown action or a profile of another worker" do
        other = create(:employee_work_profile, employee: salaried, confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil)
        confirm_in_place!(profile_id: other.id)
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].first["error"]).to match(/could not be found/)

        confirm_in_place!(mode: "rewrite")
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].first["error"]).to match(/action is not valid/)
        expect(copy.reload.confirmation_status).to eq("needs_confirmation")
      end
    end

    it "rejects a current profile id that is not a single id, without saving" do
      [ { "id" => 1 }, [ 1 ], "abc" ].each do |bad|
        confirm!([ { employee_id: hourly.id, expected_current_profile_id: bad, work_profile: hourly_fields } ])

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["row_errors"].map { |row| row["error"] }).to eq([ "This row's current profile is not valid. Refresh the page and try again." ])
      end
      expect(EmployeeWorkProfile.where(employee: hourly)).to be_empty
    end

    it "does not confirm a worker from another company" do
      outsider = create(:employee, company: create(:company, organization: company.organization), department: nil)

      confirm!([ { employee_id: outsider.id, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) } ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(EmployeeWorkProfile.where(employee: outsider)).to be_empty
    end

    it "rolls back the whole batch with a refresh message when a profile changed since the page loaded" do
      old = needs_review_salary_profile!
      old.update_columns(ends_on: Date.new(2026, 12, 5))
      create(:employee_work_profile, employee: salaried, effective_on: Date.new(2026, 12, 6), overtime_status: "exempt")

      expect {
        confirm!([
          { employee_id: hourly.id, expected_current_profile_id: nil, work_profile: hourly_fields },
          { employee_id: salaried.id, expected_current_profile_id: old.id, work_profile: exempt_salary_fields }
        ])
      }.not_to change(EmployeeWorkProfile, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "stale_work_profile")
      expect(response.parsed_body["error"]).to match(/Refresh the page/)
      expect(response.parsed_body["row_errors"].map { |row| row["employee_id"] }).to eq([ salaried.id ])
    end

    it "answers a double submit with the stale message instead of a date error" do
      rows = [ { employee_id: hourly.id, expected_current_profile_id: nil, work_profile: hourly_fields } ]

      confirm!(rows)
      expect(response).to have_http_status(:ok)
      confirm!(rows)

      expect(response).to have_http_status(:conflict)
      expect(hourly.employee_work_profiles.count).to eq(1)
    end

    context "when signed in as an accountant without client management" do
      let(:current_user) { accountant }

      it "is forbidden and saves nothing" do
        expect { confirm!([ { employee_id: hourly.id, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) } ]) }.not_to change(EmployeeWorkProfile, :count)
        expect(response).to have_http_status(:forbidden)
      end
    end

    %w[manager viewer].each do |level|
      context "when signed in as a client #{level}" do
        let(:current_user) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: level) }

        it "is forbidden for both the list and confirm" do
          get "/api/v1/admin/employee_work_profile_reviews"
          expect(response).to have_http_status(:forbidden)

          expect { confirm!([ { employee_id: hourly.id, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) } ]) }.not_to change(EmployeeWorkProfile, :count)
          expect(response).to have_http_status(:forbidden)
        end
      end
    end

    context "as an employee" do
      let(:current_user) { create(:user, company: company, organization: company.organization, role: :employee) }

      it "cannot list the workers or set the choice" do
        get "/api/v1/admin/employee_work_profile_reviews"
        expect(response).to have_http_status(:forbidden)
        expect { confirm!([ { employee_id: hourly.id, work_profile: hourly_fields(mixed_rate_pay_basis: rate_average) } ]) }.not_to change(EmployeeWorkProfile, :count)
        expect(response).to have_http_status(:forbidden)
      end
    end

    context "when signed in as a manager assigned only to another company" do
      let(:other_company) { create(:company, organization: company.organization) }
      let(:current_user) do
        create(:user, company: other_company, organization: company.organization, role: :manager, explicit_company_assignments: true).tap do |user|
          CompanyAssignment.create!(user: user, company: other_company, granted_by: org_admin)
        end
      end

      it "is forbidden and saves nothing" do
        expect { confirm!([ { employee_id: hourly.id, work_profile: hourly_fields } ]) }.not_to change(EmployeeWorkProfile, :count)
        expect(response).to have_http_status(:forbidden)
      end
    end

    context "when signed in as a client manager (accountant with client management for this company)" do
      let(:current_user) { accountant }

      before { CompanyAssignment.create!(user: accountant, company: company, granted_by: org_admin, client_management: true) }

      it "can see it may confirm, and confirms" do
        get "/api/v1/admin/employee_work_profile_reviews"
        expect(response.parsed_body.dig("data", "can_confirm")).to be(true)

        confirm!([ { employee_id: hourly.id, work_profile: hourly_fields } ])

        expect(response).to have_http_status(:ok)
        expect(hourly.employee_work_profiles.find_by!(ends_on: nil).confirmed_by_id).to eq(accountant.id)
        expect(AuditLog.where(action: "employee_work_profiles#create").pluck(:user_id)).to eq([ accountant.id ])
      end
    end
  end
end
