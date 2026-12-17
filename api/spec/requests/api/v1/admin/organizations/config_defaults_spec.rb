# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Organizations::ConfigDefaults", type: :request do
  let(:organization) { create(:organization, name: "Fictional Firm") }
  let(:other_org) { create(:organization, name: "Other Fictional Firm") }
  let(:company) { create(:company, organization: organization, name: "Fictional Client") }
  let(:today) { PayrollBusinessClock.today }

  let(:super_admin) { create(:user, organization: organization, company: company, role: :super_admin) }
  let(:org_admin) { create(:user, organization: organization, company: company, role: :org_admin) }
  let(:admin) { create(:user, organization: organization, company: company, role: :admin) }
  let(:manager) { create(:user, organization: organization, company: company, role: :manager) }
  let(:accountant) { create(:user, organization: organization, company: company, role: :accountant) }
  let(:client_user) { create(:user, organization: organization, company: company, role: :client) }

  def path(org = organization)
    "/api/v1/admin/organizations/#{org.id}/config_defaults"
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(user)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def save(options: { "tips.default" => "already_paid_out" }, effective_on: today, reason: "Firm standard", expected_version: nil,
    org: organization, headers: {})
    patch path(org), params: { effective_on: effective_on.iso8601, options: options, reason: reason, expected_version: expected_version },
      headers: headers, as: :json
  end

  def expect_no_store
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
  end

  it "reads and saves firm defaults with no-store caching, timeline state, and an insert-only audit" do
    sign_in(org_admin)

    get path
    expect(response).to have_http_status(:ok), response.body
    expect_no_store
    expect(response.parsed_body).to include("organization_id" => organization.id, "effective" => nil, "scheduled" => [],
      "current_version" => nil, "inheriting_company_count" => 0)
    expect(response.parsed_body.dig("catalog", "options").pluck("key")).to include("tips.default", "overtime.mode+workweek.alignment")

    save
    expect(response).to have_http_status(:ok), response.body
    expect_no_store
    expect(response.parsed_body.dig("effective", "options")).to eq("tips.default" => "already_paid_out")

    save(options: { "employee_portal.former_access_years" => 4 }, effective_on: today + 30, expected_version: 1)
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body.fetch("current_version")).to eq(2)
    expect(body.fetch("scheduled").pluck("effective_on")).to eq([ (today + 30).iso8601 ])
    expect(body.dig("effective", "ends_on")).to eq((today + 29).iso8601)

    save(expected_version: 1)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("config_defaults_conflict")

    save(effective_on: today - 1, expected_version: 2)
    expect(response).to have_http_status(:unprocessable_content)
    save(options: { "year_end.kind_of_employer" => "F" }, expected_version: 2)
    expect(response).to have_http_status(:unprocessable_content)
    save(reason: "", expected_version: 2)
    expect(response).to have_http_status(:unprocessable_content)
    save(reason: "x" * 501, expected_version: 2)
    expect(response).to have_http_status(:unprocessable_content)

    audits = AuditLog.where(action: OrganizationConfigDefaults::UpdateService::AUDIT_ACTION, organization_id: organization.id)
    expect(audits.count).to eq(2)
    expect(audits.first).to have_attributes(company_id: nil, user_id: org_admin.id, event_category: "configuration")
  end

  it "allows super_admin and org_admin only, and keeps organization admins to their own organization" do
    [ admin, manager, accountant, client_user ].each do |user|
      sign_in(user)
      get path
      expect(response).to have_http_status(:forbidden), "GET as #{user.role}"
      save
      expect(response).to have_http_status(:forbidden), "PATCH as #{user.role}"
    end

    sign_in(org_admin)
    get path(other_org)
    expect(response).to have_http_status(:forbidden)
    expect_no_store
    save(org: other_org)
    expect(response).to have_http_status(:forbidden)
    save(headers: { "X-Organization-Id" => other_org.id.to_s })
    expect(response).to have_http_status(:forbidden)
    get "/api/v1/admin/organizations/0/config_defaults"
    expect(response).to have_http_status(:not_found)

    sign_in(super_admin)
    save(org: other_org)
    expect(response).to have_http_status(:ok), response.body
    expect(OrganizationConfigDefault.where(organization_id: other_org.id).count).to eq(1)
    expect(OrganizationConfigDefault.where(organization_id: organization.id)).to be_empty
    audits = AuditLog.where(action: OrganizationConfigDefaults::UpdateService::AUDIT_ACTION)
    expect(audits.where(organization_id: other_org.id).count).to eq(1)
    expect(audits.where(organization_id: organization.id).count).to eq(0)
  end

  it "refuses View-As reads and saves, and saves while a demo company or practice copy is selected, keeping reads" do
    demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "config-defaults-demo" })
    practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    sign_in(org_admin)

    [ demo, practice ].each do |contained|
      headers = { "X-Company-Id" => contained.id.to_s }
      get path, headers: headers
      expect(response).to have_http_status(:ok), contained.name
      save(headers: headers)
      expect(response).to have_http_status(:forbidden), contained.name
      expect(response.parsed_body["code"]).to eq(Company::CONTAINED_COMPANY_RESTRICTED_CODE)
    end

    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
    get path
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("view_as_forbidden")
    expect_no_store
    save
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["code"]).to eq("view_as_forbidden")
    expect(OrganizationConfigDefault.where(organization_id: organization.id)).to be_empty
  end

  it "returns 422 with the blocking company and earliest safe date for a pay-calculation default over a calculated period" do
    base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 60)
    ClientOperatingProfile.create!(base.merge(version: 1, ends_on: today - 31))
    ClientOperatingProfile.create!(base.merge(version: 2, effective_on: today - 30, legacy_pinned: false))
    period = create(:pay_period, :approved, company: company, start_date: today - 3, end_date: today + 10, pay_date: today + 15)
    sign_in(org_admin)

    save
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "pay_period_immutable", "blocking_company_id" => company.id,
      "blocking_company_name" => company.name, "blocking_pay_period_id" => period.id,
      "earliest_safe_effective_on" => (today + 11).iso8601)

    save(effective_on: today + 11)
    expect(response).to have_http_status(:ok), response.body
  end

  it "answers 409 when a save hits a lock conflict" do
    sign_in(org_admin)
    [ ActiveRecord::Deadlocked, ActiveRecord::LockWaitTimeout ].each do |error|
      allow_any_instance_of(OrganizationConfigDefaults::UpdateService).to receive(:call).and_raise(error)
      save
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("config_defaults_lock_conflict")
      expect_no_store
    end
  end

  it "publishes the layered config allowlist on the platform catalog" do
    sign_in(org_admin)
    get "/api/v1/admin/platform/catalog"
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("layered_config", "options").pluck("key", "pay_calc")).to eq([
      [ "tips.default", true ], [ "overtime.mode+workweek.alignment", true ],
      [ "payday.non_business_day_rule", false ], [ "payday.calendar", false ], [ "withholding.supplemental_method", true ],
      [ "client_portal.sensitive_documents_visible", false ], [ "employee_portal.former_access_years", false ]
    ])
  end

  describe "company operating profile provenance and reset" do
    let(:profile_path) { "/api/v1/admin/companies/#{company.id}/operating_profile" }

    before { create(:company_assignment, user: org_admin, company: company) }

    def layered(key)
      response.parsed_body.dig("layered_settings", "settings").find { |row| row["key"] == key }
    end

    it "shows legacy-pinned provenance, then resets one key to inherited and reports the firm default" do
      company.update!(payroll_intake_source_types: %w[spike_email])
      base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 60)
      ClientOperatingProfile.create!(base.merge(version: 1))
      OrganizationConfigDefault.create!(organization: organization, version: 1, effective_on: today,
        options: { "tips.default" => "paid_in_check", "employee_portal.former_access_years" => 6 }, reason: "Firm standard")
      sign_in(org_admin)

      get profile_path
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("layered_settings", "legacy_pinned")).to be(true)
      # The email-hours legacy profile pays tips out; the firm pays them in the check.
      expect(layered("tips.default")).to include("provenance" => "Pinned to client", "value" => "already_paid_out",
        "firm_default_value" => "paid_in_check", "inherits" => false)

      patch profile_path, params: { effective_on: today.iso8601, lock_version: 0, reason: "Use the firm tip default",
        reset_override_keys: %w[tips.default] }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("saved", "legacy_pinned")).to be(false)
      expect(layered("tips.default")).to include("provenance" => "Firm default", "value" => "paid_in_check", "inherits" => true)
      expect(layered("employee_portal.former_access_years")).to include("provenance" => "Client override", "value" => 2)
      expect(layered("overtime.mode")).to include("provenance" => "Client override")

      patch profile_path, params: { effective_on: today.iso8601, lock_version: response.parsed_body.fetch("lock_version"),
        reason: "Adopt every firm default", adopt_firm_defaults: true }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(layered("employee_portal.former_access_years")).to include("provenance" => "Firm default", "value" => 6)
      expect(layered("overtime.mode")).to include("provenance" => "Platform default")
      expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id))).to be_passed
    end

    it "tells a scheduled version's reset keys apart from the option values it still stores" do
      company.update!(payroll_intake_source_types: %w[spike_email])
      ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 60))
      OrganizationConfigDefault.create!(organization: organization, version: 1, effective_on: today - 90, reason: "Firm standard",
        options: { "tips.default" => "already_paid_out" }, allow_historical_effective_on: true)
      draft = create(:pay_period, company: company, start_date: today + 7, end_date: today + 20, pay_date: today + 25)
      sign_in(org_admin)

      get profile_path
      expect(response.parsed_body["scheduled_layered_settings"]).to be_nil
      patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: 0, reason: "Pay tips in the check",
        changes: { "tips.default" => "paid_in_check" } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: response.parsed_body.fetch("lock_version"),
        reason: "Follow the firm tip default", reset_override_keys: %w[tips.default] }, as: :json
      expect(response).to have_http_status(:ok), response.body

      get profile_path
      expect(response).to have_http_status(:ok), response.body
      scheduled = response.parsed_body.fetch("history").first
      expect(scheduled).to include("effective_on" => draft.start_date.iso8601, "legacy_pinned" => false)
      # The reset key is no longer an override, though the version still stores the old value.
      expect(scheduled.fetch("explicit_override_keys")).to include("overtime.mode")
      expect(scheduled.fetch("explicit_override_keys")).not_to include("tips.default")
      expect(scheduled.dig("options", "tips", "default")).to eq("paid_in_check")
      tips = response.parsed_body.dig("scheduled_layered_settings", "settings").find { |row| row["key"] == "tips.default" }
      expect(tips).to include("value" => "already_paid_out", "provenance" => "Firm default", "inherits" => true, "explicit_override" => false)
      expect(PayrollIntake::EffectiveSettings.for(company: company, source_type: "spike_email", on: draft.start_date).tips_default)
        .to eq("already_paid_out")
      expect(ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: draft.start_date)).to be_passed
    end

    describe "inherited overtime pair for an hours workbook client" do
      let(:draft) { create(:pay_period, company: company, start_date: today + 7, end_date: today + 20, pay_date: today + 25) }

      # A legacy baseline, then the client's own overtime rules from the next draft pay period, both audited.
      def workbook_override!(mode: "weekly_split", alignment: "aligned")
        company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
        ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 60))
        sign_in(org_admin)
        patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: 0, reason: "Client's own overtime rules",
          changes: { "hours_source" => "intake_adapter", "intake_adapter" => "cornerstone_workbook", "overtime.mode" => mode,
                     "workweek.alignment" => alignment } }, as: :json
        expect(response).to have_http_status(:ok), response.body
        get profile_path, params: { on: draft.start_date.iso8601 }
        expect(response).to have_http_status(:ok), response.body
      end

      def pair
        %w[overtime.mode workweek.alignment].map { |key| layered(key).slice("value", "inherited_value", "provenance") }
      end

      def payroll_pair
        settings = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", on: draft.start_date)
        [ settings.overtime_mode, settings.workweek_alignment ]
      end

      def reset_pair!
        patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: response.parsed_body.fetch("lock_version"),
          reason: "Follow the inherited overtime rules", reset_override_keys: %w[overtime.mode] }, as: :json
        expect(response).to have_http_status(:ok), response.body
        get profile_path, params: { on: draft.start_date.iso8601 }
        expect(response).to have_http_status(:ok), response.body
      end

      def parity
        ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: draft.start_date)
      end

      %w[semimonthly monthly].each do |frequency|
        it "previews the #{frequency} workbook schedule as the inherited value, and a reset resolves to it" do
          company.update!(pay_frequency: frequency)
          workbook_override!

          # With no firm or plan overtime mode, payroll falls back to the period-totals schedule, not the platform default.
          expect(pair.map { |row| row.slice("value", "inherited_value") }).to eq([
            { "value" => "weekly_split", "inherited_value" => "source_reports" },
            { "value" => "aligned", "inherited_value" => "warn_if_offset" }
          ])
          expect(payroll_pair).to eq(%w[weekly_split aligned])
          expect(parity).to be_passed

          reset_pair!
          expect(pair).to eq([
            { "value" => "source_reports", "inherited_value" => "source_reports", "provenance" => "Workbook default" },
            { "value" => "warn_if_offset", "inherited_value" => "warn_if_offset", "provenance" => "Workbook default" }
          ])
          expect(payroll_pair).to eq(%w[source_reports warn_if_offset])
          expect(parity).to be_passed
        end
      end

      %w[semimonthly monthly].each do |frequency|
        it "keeps the inherited #{frequency} workbook partner when only one of the overtime pair changes after a scheduled reset" do
          company.update!(pay_frequency: frequency)
          workbook_override!
          reset_pair!
          expect(pair.map { |row| row.fetch("value") }).to eq(%w[source_reports warn_if_offset])

          # Only the alignment changes: overtime stays the source-reported mode payroll used, not the platform default.
          patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: response.parsed_body.fetch("lock_version"),
            reason: "Align workweeks", changes: { "workweek.alignment" => "aligned" } }, as: :json
          expect(response).to have_http_status(:ok), response.body
          get profile_path, params: { on: draft.start_date.iso8601 }
          expect(pair).to eq([
            { "value" => "source_reports", "inherited_value" => "source_reports", "provenance" => "Client override" },
            { "value" => "aligned", "inherited_value" => "warn_if_offset", "provenance" => "Client override" }
          ])
          expect(payroll_pair).to eq(%w[source_reports aligned])
          expect(parity).to be_passed

          # Only the overtime mode changes from the reset version: the inherited warn-if-offset partner stays, so a computed
          # mode is refused (29 CFR 778.104) instead of quietly taking the platform's aligned.
          reset_pair!
          lock_version = response.parsed_body.fetch("lock_version")
          patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: lock_version,
            reason: "Compute overtime", changes: { "overtime.mode" => "daily_records" } }, as: :json
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("Warn if offset requires Source reports")
          get profile_path, params: { on: draft.start_date.iso8601 }
          expect(response.parsed_body.fetch("lock_version")).to eq(lock_version)
          expect(pair.map { |row| row.fetch("value") }).to eq(%w[source_reports warn_if_offset])
          expect(payroll_pair).to eq(%w[source_reports warn_if_offset])
        end

        it "preserves the untouched #{frequency} workbook partner on an unpinned profile retaining the workbook marker" do
          company.update!(pay_frequency: frequency, payroll_intake_source_types: %w[cornerstone_workbook])
          ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(company, before: today - 30))
          sign_in(org_admin)

          # Resetting tips unpins the profile while retaining the legacy workbook schedule marker for the overtime pair.
          patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: 0,
            reason: "Follow firm tip treatment", reset_override_keys: %w[tips.default] }, as: :json
          expect(response).to have_http_status(:ok), response.body
          scheduled = company.client_operating_profiles.find_by!(effective_on: draft.start_date)
          expect(scheduled.legacy_pinned).to be(false)
          expect(scheduled.inherits_legacy_workbook_defaults?).to be(true)

          get profile_path, params: { on: draft.start_date.iso8601 }
          expect(response).to have_http_status(:ok), response.body
          lock_version = response.parsed_body.fetch("lock_version")
          expect(pair.map { |row| row.fetch("value") }).to eq(%w[source_reports warn_if_offset])
          expect(payroll_pair).to eq(%w[source_reports warn_if_offset])

          # Mode-only edit to a computed mode must keep the untouched warn_if_offset alignment and fail with 422.
          patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: lock_version,
            reason: "Compute overtime", changes: { "overtime.mode" => "daily_records" } }, as: :json
          expect(response).to have_http_status(:unprocessable_content)
          expect(response.parsed_body["error"]).to include("Warn if offset requires Source reports")
          get profile_path, params: { on: draft.start_date.iso8601 }
          expect(response.parsed_body.fetch("lock_version")).to eq(lock_version)
          expect(pair.map { |row| row.fetch("value") }).to eq(%w[source_reports warn_if_offset])
          expect(payroll_pair).to eq(%w[source_reports warn_if_offset])

          # Alignment-only edit keeps the inherited source_reports mode instead of swapping in the platform default.
          patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: lock_version,
            reason: "Align workweeks", changes: { "workweek.alignment" => "aligned" } }, as: :json
          expect(response).to have_http_status(:ok), response.body
          get profile_path, params: { on: draft.start_date.iso8601 }
          expect(pair).to eq([
            { "value" => "source_reports", "inherited_value" => "source_reports", "provenance" => "Client override" },
            { "value" => "aligned", "inherited_value" => "warn_if_offset", "provenance" => "Client override" }
          ])
          expect(payroll_pair).to eq(%w[source_reports aligned])
          expect(parity).to be_passed
        end
      end

      it "keeps the firm's overtime pair as the inherited value over the workbook schedule" do
        company.update!(pay_frequency: "semimonthly")
        OrganizationConfigDefault.create!(organization: organization, version: 1, effective_on: today - 90, reason: "Firm standard",
          options: { "overtime.mode" => "daily_records", "workweek.alignment" => "aligned" }, allow_historical_effective_on: true)
        workbook_override!

        expect(pair.map { |row| row.fetch("inherited_value") }).to eq(%w[daily_records aligned])
        reset_pair!
        expect(pair.map { |row| row.fetch("value") }).to eq(%w[daily_records aligned])
        expect(payroll_pair).to eq(%w[daily_records aligned])
        expect(parity).to be_passed
      end

      it "keeps the platform default as the inherited value on a weekly schedule" do
        company.update!(pay_frequency: "weekly")
        workbook_override!(mode: "daily_records", alignment: "aligned")

        expect(pair.map { |row| row.fetch("inherited_value") }).to eq(%w[weekly_split aligned])
        reset_pair!
        expect(pair.map { |row| row.fetch("value") }).to eq(%w[weekly_split aligned])
        expect(payroll_pair).to eq(%w[weekly_split aligned])
        expect(parity).to be_passed
      end
    end

    it "answers 403 module_not_entitled when an enforced company overrides an unentitled portal setting" do
      ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: today - 60))
      PlatformEntitlements::InitialAssigner.new(actor: super_admin, reason: "Base plan")
        .assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced")
      draft = create(:pay_period, company: company, start_date: today + 7, end_date: today + 20, pay_date: today + 25)
      sign_in(org_admin)

      patch profile_path, params: { effective_on: draft.start_date.iso8601, lock_version: 0, reason: "Show sensitive documents",
        changes: { "client_portal.sensitive_documents_visible" => true } }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_not_entitled", "module_key" => "company.portals_and_hr")

      patch profile_path, params: { effective_on: today.iso8601, lock_version: 0, reason: "Inherit the firm",
        reset_override_keys: %w[client_portal.sensitive_documents_visible] }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end
  end
end
