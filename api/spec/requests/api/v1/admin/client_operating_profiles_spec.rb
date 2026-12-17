# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::ClientOperatingProfiles", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLifecyclePr4Helpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(
      :company,
      organization: organization,
      name: "MoSa's Joint",
      client_payroll_approval_required: true,
      payroll_intake_source_types: [ "mosa_revel" ]
    )
  end

  describe "switching the operating profile to the hours workbook" do
    let(:org_admin) { create(:user, organization: organization, company: other_company, role: "org_admin") }
    let(:effective_on) { Date.new(2026, 8, 16) }
    let(:profile) do
      ClientOperatingProfile.create!(
        company: other_company, effective_on: Date.new(2026, 1, 1), version: 1, offering: "payroll_service",
        hours_source: "intake_adapter", intake_adapter: "spike_email", client_portal_enabled: false,
        employee_portal_enabled: false, options: { "overtime" => { "mode" => "weekly_split" } },
        reason: "Synthetic previous intake profile"
      )
    end

    def switch_to_workbook(frequency, end_date:, changes: {})
      other_company.update!(pay_frequency: frequency, payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      create(:pay_period, company: other_company, status: "draft", start_date: effective_on, end_date: end_date,
        pay_date: end_date + 4.days)
      sign_in_as(org_admin)

      patch "/api/v1/admin/companies/#{other_company.id}/operating_profile", params: {
        effective_on: effective_on.iso8601, lock_version: profile.lock_version, reason: "Use the synthetic hours workbook",
        changes: { "intake_adapter" => "cornerstone_workbook" }.merge(changes)
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.fetch("saved").fetch("options")
    end

    it "defaults the new semimonthly workbook profile to source reports without changing the previous profile's overtime" do
      options = switch_to_workbook("semimonthly", end_date: effective_on.end_of_month)
      expect(options).to include("overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" })
      expect(profile.reload.option_value("overtime.mode")).to eq("weekly_split")
    end

    it "preserves an explicit workbook overtime choice even when the old source used the same mode" do
      options = switch_to_workbook("semimonthly", end_date: effective_on.end_of_month,
        changes: { "overtime.mode" => "weekly_split" })
      expect(options).to include("overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" })
    end

    it "carries a saved per-format choice into the new workbook profile" do
      other_company.update!(payroll_intake_settings: {
        "cornerstone_workbook" => { "overtime_mode" => "source_reports", "workweek_alignment" => "aligned" }
      })

      options = switch_to_workbook("semimonthly", end_date: effective_on.end_of_month)
      expect(options).to include("overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "aligned" })
    end

    it "reports the draft's pinned workweek and portal format in the workbook checklist" do
      other_company.update!(payroll_intake_source_types: [ "cornerstone_workbook" ])
      workweek = other_company.company_workweeks.create!(starts_on_weekday: effective_on.wday, effective_on: effective_on - 14)
      create(:pay_period, company: other_company, start_date: effective_on, end_date: effective_on + 13, pay_date: effective_on + 18)
      sign_in_as(org_admin)
      path = "/api/v1/admin/companies/#{other_company.id}/operating_profile"

      get path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("workbook_setup")).to eq(
        "portal_selected" => true,
        "earliest_draft_date" => effective_on.iso8601,
        "drafts" => { effective_on.iso8601 => { "workweek_problem" => "Confirm the employer's legal overtime workweek before previewing payroll intake" } }
      )

      workweek.update!(confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current, notes: "Synthetic confirmation")
      get path
      expect(response.parsed_body.dig("workbook_setup", "drafts", effective_on.iso8601)).to eq("workweek_problem" => nil)
    end

    it "defaults the checklist to the earliest regular draft and uses the oldest draft for a shared start date" do
      other_company.update!(payroll_intake_source_types: [ "cornerstone_workbook" ])
      workweek = other_company.company_workweeks.create!(starts_on_weekday: effective_on.wday, effective_on: effective_on - 14)
      first = create(:pay_period, company: other_company, start_date: effective_on, end_date: effective_on + 13, pay_date: effective_on + 18)
      workweek.update!(ends_on: effective_on.prev_day)
      other_company.company_workweeks.create!(starts_on_weekday: effective_on.wday, effective_on: effective_on,
        confirmation_status: "confirmed", confirmed_by: org_admin, confirmed_at: Time.current, notes: "Synthetic confirmation")
      later = create(:pay_period, company: other_company, start_date: effective_on + 14, end_date: effective_on + 27, pay_date: effective_on + 32)
      create(:pay_period, company: other_company, start_date: effective_on, end_date: effective_on + 13, pay_date: effective_on + 18)
      expect(first.company_workweek).to eq(workweek)
      sign_in_as(org_admin)

      get "/api/v1/admin/companies/#{other_company.id}/operating_profile"

      expect(response).to have_http_status(:ok)
      setup = response.parsed_body.fetch("workbook_setup")
      expect(setup).to include(
        "earliest_draft_date" => effective_on.iso8601,
        "drafts" => {
          effective_on.iso8601 => { "workweek_problem" => "Confirm the employer's legal overtime workweek before previewing payroll intake" },
          later.start_date.iso8601 => { "workweek_problem" => nil }
        }
      )
    end

    it "exposes the workbook defaults by draft date and replaces an incompatible override when staff chooses source reports" do
      other_company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook],
        payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } })
      profile.update!(hours_source: "connected_app", intake_adapter: nil,
        options: { "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "aligned" } })
      create(:company_pay_schedule, company: other_company, effective_on: effective_on, confirmed_by: org_admin)
      create(:pay_period, company: other_company, status: "draft", start_date: effective_on - 15,
        end_date: effective_on - 2, pay_date: effective_on + 2)
      create(:pay_period, company: other_company, status: "draft", start_date: effective_on,
        end_date: effective_on.end_of_month, pay_date: effective_on.end_of_month + 5)
      sign_in_as(org_admin)
      path = "/api/v1/admin/companies/#{other_company.id}/operating_profile"

      get path
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("workbook_overtime_defaults")).to eq(
        effective_on.iso8601 => { "overtime_mode" => "weekly_split", "workweek_alignment" => "aligned" }
      )

      patch path, params: {
        effective_on: effective_on.iso8601, lock_version: profile.lock_version, reason: "Use source reports for the workbook",
        changes: { "hours_source" => "intake_adapter", "intake_adapter" => "cornerstone_workbook",
          "overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset" }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("saved", "options")).to include(
        "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" }
      )
      expect(other_company.reload.payroll_intake_settings.dig("cornerstone_workbook", "overtime_mode")).to eq("weekly_split")
    end

    { "weekly" => 6, "biweekly" => 13 }.each do |frequency, span|
      it "keeps #{frequency} workbook overtime at weekly split" do
        options = switch_to_workbook(frequency, end_date: effective_on + span.days)
        expect(options).to include("overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" })
      end
    end
  end

  describe "pay schedule changes for the hours workbook" do
    let(:org_admin) { create(:user, organization: organization, company: other_company, role: "org_admin") }
    let(:start_date) { Date.new(2026, 8, 16) }
    let(:transition) { Date.new(2026, 9, 1) }
    let(:scope) { Company.where(id: other_company.id) }

    before do
      other_company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
    end

    def start_schedule(frequency, effective_on:)
      create(:company_pay_schedule, company: other_company, frequency: frequency,
        period_rule: frequency == "biweekly" ? "manual" : "semimonthly",
        effective_on: effective_on, confirmed_by: org_admin)
    end

    {
      "biweekly" => [ "semimonthly", %w[weekly_split aligned], %w[source_reports warn_if_offset] ],
      "semimonthly" => [ "biweekly", %w[source_reports warn_if_offset], %w[weekly_split aligned] ]
    }.each do |frequency, (next_frequency, original_settings, next_settings)|
      it "keeps parity when a profile saved under #{frequency} starts using #{next_frequency} defaults" do
        schedule = start_schedule(frequency, effective_on: start_date - 1)
        end_date = frequency == "biweekly" ? start_date + 13 : start_date.end_of_month
        create(:pay_period, company: other_company, start_date: start_date, end_date: end_date, pay_date: end_date + 5)
        sign_in_as(org_admin)

        patch "/api/v1/admin/companies/#{other_company.id}/operating_profile", params: {
          effective_on: start_date.iso8601, lock_version: 0, reason: "Synthetic tip change",
          changes: { "tips.default" => "already_paid_out" }
        }, as: :json

        expect(response).to have_http_status(:ok), response.body
        saved = other_company.client_operating_profiles.find_by!(version: 2)
        expect(saved.inherits_legacy_workbook_defaults?).to be(true)
        keys = OperatingProfileCatalog::WORKBOOK_DEFAULT_KEYS
        expect(OperatingProfileCatalog.values_for(saved, on: start_date).values_at(*keys)).to eq(original_settings)

        schedule.update!(ends_on: transition - 1)
        start_schedule(next_frequency, effective_on: transition)

        expect(OperatingProfileCatalog.values_for(saved.reload, on: transition).values_at(*keys)).to eq(next_settings)
        expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: start_date).differences).to be_empty
        expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: transition).differences).to be_empty
      end
    end
  end

  it "shows the legacy workbook override and lets staff replace it before importing" do
    effective_on = Date.new(2026, 8, 16)
    other_company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook],
      payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } })
    period = create(:pay_period, company: other_company, start_date: effective_on,
      end_date: effective_on.end_of_month, pay_date: effective_on.end_of_month + 5)
    org_admin = create(:user, organization: organization, company: other_company, role: "org_admin")
    sign_in_as(org_admin)
    path = "/api/v1/admin/companies/#{other_company.id}/operating_profile"
    adapter = PayrollIntake::Adapters::CornerstoneWorkbook

    get path
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("history")).to be_empty
    expect(response.parsed_body.dig("effective", "options")).to include(
      "overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" }
    )
    expect { adapter.new(pay_period: period, company: other_company).validate_overtime_setting! }
      .to raise_error(adapter::IncompatibleOvertimeSettingError, /set Overtime calculation mode to Source reports/)

    patch path, params: {
      effective_on: effective_on.iso8601, lock_version: 0, reason: "Use source-reported overtime for the synthetic workbook",
      changes: { "overtime.mode" => "source_reports" }
    }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("saved", "options")).to include(
      "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" }
    )
    expect { adapter.new(pay_period: period, company: other_company.reload).validate_overtime_setting! }.not_to raise_error
  end

  it "explains how to fix incompatible overtime and workweek settings" do
    effective_on = Date.new(2026, 8, 16)
    other_company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook])
    create(:pay_period, company: other_company, start_date: effective_on, end_date: effective_on + 13, pay_date: effective_on + 18)
    org_admin = create(:user, organization: organization, company: other_company, role: "org_admin")
    profile = ClientOperatingProfile.create!(
      company: other_company, effective_on: effective_on - 1, version: 1, offering: "payroll_portals",
      hours_source: "intake_adapter", intake_adapter: "cornerstone_workbook", client_portal_enabled: true,
      employee_portal_enabled: false, options: { "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" } },
      reason: "Synthetic previous workbook profile"
    )
    sign_in_as(org_admin)
    path = "/api/v1/admin/companies/#{other_company.id}/operating_profile"
    params = { effective_on: effective_on.iso8601, lock_version: profile.lock_version, reason: "Use weekly split" }

    patch path, params: params.merge(changes: { "overtime.mode" => "weekly_split" }), as: :json
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body.fetch("error")).to eq(
      "Warn if offset requires Source reports. Set Overtime calculation mode to Source reports, or set Workweek alignment policy to Aligned."
    )
    expect(other_company.client_operating_profiles.pluck(:version)).to eq([ 1 ])

    patch path, params: params.merge(changes: { "overtime.mode" => "weekly_split", "workweek.alignment" => "aligned" }), as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("saved", "options")).to include(
      "overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" }
    )
  end

  it "keeps each earlier workbook period's schedule defaults when creating the initial profile" do
    transition = Date.new(2026, 8, 1)
    other_company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook])
    org_admin = create(:user, organization: organization, company: other_company, role: "org_admin")
    create(:company_pay_schedule, company: other_company, frequency: "biweekly", period_rule: "manual",
      effective_on: transition - 14, ends_on: transition - 1, confirmed_by: org_admin)
    next_transition = transition.next_month
    create(:company_pay_schedule, company: other_company, effective_on: transition, ends_on: next_transition - 1, confirmed_by: org_admin)
    create(:company_pay_schedule, company: other_company, frequency: "biweekly", period_rule: "manual",
      effective_on: next_transition, confirmed_by: org_admin)
    earlier = create(:pay_period, :committed, company: other_company,
      start_date: transition - 14, end_date: transition - 1, pay_date: transition + 4)
    later = create(:pay_period, company: other_company,
      start_date: transition, end_date: transition + 14, pay_date: transition + 19)
    future = create(:pay_period, company: other_company,
      start_date: next_transition, end_date: next_transition + 13, pay_date: next_transition + 18)
    sign_in_as(org_admin)
    path = "/api/v1/admin/companies/#{other_company.id}/operating_profile"
    update = { effective_on: transition.iso8601, lock_version: 0, reason: "Synthetic first profile edit" }

    patch path, params: update.merge(changes: { "overtime.mode" => "source_reports" }), as: :json
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(other_company.client_operating_profiles).to be_empty

    patch path, params: update.merge(changes: { "tips.default" => "already_paid_out" }), as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("saved", "options")).to include(
      "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" }
    )
    expect(PayrollIntake::EffectiveSettings.for(company: other_company, source_type: "cornerstone_workbook", pay_period: earlier))
      .to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")
    expect(PayrollIntake::EffectiveSettings.for(company: other_company, source_type: "cornerstone_workbook", pay_period: later))
      .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")

    get path, params: { on: earlier.end_date.iso8601 }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("effective", "options")).to include(
      "overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" }
    )
    scope = Company.where(id: other_company.id)
    expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: earlier.end_date)).to be_passed
    expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: later.end_date)).to be_passed
    expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: future.end_date)).to be_passed
    expect(PayrollIntake::EffectiveSettings.for(company: other_company, source_type: "cornerstone_workbook", pay_period: future))
      .to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")

    get path, params: { on: future.end_date.iso8601 }
    expect(response).to have_http_status(:ok), response.body
    effective = response.parsed_body.fetch("effective")
    expect(effective.fetch("options")).to include(
      "overtime" => { "mode" => "weekly_split" }, "workweek" => { "alignment" => "aligned" }
    )
    history = response.parsed_body.fetch("history")
    expect(history.first).to eq(effective)

    patch path, params: {
      effective_on: next_transition.iso8601, lock_version: 1, reason: "Synthetic overtime override",
      changes: { "overtime.mode" => "source_reports" }
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(PayrollIntake::EffectiveSettings.for(company: other_company, source_type: "cornerstone_workbook", pay_period: future))
      .to have_attributes(overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
    expect(ClientOperatingProfiles::ParityChecker.call(companies: scope, on: future.end_date)).to be_passed
  end

  it "keeps parity after leaving the workbook and changing pay schedules" do
    transition = Date.new(2026, 8, 1)
    next_transition = transition.next_month
    other_company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook])
    org_admin = create(:user, organization: organization, company: other_company, role: "org_admin")
    create(:company_pay_schedule, company: other_company, effective_on: transition, ends_on: next_transition - 1, confirmed_by: org_admin)
    create(:company_pay_schedule, company: other_company, frequency: "biweekly", period_rule: "manual",
      effective_on: next_transition, confirmed_by: org_admin)
    create(:pay_period, company: other_company, start_date: transition, end_date: transition + 14, pay_date: transition + 19)
    sign_in_as(org_admin)

    patch "/api/v1/admin/companies/#{other_company.id}/operating_profile", params: {
      effective_on: transition.iso8601, lock_version: 0, reason: "Synthetic switch to manual hours",
      changes: { "hours_source" => "manual", "intake_adapter" => nil }
    }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("saved", "options")).to include(
      "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" }
    )
    expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: other_company.id), on: next_transition)).to be_passed
  end

  let(:other_company) { create(:company, organization: organization, name: "Spike Coffee") }
  let(:foreign_company) { create(:company, name: "Foreign Org Client") }

  let!(:v1) do
    ClientOperatingProfile.create!(
      company: company,
      effective_on: Date.new(2026, 1, 1),
      ends_on: Date.new(2026, 6, 30),
      version: 1,
      offering: "payroll_service",
      hours_source: "manual",
      client_portal_enabled: false,
      employee_portal_enabled: false,
      options: { "tips" => { "default" => "paid_in_check" } },
      reason: "Initial baseline"
    )
  end

  let!(:v2) do
    ClientOperatingProfile.create!(
      company: company,
      effective_on: Date.new(2026, 7, 1),
      ends_on: nil,
      version: 2,
      offering: "payroll_portals",
      hours_source: "intake_adapter",
      intake_adapter: "mosa_revel",
      client_portal_enabled: true,
      employee_portal_enabled: false,
      options: {
        "tips" => { "default" => "paid_in_check" },
        "overtime" => { "mode" => "source_reports" },
        "workweek" => { "alignment" => "warn_if_offset" }
      },
      reason: "Enabled Revel intake and client portal"
    )
  end

  def sign_in_as(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  it "lets an administrator cancel an activation that never took effect, even after payroll advances" do
    unlock_lifecycle_mode!
    org_admin = create(:user, organization: organization, company: company, role: "org_admin")
    sign_in_as(org_admin)
    v2.update!(options: v2.options.deep_merge("client_portal" => { "employee_lifecycle_mode" => "client_managed" }),
      lifecycle_mode_activation_failed_at: Time.current,
      lifecycle_mode_activation_blockers: { "qualifying_staff_notification_recipients_count" => 0 })
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"

    get path
    expect(response.parsed_body.dig("employee_lifecycle_preflight", "lifecycle_mode_activation_status")).to eq("blocked")
    expect(response.parsed_body.fetch("available_effective_dates")).not_to include(v2.effective_on.iso8601)

    patch path, params: {
      effective_on: v2.effective_on.iso8601, lock_version: v2.lock_version,
      reason: "Keep existing approvals for this client.",
      changes: { "client_portal.employee_lifecycle_mode" => "approval_first" }
    }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(v2.reload.lifecycle_mode_activation_failed_at).to be_nil
    expect(v2.option_value("client_portal.employee_lifecycle_mode")).to eq("approval_first")
  end

  it "reverts the blocked active version while preserving a newer scheduled profile" do
    unlock_lifecycle_mode!
    sign_in_as(create(:user, organization: organization, company: company, role: "org_admin"))
    future_date = PayrollBusinessClock.today + 30.days
    v2.update!(ends_on: future_date - 1, options: v2.options.deep_merge("client_portal" => { "employee_lifecycle_mode" => "client_managed" }),
      lifecycle_mode_activation_failed_at: Time.current,
      lifecycle_mode_activation_blockers: { "qualifying_staff_notification_recipients_count" => 0 })
    future = ClientOperatingProfile.create!(v2.attributes.except("id", "created_at", "updated_at").merge(
      effective_on: future_date, ends_on: nil, version: 3, lock_version: 7, reason: "Future profile update",
      lifecycle_mode_activation_failed_at: nil, lifecycle_mode_activation_blockers: {}))
    future_before = future.attributes
    path = "/api/v1/admin/companies/#{company.id}/operating_profile"

    patch path, params: { effective_on: v2.effective_on.iso8601, lock_version: future.lock_version,
      reason: "Keep existing employee approvals now.", changes: { "client_portal.employee_lifecycle_mode" => "approval_first" } }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("employee_lifecycle_preflight", "lifecycle_mode_activation_status")).to eq("scheduled")
    expect(v2.reload).to have_attributes(ends_on: future_date - 1, lifecycle_mode_activation_failed_at: nil, lifecycle_mode_activation_blockers: {})
    expect(v2.option_value("client_portal.employee_lifecycle_mode")).to eq("approval_first")
    expect(future.reload.attributes).to eq(future_before)
  end

  describe "GET /api/v1/admin/companies/:company_id/operating_profile" do
    it "uses the primary portal format for a client without a saved profile" do
      other_company.update!(payroll_intake_source_types: %w[mosa_revel cornerstone_workbook],
        payroll_intake_primary_portal_source: "cornerstone_workbook")
      sign_in_as(create(:user, organization: organization, company: other_company, role: "org_admin"))

      get "/api/v1/admin/companies/#{other_company.id}/operating_profile"

      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      expect(body.fetch("effective")).to include(
        "persisted" => false, "offering" => "payroll_portals",
        "hours_source" => "intake_adapter", "intake_adapter" => "cornerstone_workbook"
      )
      expect(body.dig("effective", "options", "overtime", "mode")).to eq("weekly_split")
      expect(body.dig("effective", "options", "workweek", "alignment")).to eq("aligned")
      expect(body.fetch("payroll_intake_source_types")).to contain_exactly("mosa_revel", "cornerstone_workbook")
    end

    it "defaults cornerstone_workbook to source_reports and warn_if_offset on semimonthly and monthly schedules, leaving weekly and biweekly unchanged" do
      other_company.update!(
        payroll_intake_source_types: [ "cornerstone_workbook" ],
        payroll_intake_primary_portal_source: "cornerstone_workbook"
      )
      org_admin = create(:user, organization: organization, company: other_company, role: "org_admin")
      sign_in_as(org_admin)

      {
        "weekly" => %w[weekly_split aligned],
        "biweekly" => %w[weekly_split aligned],
        "semimonthly" => %w[source_reports warn_if_offset],
        "monthly" => %w[source_reports warn_if_offset]
      }.each do |frequency, (expected_mode, expected_alignment)|
        other_company.update!(pay_frequency: frequency)
        get "/api/v1/admin/companies/#{other_company.id}/operating_profile"
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("effective", "options", "overtime", "mode")).to eq(expected_mode), frequency
        expect(response.parsed_body.dig("effective", "options", "workweek", "alignment")).to eq(expected_alignment), frequency
      end

      # An effective-dated CompanyPaySchedule wins over company.pay_frequency, matching EffectiveSettings.
      other_company.update!(pay_frequency: "biweekly")
      create(:company_pay_schedule, company: other_company, frequency: "semimonthly", effective_on: Date.new(2026, 7, 1), confirmed_by: org_admin)
      get "/api/v1/admin/companies/#{other_company.id}/operating_profile", params: { on: "2026-07-15" }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("effective", "options", "overtime", "mode")).to eq("source_reports")
      expect(response.parsed_body.dig("effective", "options", "workweek", "alignment")).to eq("warn_if_offset")
    end

    it "returns effective profile, version history, full catalog, and all editable keys for an org_admin" do
      org_admin = create(:user, organization: organization, company: company, role: "org_admin")
      sign_in_as(org_admin)

      get "/api/v1/admin/companies/#{company.id}/operating_profile"

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("as_of")).to eq(PayrollBusinessClock.today.iso8601)
      expect(body.fetch("effective")).to include(
        "id" => v2.id,
        "version" => 2,
        "offering" => "payroll_portals",
        "hours_source" => "intake_adapter",
        "intake_adapter" => "mosa_revel",
        "client_portal_enabled" => true,
        "employee_portal_enabled" => false,
        "persisted" => true
      )
      expect(body.dig("effective", "options", "subdomain_enabled")).to be(false)
      expect(body.dig("effective", "options", "time_module_enabled")).to be(false)
      expect(body.fetch("history").map { |row| row.fetch("version") }).to eq([ 2, 1 ])
      expect(body.fetch("catalog").map { |entry| entry.fetch("id") }).to eq(OperatingProfileCatalog.ids - %w[client_portal.uploaders])
      expect(body.dig("effective", "options", "client_portal")).to have_key("uploaders")
      expect(body.fetch("editable_keys")).to eq(OperatingProfileCatalog.ids)
    end

    it "resolves a historical version when ?on= is provided and rejects invalid dates with 422" do
      admin = create(:user, organization: organization, company: company, role: "admin")
      sign_in_as(admin)

      get "/api/v1/admin/companies/#{company.id}/operating_profile", params: { on: "2026-03-15" }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("as_of")).to eq("2026-03-15")
      expect(response.parsed_body.fetch("effective")).to include(
        "id" => v1.id,
        "version" => 1,
        "offering" => "payroll_service",
        "hours_source" => "manual",
        "client_portal_enabled" => false
      )
      expect(response.parsed_body.fetch("history").length).to eq(2)

      get "/api/v1/admin/companies/#{company.id}/operating_profile", params: { on: "not-a-date" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Invalid date parameter")
    end

    it "scopes editable_keys by StaffRolePolicy capability for managers and accountants" do
      manager = create(:user, organization: organization, company: company, role: "manager")
      create(:company_assignment, user: manager, company: company)
      sign_in_as(manager)

      get "/api/v1/admin/companies/#{company.id}/operating_profile"
      expect(response).to have_http_status(:ok)
      manager_keys = response.parsed_body.fetch("editable_keys")
      expect(manager_keys).to include("offering", "client_portal_enabled", "tips.default", "year_end.kind_of_employer")
      expect(manager_keys).not_to include("hours_source", "intake_adapter", "subdomain_enabled", "time_module_enabled")

      accountant = create(:user, organization: organization, company: company, role: "accountant")
      assignment = create(:company_assignment, user: accountant, company: company)
      sign_in_as(accountant)

      get "/api/v1/admin/companies/#{company.id}/operating_profile"
      expect(response).to have_http_status(:ok)
      accountant_keys = response.parsed_body.fetch("editable_keys")
      expect(accountant_keys).to contain_exactly(
        "year_end.kind_of_employer",
        "year_end.contact.name",
        "year_end.contact.phone",
        "year_end.contact.email",
        "year_end.native_box12_proposals"
      )

      # Delegated client_management grants client administration & configuration keys, never organization keys.
      admin = create(:user, organization: organization, company: company, role: "admin")
      assignment.update!(client_management: true, granted_by: admin)

      get "/api/v1/admin/companies/#{company.id}/operating_profile"
      expect(response).to have_http_status(:ok)
      delegated_keys = response.parsed_body.fetch("editable_keys")
      expect(delegated_keys).to include("offering", "client_portal_enabled", "tips.default", "year_end.kind_of_employer")
      expect(delegated_keys).not_to include("hours_source", "intake_adapter", "subdomain_enabled", "time_module_enabled")
    end

    it "forbids client and legacy employee roles from reading admin operating profiles" do
      %w[client employee].each do |role|
        user = create(:user, organization: organization, company: company, role: role)
        sign_in_as(user)

        get "/api/v1/admin/companies/#{company.id}/operating_profile"
        expect(response).to have_http_status(:forbidden)
      end
    end

    it "forbids staff from reading unassigned or foreign-organization companies and returns 404 for missing companies" do
      accountant = create(:user, organization: organization, company: company, role: "accountant")
      create(:company_assignment, user: accountant, company: company)
      sign_in_as(accountant)

      get "/api/v1/admin/companies/#{other_company.id}/operating_profile"
      expect(response).to have_http_status(:forbidden)

      admin = create(:user, organization: organization, company: company, role: "admin")
      sign_in_as(admin)

      get "/api/v1/admin/companies/#{foreign_company.id}/operating_profile"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/companies/99999999/operating_profile"
      expect(response).to have_http_status(:not_found)
    end

    it "returns 403 when X-Company-Id differs from the path company and allows matching header" do
      admin = create(:user, organization: organization, company: company, role: "admin")
      sign_in_as(admin)

      get "/api/v1/admin/companies/#{company.id}/operating_profile",
          headers: { "X-Company-Id" => other_company.id.to_s }
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to include("Company context does not match")

      get "/api/v1/admin/companies/#{company.id}/operating_profile",
          headers: { "X-Company-Id" => foreign_company.id.to_s }
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/companies/#{company.id}/operating_profile",
          headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:ok)
    end

    it "selects the same Guam business-date version on /auth/me and admin GET across the UTC/Guam date boundary" do
      admin = create(:user, organization: organization, company: company, role: "admin")
      sign_in_as(admin)

      # 2026-06-30 16:00 UTC is 2026-06-30 in UTC but 2026-07-01 02:00 in Pacific/Guam.
      travel_to(Time.utc(2026, 6, 30, 16, 0, 0)) do
        get "/api/v1/admin/companies/#{company.id}/operating_profile"
        expect(response).to have_http_status(:ok)
        admin_body = response.parsed_body
        expect(admin_body.fetch("as_of")).to eq("2026-07-01")
        expect(admin_body.dig("effective", "version")).to eq(2)
        expect(admin_body.dig("effective", "offering")).to eq("payroll_portals")

        get "/api/v1/auth/me"
        expect(response).to have_http_status(:ok)
        auth_features = response.parsed_body.fetch("features")
        expect(auth_features).to include(
          "offering" => admin_body.dig("effective", "offering"),
          "hours_source" => admin_body.dig("effective", "hours_source"),
          "intake_adapter" => admin_body.dig("effective", "intake_adapter"),
          "client_portal_enabled" => admin_body.dig("effective", "client_portal_enabled")
        )
      end
    end

    it "enforces test workspace access policy, applies overrides to effective and history, and reports empty editable_keys on read-only test workspaces" do
      admin = create(:user, organization: organization, company: company, role: "admin")
      accountant = create(:user, organization: organization, company: company, role: "accountant")
      create(:company_assignment, user: accountant, company: company)
      workspace = create(
        :company,
        organization: organization,
        name: "MoSa's Sealed Backup",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "backup_snapshot",
        test_workspace_sealed_at: Time.current,
        migration_source_company: company,
        migration_rehearsal_status: "ready"
      )
      ClientOperatingProfile.create!(
        company: workspace,
        effective_on: Date.new(2026, 1, 1),
        ends_on: Date.new(2026, 6, 30),
        version: 1,
        offering: "payroll_portals",
        hours_source: "manual",
        client_portal_enabled: true,
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true }
      )
      ClientOperatingProfile.create!(
        company: workspace,
        effective_on: Date.new(2026, 7, 1),
        ends_on: nil,
        version: 2,
        offering: "payroll_portals",
        hours_source: "intake_adapter",
        intake_adapter: "mosa_revel",
        client_portal_enabled: true,
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true }
      )

      sign_in_as(accountant)
      get "/api/v1/admin/companies/#{workspace.id}/operating_profile"
      expect(response).to have_http_status(:forbidden)

      sign_in_as(admin)
      get "/api/v1/admin/companies/#{workspace.id}/operating_profile"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("editable_keys")).to eq([])
      expect(body.dig("effective", "employee_portal_enabled")).to be(false)
      expect(body.dig("effective", "options", "subdomain_enabled")).to be(false)
      expect(body.fetch("history").length).to eq(2)
      body.fetch("history").each do |row|
        expect(row.fetch("employee_portal_enabled")).to be(false)
        expect(row.dig("options", "subdomain_enabled")).to be(false)
      end
    end
  end
end
