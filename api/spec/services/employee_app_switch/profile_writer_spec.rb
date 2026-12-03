# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeAppSwitch::ProfileWriter do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: :org_admin) }
  let(:activated_at) { 3.days.ago.change(usec: 0) }

  it "keeps both earlier schedules' workbook defaults when splitting a new legacy baseline" do
    today = Date.new(2026, 8, 16)
    company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook])
    create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "manual",
      effective_on: today - 29, ends_on: today - 16, confirmed_by: actor)
    create(:company_pay_schedule, company: company, effective_on: today - 15, confirmed_by: actor)
    earlier = create(:pay_period, :committed, company: company,
      start_date: today - 29, end_date: today - 16, pay_date: today - 11)
    recent = create(:pay_period, :calculated, company: company,
      start_date: today - 15, end_date: today - 1, pay_date: today + 4)

    written = company.with_lock do
      described_class.apply!(company: company, actor: actor, today: today,
        values: { "employee_portal_enabled" => true }, reason: "Enable the synthetic employee app")
    end

    expect(written.first).to have_attributes(effective_on: today, employee_portal_enabled: true)
    expect(written.first.option_value("overtime.mode")).to eq("source_reports")
    expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: earlier))
      .to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")
    expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: recent))
      .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
  end

  it "continues to use retained pay-period schedules after an employee app switch changes only access" do
    today = Date.new(2026, 8, 10)
    transition = Date.new(2026, 8, 16)
    company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook])
    create(:company_pay_schedule, company: company, frequency: "biweekly", period_rule: "manual",
      effective_on: transition - 14, ends_on: transition - 1, confirmed_by: actor)
    create(:company_pay_schedule, company: company, effective_on: transition, confirmed_by: actor)
    earlier = create(:pay_period, :calculated, company: company,
      start_date: transition - 14, end_date: transition - 1, pay_date: transition + 4)
    later = create(:pay_period, company: company,
      start_date: transition, end_date: transition.end_of_month, pay_date: transition.end_of_month + 5)

    company.with_lock do
      described_class.apply!(company: company, actor: actor, today: today,
        values: { "employee_portal_enabled" => true }, reason: "Enable the synthetic employee app")
    end

    expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: earlier))
      .to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")
    expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: later))
      .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
    expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: later.end_date)).to be_passed
  end

  it "keeps a client-managed company client-managed when the switch splits today's version" do
    ClientOperatingProfile.create!(
      ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1)).merge(
        client_portal_enabled: true,
        employee_portal_enabled: true,
        options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } },
        lifecycle_mode_activated_at: activated_at
      )
    )
    expect(CompanyFeatures.for(company).employee_lifecycle_mode).to eq("client_managed")

    written = company.with_lock do
      described_class.apply!(company: company, actor: actor, values: { "employee_portal_enabled" => false }, reason: "Pause the employee app")
    end

    expect(written.map(&:version)).to eq([ 2 ])
    expect(written.first.lifecycle_mode_activated_at).to eq(activated_at)
    expect(CompanyFeatures.for(company.reload).employee_lifecycle_mode).to eq("client_managed")
  end
end
