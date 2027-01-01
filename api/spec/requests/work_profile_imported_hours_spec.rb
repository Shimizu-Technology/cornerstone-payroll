# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Two-rate work profiles and imported payroll", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, organization: company.organization, role: :admin) }
  let(:employee) { create(:employee, :hourly, company: company, pay_rate: 20, hire_date: Date.new(2026, 1, 1)) }
  let(:workweek) do
    CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
      effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
      confirmed_by: actor, confirmed_at: Time.current, notes: "Confirmed Sunday workweek")
  end
  let(:period) do
    create(:pay_period, company: company, company_workweek: workweek, start_date: Date.new(2026, 11, 16),
      end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 4))
  end
  let(:new_start) { Date.new(2026, 12, 1) } # Inside the run's last workweek, Nov 29–Dec 5.

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 4, 10)) { example.run } }

  before do
    ensure_verified_test_tax_years(2026)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfilesController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfilesController).to receive(:current_user).and_return(actor)
  end

  def import_hours!
    pdf = build_revel_pdf([ { name: "#{employee.last_name}, #{employee.first_name}", regular_hours: 40,
      overtime_hours: 2, regular_pay: 800, overtime_pay: 60 } ], period_start: period.start_date, period_end: period.end_date)
    importer = PayrollImport::ImportService.new(period, actor: actor)
    preview = File.open(pdf, "rb") { |file| importer.preview(pdf_file: file, excel_records: []) }
    expect(importer.apply!(matched: preview.fetch(:matched)).fetch(:errors)).to be_empty
    expect(period.reload.payroll_items.sole).to have_attributes(hours_worked: 40, overtime_hours: 2, gross_pay: 860)
  end

  def payroll_snapshot
    TenantScope.with_company(company.id) do
      [ period.reload.attributes, period.payroll_items.sole.reload.attributes,
        PayrollSourceFreshness.new(period).status_payload,
        PayrollSourceSeal.where(pay_period: period).order(:id).map(&:attributes) ]
    end
  end

  def save_setting!
    post "/api/v1/admin/employees/#{employee.id}/work_profiles", as: :json, params: {
      work_profile: { effective_on: new_start.iso8601, pay_basis: "hourly", overtime_status: "nonexempt",
        timekeeping_mode: "imported", source: "operator_confirmed", mixed_rate_pay_basis: EmployeeWorkProfile::WEIGHTED_AVERAGE_PAY_BASIS }
    }
    expect(response).to have_http_status(:created), response.body
    expect(EmployeeWorkProfile.for_date(employee.id, new_start)).to be_verified_weighted_mixed_rate
  end

  it "preserves an imported run's pay, freshness and absence of seals" do
    import_hours!
    previous = payroll_snapshot
    expect(previous[2]).to include("state" => "not_applicable")
    expect(previous[3]).to be_empty

    save_setting!

    expect(payroll_snapshot).to eq(previous)
  end

  it "preserves pay, freshness and the existing seals on a committed imported run with an overlapping last workweek" do
    old = create(:employee_work_profile, employee: employee, effective_on: employee.hire_date, confirmed_by: actor)
    import_hours!
    TenantScope.with_company(company.id) do
      # A clock subject makes source seals applicable, but all the paid hours came from the import.
      TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      lifecycle = PayPeriodLifecycleService.new(pay_period: period, actor: actor)
      lifecycle.approve!
      lifecycle.commit!
    end
    expect(period.reload).to be_committed
    previous = payroll_snapshot
    expect(previous[2]).to include("state" => "fresh", "stage" => "commit")
    expect(previous[3].pluck("stage")).to contain_exactly("staff_approval", "commit")

    save_setting!

    expect(old.reload.ends_on).to eq(new_start - 1.day)
    expect(payroll_snapshot).to eq(previous)
  end
end
