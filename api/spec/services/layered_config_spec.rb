# frozen_string_literal: true

require "rails_helper"

# p1.11: firm-to-company configuration layers. Every existing version stays
# legacy-pinned and resolves as before; only Reset to inherited or Adopt firm
# defaults unpins one, without rewriting a version 1 baseline or a past-dated
# version, and a firm pay-calculation default never reaches a pay period that
# is already calculated.
RSpec.describe "Layered firm configuration defaults" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: :org_admin) }
  let(:today) { PayrollBusinessClock.today }
  let(:audit_action) { ClientOperatingProfiles::UpdateService::AUDIT_ACTION }

  before { create(:company_assignment, user: actor, company: company) }

  def create_profile!(effective_on: today - 60, version: 1, options: {}, **attributes)
    base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: effective_on)
    ClientOperatingProfile.create!(base.merge(version: version, options: base.fetch(:options).deep_merge(options), **attributes))
  end

  def create_workbook_baseline!(before:, **attributes)
    base = ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(company, before: before)
    ClientOperatingProfile.create!(base.merge(attributes))
  end

  def firm_default!(options, effective_on: today, version: nil)
    version ||= OrganizationConfigDefault.where(organization_id: organization.id).maximum(:version).to_i + 1
    OrganizationConfigDefault.create!(organization: organization, effective_on: effective_on, version: version,
      options: options, reason: "Synthetic firm default", allow_historical_effective_on: true)
  end

  def save_firm_defaults!(options, effective_on: today, reason: "Synthetic firm default change")
    OrganizationConfigDefaults::UpdateService.new(
      organization: organization, actor: actor, effective_on: effective_on.iso8601, options: options, reason: reason,
      expected_version: OrganizationConfigDefault.where(organization_id: organization.id).maximum(:version)
    ).call
  end

  def update_profile!(effective_on: today, changes: {}, reset: nil, adopt: false, reason: "Synthetic provenance change")
    lock_version = company.client_operating_profiles.history_order.first&.lock_version || 0
    ClientOperatingProfiles::UpdateService.new(company: company, actor: actor, effective_on: effective_on.iso8601,
      changes: changes, reason: reason, lock_version: lock_version, reset_override_keys: reset, adopt_firm_defaults: adopt).call
  end

  def period!(start_date, *traits, length: 14)
    create(:pay_period, *traits, company: company, start_date: start_date, end_date: start_date + length - 1,
      pay_date: start_date + length + 4)
  end

  def parity(on: today)
    ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: on)
  end

  def settings(source_type, on: today, pay_period: nil)
    PayrollIntake::EffectiveSettings.for(company: company, source_type: source_type, on: on, pay_period: pay_period)
  end

  def features(on: today)
    CompanyFeatures.for(company.reload, on: on)
  end

  def audit_for(profile)
    AuditLog.where(action: audit_action, record_id: profile.id).order(:id).last
  end

  describe "resolution and provenance" do
    it "keeps a legacy-pinned version on its stored values even when the firm defaults differ" do
      create_profile!(options: { "tips" => { "default" => "already_paid_out" }, "employee_portal" => { "former_access_years" => 3 } })
      firm_default!({ "tips.default" => "paid_in_check", "employee_portal.former_access_years" => 7 })

      expect(features).to have_attributes(tips_default: "already_paid_out", former_access_years: 3)
      resolution = features.config_resolver.resolve("tips.default")
      expect(resolution).to have_attributes(value: "already_paid_out", provenance: :legacy_pinned)
      expect(resolution.label).to eq("Pinned to client")
    end

    it "resolves an unpinned version through override, firm, plan and platform layers" do
      create_profile!(version: 2, legacy_pinned: false, explicit_override_keys: %w[employee_portal.former_access_years],
        options: { "tips" => { "default" => "already_paid_out" }, "employee_portal" => { "former_access_years" => 3 } })
      resolver = features.config_resolver
      expect(resolver.resolve("tips.default")).to have_attributes(value: "paid_in_check", provenance: :platform)
      expect(resolver.resolve("employee_portal.former_access_years")).to have_attributes(value: 3, provenance: :client)

      firm_default!({ "tips.default" => "already_paid_out", "client_portal.sensitive_documents_visible" => true,
        "overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset" })
      current = features
      expect(current.config_resolver.resolve("tips.default")).to have_attributes(value: "already_paid_out", provenance: :firm)
      expect(current.config_resolver.resolve("tips.default").label).to eq("Firm default")
      expect(current).to have_attributes(tips_default: "already_paid_out", overtime_mode: "source_reports",
        workweek_alignment: "warn_if_offset", former_access_years: 3)
      expect(current.sensitive_documents_visible?).to be(true)

      stub_const("PlatformConfigCatalog::PLAN_DEFAULTS", { "base" => { "employee_portal.former_access_years" => 4 }.freeze })
      company.client_operating_profiles.sole.update_columns(explicit_override_keys: [])
      allow(PlatformEntitlements).to receive(:for_company).and_return(instance_double(PlatformEntitlements::CompanyView, plan_key: "base"))
      expect(features.config_resolver.resolve("employee_portal.former_access_years")).to have_attributes(value: 4, provenance: :plan)
    end

    it "resolves Branch A through the layers on the pay period's end date for an unpinned matching profile" do
      company.update!(payroll_intake_source_types: %w[spike_email])
      create_profile!(version: 2, legacy_pinned: false, options: { "tips" => { "default" => "paid_in_check" } })
      firm_default!({ "tips.default" => "paid_in_check" }, effective_on: today - 30).update!(ends_on: today + 29)
      firm_default!({ "tips.default" => "already_paid_out", "overtime.mode" => "source_reports",
        "workweek.alignment" => "warn_if_offset" }, effective_on: today + 30)

      now = settings("spike_email")
      expect(now).to have_attributes(tips_default: "paid_in_check", source: "operating_profile")
      expect(now.provenance_label("tips.default")).to eq("Firm default")
      expect(now.provenance_label("overtime.mode")).to eq("Platform default")

      later = settings("spike_email", on: today + 45)
      expect(later).to have_attributes(tips_default: "already_paid_out", overtime_mode: "source_reports", workweek_alignment: "warn_if_offset")
      expect(later.provenance_label("workweek.alignment")).to eq("Firm default")
    end

    it "keeps Branch A legacy-pinned profiles, the v1 workbook baseline (Branch B), and no-row companies (Branch C) unchanged by firm defaults" do
      firm_default!({ "tips.default" => "already_paid_out", "overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset" },
        effective_on: today - 90)

      company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
      no_row = settings("cornerstone_workbook")
      expect(no_row).to have_attributes(tips_default: "paid_in_check", source: "adapter_descriptor")
      expect(no_row.provenance.values).not_to include(:firm)
      expect(no_row.provenance_label("overtime.mode")).to eq("Workbook default")

      create_workbook_baseline!(before: today - 30)
      baseline = settings("cornerstone_workbook")
      expect(baseline.to_evidence.except("source")).to eq(no_row.to_evidence.except("source"))
      expect(baseline.provenance.values).not_to include(:firm)
      expect(baseline.provenance_label("tips.default")).to eq("Workbook default")

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } })
      expect(settings("cornerstone_workbook").provenance_label("tips.default")).to eq("Adapter/Legacy settings")
    end

    it "uses the resolved layered tip treatment for cross-format workbook uploads only on an unpinned derived version (Branch C)" do
      company.update!(payroll_intake_source_types: %w[spike_email cornerstone_workbook])
      spike = { hours_source: "intake_adapter", intake_adapter: "spike_email" }
      create_profile!(options: { "tips" => { "default" => "paid_in_check" } }, ends_on: today - 31, **spike)
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      pinned = settings("cornerstone_workbook", on: today - 40)
      expect(pinned).to have_attributes(tips_default: "paid_in_check", source: "operating_profile_tips")
      expect(pinned.provenance_label("tips.default")).to eq("Pinned to client")

      create_profile!(effective_on: today - 30, version: 2, legacy_pinned: false, options: { "tips" => { "default" => "paid_in_check" } },
        **spike)
      unpinned = settings("cornerstone_workbook")
      expect(unpinned).to have_attributes(tips_default: "already_paid_out", source: "operating_profile_tips")
      expect(unpinned.provenance_label("tips.default")).to eq("Firm default")
      expect(unpinned.provenance_label("overtime.mode")).to eq("Workbook default")

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "paid_in_check" } })
      company_setting = settings("cornerstone_workbook")
      expect(company_setting).to have_attributes(tips_default: "paid_in_check", source: "company_intake_settings")
      expect(company_setting.provenance_label("tips.default")).to eq("Adapter/Legacy settings")
    end

    it "names the layer that actually supplied workweek alignment in both the profile and fallback branches" do
      company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook])
      workbook = { hours_source: "intake_adapter", intake_adapter: "cornerstone_workbook" }
      profile = create_profile!(options: { "workweek" => { "alignment" => "aligned" } }, **workbook)
      profile.update_columns(options: profile.options.except("overtime"))
      stored = settings("cornerstone_workbook")
      expect(stored).to have_attributes(overtime_mode: "source_reports", workweek_alignment: "aligned")
      expect(stored.provenance_label("overtime.mode")).to eq("Workbook default")
      expect(stored.provenance_label("workweek.alignment")).to eq("Pinned to client")

      profile.update_columns(ends_on: today - 61, effective_on: today - 61)
      company.update!(pay_frequency: "biweekly",
        payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "weekly_split" } })
      fallback = settings("cornerstone_workbook")
      expect(fallback).to have_attributes(overtime_mode: "weekly_split", workweek_alignment: "aligned")
      expect(fallback.provenance_label("overtime.mode")).to eq("Adapter/Legacy settings")
      expect(fallback.provenance_label("workweek.alignment")).to eq("Platform default")

      company.update!(payroll_intake_settings: { "cornerstone_workbook" => { "overtime_mode" => "source_reports" } })
      derived = settings("cornerstone_workbook")
      expect(derived).to have_attributes(workweek_alignment: "warn_if_offset")
      expect(derived.provenance_label("workweek.alignment")).to eq("Adapter/Legacy settings")
    end

    it "keeps the semimonthly workbook schedule when an adopted firm default sets no overtime mode" do
      company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook])
      create_workbook_baseline!(before: today - 30)
      firm_default!({ "employee_portal.former_access_years" => 5 }, effective_on: today - 90)

      profile = update_profile!(adopt: true)
      expect(profile.inherits_legacy_workbook_defaults?).to be(false)
      start = today.day <= 15 ? today.beginning_of_month : today.change(day: 16)
      period = create(:pay_period, company: company, start_date: start, end_date: start.day == 1 ? start + 14 : start.end_of_month,
        pay_date: (start.day == 1 ? start + 14 : start.end_of_month) + 5)
      resolved = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: period)
      expected = PayrollIntake::EffectiveSettings.period_totals_workbook_defaults(company: company, source_type: "cornerstone_workbook",
        pay_period: period, start_date: period.start_date)
      expect(resolved).to have_attributes(overtime_mode: "source_reports", workweek_alignment: expected.fetch(:workweek_alignment))
      expect(resolved.provenance_label("overtime.mode")).to eq("Workbook default")
      expect { PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: period, company: company).validate_overtime_setting! }
        .not_to raise_error

      # A firm overtime pair still wins over the schedule.
      OrganizationConfigDefault.update_all(superseded_at: Time.current)
      firm_default!({ "overtime.mode" => "daily_records", "workweek.alignment" => "aligned" }, effective_on: today - 90)
      firm = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: period)
      expect(firm).to have_attributes(overtime_mode: "daily_records", workweek_alignment: "aligned")
      expect(firm.provenance_label("overtime.mode")).to eq("Firm default")
    end

    it "keeps the no-format already_paid_out filter for an unpinned manual profile" do
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
      create_profile!(version: 2, legacy_pinned: false, hours_source: "manual", intake_adapter: nil, offering: "payroll_service")
      firm_default!({ "tips.default" => "paid_in_check" }, effective_on: today - 90)
      expect(settings("cornerstone_workbook").source).to eq("adapter_descriptor")

      OrganizationConfigDefault.update_all(superseded_at: Time.current)
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      expect(settings("cornerstone_workbook")).to have_attributes(tips_default: "already_paid_out", source: "operating_profile_tips")
    end
  end

  describe "Reset to inherited and Adopt firm defaults" do
    it "unpins with a forward version today, materializing every other setting, and keeps parity green" do
      company.update!(payroll_intake_source_types: %w[spike_email])
      original = create_profile!(options: { "tips" => { "default" => "already_paid_out" },
        "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" },
        "employee_portal" => { "former_access_years" => 3 } })
      original_attributes = original.attributes.except("ends_on", "updated_at", "lock_version")
      firm_default!({ "tips.default" => "paid_in_check", "overtime.mode" => "weekly_split", "workweek.alignment" => "aligned",
        "employee_portal.former_access_years" => 8 }, effective_on: today - 90)
      before = settings("spike_email")
      # The synthetic v1 stores non-legacy values without an audit; the reset
      # must not add any parity difference of its own.
      differences_before = parity.differences

      profile = update_profile!(reset: %w[tips.default])

      expect(profile).to have_attributes(version: 2, effective_on: today, legacy_pinned: false,
        explicit_override_keys: %w[client_portal.sensitive_documents_visible employee_portal.former_access_years overtime.mode
          payday.calendar payday.non_business_day_rule withholding.supplemental_method workweek.alignment])
      # The payday rule, unset on v1, is stored once it becomes an explicit
      # override, so a later firm default can't move it; nothing else changes.
      expect(profile.options).to eq(original.reload.options.deep_merge("payday" => { "non_business_day_rule" => "keep_in_calendar_year" }))
      expect(audit_for(profile).metadata.fetch("materialized_values")).to eq("payday.non_business_day_rule" => "keep_in_calendar_year")
      expect(original.attributes.except("ends_on", "updated_at", "lock_version")).to eq(original_attributes)
      expect(original.ends_on).to eq(today - 1)

      after = settings("spike_email")
      expect(after).to have_attributes(tips_default: "paid_in_check", overtime_mode: before.overtime_mode,
        workweek_alignment: before.workweek_alignment)
      expect(features.former_access_years).to eq(3)
      expect(after.provenance_label("tips.default")).to eq("Firm default")
      expect(after.provenance_label("overtime.mode")).to eq("Client override")

      audit = audit_for(profile)
      expect(audit.metadata).to include("provenance_only" => true, "changed_fields" => [], "before_values" => {}, "after_values" => {},
        "legacy_pinned" => { "before" => true, "after" => false })
      expect(audit.metadata.fetch("resolved_before_values")).to include("spike_email" => { "tips.default" => "already_paid_out" })
      expect(audit.metadata.fetch("resolved_after_values")).to include("spike_email" => { "tips.default" => "paid_in_check" })
      expect(parity.differences).to eq(differences_before)
    end

    it "splits a v1 workbook baseline on a pair reset without touching v1, preserving the resolved tip treatment and unfrozen sources" do
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook],
        payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } })
      baseline = create_workbook_baseline!(before: today - 30)
      expect(baseline).to be_legacy_workbook_baseline
      baseline_attributes = baseline.attributes.except("ends_on", "updated_at", "lock_version")
      before = settings("cornerstone_workbook")
      expect(before.tips_default).to eq("already_paid_out")

      profile = update_profile!(reset: %w[overtime.mode])

      expect(baseline.reload.attributes.except("ends_on", "updated_at", "lock_version")).to eq(baseline_attributes)
      expect(profile).to have_attributes(version: 2, legacy_pinned: false)
      expect(profile.explicit_override_keys).to include("tips.default")
      expect(profile.explicit_override_keys).not_to include("overtime.mode", "workweek.alignment")
      expect(profile.inherits_legacy_workbook_defaults?).to be(false)
      expect(profile.options.dig("intake", "required_sources")).to be_nil
      after = settings("cornerstone_workbook")
      expect(after).to have_attributes(tips_default: "already_paid_out", required_sources: before.required_sources)
      expect(after.provenance_label("overtime.mode")).to eq("Platform default")
      expect(parity).to be_passed
    end

    it "keeps the workbook schedule marker when a reset leaves the overtime pair alone" do
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
      create_workbook_baseline!(before: today - 30)
      before = settings("cornerstone_workbook")
      firm_default!({ "tips.default" => "already_paid_out", "overtime.mode" => "daily_records", "workweek.alignment" => "aligned" },
        effective_on: today - 90)

      profile = update_profile!(reset: %w[tips.default])

      expect(profile.inherits_legacy_workbook_defaults?).to be(true)
      expect(profile.explicit_override_keys).not_to include("overtime.mode", "workweek.alignment")
      after = settings("cornerstone_workbook")
      expect(after).to have_attributes(tips_default: "already_paid_out", overtime_mode: before.overtime_mode,
        workweek_alignment: before.workweek_alignment)
      expect(after.provenance_label("overtime.mode")).to eq("Workbook default")
      expect(parity).to be_passed
    end

    it "amends a later version that starts today in place only while resolved pay values stay the same" do
      create_profile!
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      v2 = update_profile!(reset: %w[employee_portal.former_access_years])
      expect(v2).to have_attributes(version: 2, effective_on: today)

      amended = update_profile!(reset: %w[client_portal.sensitive_documents_visible])
      expect(amended.id).to eq(v2.id)
      expect(company.client_operating_profiles.count).to eq(2)
      expect(audit_for(amended).metadata).to include("amended" => true, "provenance_only" => true)
      expect(audit_for(amended).metadata.fetch("explicit_override_keys")).to eq(
        "before" => v2.explicit_override_keys, "after" => v2.explicit_override_keys - %w[client_portal.sensitive_documents_visible]
      )
      expect(v2.explicit_override_keys).to include("client_portal.sensitive_documents_visible")

      period!(today - 3)
      expect { update_profile!(reset: %w[tips.default]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /payroll already uses from today/)
      expect(parity).to be_passed
    end

    it "never rewrites a past-dated version through the lifecycle rollback when a reset or adoption rides along" do
      create_profile!(ends_on: today - 11)
      blocked = create_profile!(effective_on: today - 10, version: 2, client_portal_enabled: true, offering: "payroll_portals",
        lifecycle_mode_activation_failed_at: 2.days.ago,
        options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } })
      stored = blocked.reload.attributes.except("updated_at")
      rollback = { "client_portal.employee_lifecycle_mode" => "approval_first" }

      [ { reset: %w[tips.default] }, { adopt: true } ].each do |provenance|
        expect { update_profile!(effective_on: today - 10, changes: rollback, **provenance) }
          .to raise_error(ClientOperatingProfiles::UpdateService::Invalid)
        expect(blocked.reload.attributes.except("updated_at")).to eq(stored)
      end
      expect(company.client_operating_profiles.count).to eq(2)

      # The rollback alone still amends the blocked version in place, pinned as before.
      expect(update_profile!(effective_on: today - 10, changes: rollback).id).to eq(blocked.id)
      expect(blocked.reload).to have_attributes(legacy_pinned: true)
    end

    it "refuses an in-place amendment that changes a pay value today when no pay period exists yet" do
      create_profile!
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      v2 = update_profile!(reset: %w[employee_portal.former_access_years])
      expect(company.pay_periods).to be_empty

      expect { update_profile!(reset: %w[tips.default]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /payroll already uses from today/)
      expect(v2.reload.explicit_override_keys).to include("tips.default")
      # A portal reset still amends in place.
      expect(update_profile!(reset: %w[client_portal.sensitive_documents_visible]).id).to eq(v2.id)
    end

    it "refuses an in-place amendment that changes a pay value on a later firm default date beyond existing periods" do
      create_profile!
      firm_default!({ "tips.default" => "paid_in_check" }, effective_on: today - 90).update!(ends_on: today + 29)
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today + 30)
      period!(today)
      v2 = update_profile!(reset: %w[employee_portal.former_access_years])
      expect(features.tips_default).to eq("paid_in_check")

      expect { update_profile!(reset: %w[tips.default]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /payroll already uses from today/)
      expect(v2.reload.explicit_override_keys).to include("tips.default")
      expect(company.client_operating_profiles.count).to eq(2)
    end

    it "keeps a same-day lifecycle rollback with a reset or adoption under the dated-version rules" do
      create_profile!(ends_on: today - 1)
      blocked = create_profile!(effective_on: today, version: 2, client_portal_enabled: true, offering: "payroll_portals",
        lifecycle_mode_activation_failed_at: 2.days.ago,
        options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } })
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      period!(today - 3, :calculated)
      stored = blocked.reload.attributes.except("updated_at")
      rollback = { "client_portal.employee_lifecycle_mode" => "approval_first" }

      [ { reset: %w[tips.default] }, { adopt: true } ].each do |provenance|
        expect { update_profile!(effective_on: today, changes: rollback, **provenance) }
          .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /calculated, approved, or committed/)
        expect(blocked.reload.attributes.except("updated_at")).to eq(stored)
      end

      expect(update_profile!(effective_on: today, changes: rollback).id).to eq(blocked.id)
      expect(blocked.reload).to have_attributes(legacy_pinned: true)
    end

    it "compares a first-ever reset today against the company's resolution without a saved version" do
      company.update!(payroll_intake_source_types: %w[spike_email],
        payroll_intake_settings: { "spike_email" => { "tips_default" => "paid_in_check" } })
      period!(today - 3, :calculated)
      expect(settings("spike_email").tips_default).to eq("paid_in_check")

      expect { update_profile!(reset: %w[employee_portal.former_access_years]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid)
      expect(company.client_operating_profiles).to be_empty
      expect(settings("spike_email").tips_default).to eq("paid_in_check")
    end

    it "requires the next draft period when a reset changes pay values on a calculated or committed period, and refuses ahead of a scheduled version" do
      create_profile!
      firm_default!({ "tips.default" => "already_paid_out" }, effective_on: today - 90)
      period!(today - 7, :calculated)
      draft = period!(today + 7)

      expect { update_profile!(reset: %w[tips.default]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /next draft pay period \(#{draft.start_date.iso8601}\)/)
      expect(company.client_operating_profiles.count).to eq(1)

      # A non-pay reset still takes effect today.
      expect(update_profile!(reset: %w[employee_portal.former_access_years])).to have_attributes(effective_on: today)

      scheduled = update_profile!(effective_on: draft.start_date, reset: %w[tips.default])
      expect(scheduled).to have_attributes(effective_on: draft.start_date, legacy_pinned: false)
      expect { update_profile!(reset: %w[client_portal.sensitive_documents_visible]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /scheduled for #{draft.start_date.iso8601}/)
      expect(parity).to be_passed
      expect(parity(on: draft.start_date)).to be_passed
    end

    it "adopts every firm default at once under the same rules, dropping the workbook marker" do
      company.update!(payroll_intake_source_types: %w[cornerstone_workbook])
      create_workbook_baseline!(before: today - 30)
      firm_default!({ "tips.default" => "already_paid_out", "overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset",
        "employee_portal.former_access_years" => 6 }, effective_on: today - 90)

      profile = update_profile!(adopt: true)

      expect(profile).to have_attributes(legacy_pinned: false, explicit_override_keys: [])
      expect(profile.inherits_legacy_workbook_defaults?).to be(false)
      expect(settings("cornerstone_workbook")).to have_attributes(tips_default: "already_paid_out", overtime_mode: "source_reports",
        workweek_alignment: "warn_if_offset")
      expect(features.former_access_years).to eq(6)
      expect(audit_for(profile).metadata).to include("adopt_firm_defaults" => true)
      expect(parity).to be_passed

      expect { update_profile!(adopt: true) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /Change at least one setting/)
    end

    it "records explicit overrides on an unpinned version and enforces 29 CFR 778.104 across the coupled layers" do
      create_profile!
      firm_default!({ "overtime.mode" => "source_reports", "workweek.alignment" => "warn_if_offset" }, effective_on: today - 90)
      v2 = update_profile!(adopt: true)
      draft = period!(today + 7)

      expect { update_profile!(effective_on: draft.start_date, changes: { "overtime.mode" => "weekly_split" }) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /Warn if offset requires Source reports/)

      v3 = update_profile!(effective_on: draft.start_date, changes: { "workweek.alignment" => "aligned" })
      expect(v3.explicit_override_keys).to eq(%w[overtime.mode workweek.alignment])
      expect(v3.options).to include("overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "aligned" })
      expect(CompanyFeatures.for(company, on: draft.end_date)).to have_attributes(overtime_mode: "source_reports", workweek_alignment: "aligned")
      expect(v2.reload.legacy_pinned).to be(false)
      expect(parity(on: draft.start_date)).to be_passed

      expect { update_profile!(reset: %w[unknown.key]) }.to raise_error(ClientOperatingProfiles::UpdateService::Invalid)
      expect { update_profile!(effective_on: draft.start_date, changes: { "tips.default" => "already_paid_out" }, reset: %w[tips.default]) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /not both/)
    end

    it "refuses overriding an unentitled module's setting on an enforced company, while reset and the platform default stay allowed" do
      create_profile!
      PlatformEntitlements::InitialAssigner.new(actor: actor, reason: "Base plan")
        .assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced")
      draft = period!(today + 7)

      expect { update_profile!(effective_on: draft.start_date, changes: { "client_portal.sensitive_documents_visible" => true }) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled)
      expect { update_profile!(effective_on: draft.start_date, changes: { "employee_portal.former_access_years" => 5 }) }
        .to raise_error(PlatformEntitlements::ModuleNotEntitled)

      expect(update_profile!(reset: %w[client_portal.sensitive_documents_visible])).to have_attributes(legacy_pinned: false)
      expect(update_profile!(effective_on: draft.start_date, changes: { "tips.default" => "already_paid_out" })).to be_persisted
    end
  end

  describe "payday rule layering" do
    let(:rule) { PaydayRule::RULE_SETTING }

    def payday_differences(on: today)
      parity(on: on).differences.map(&:field).grep(/payday|profile\.audit/)
    end

    it "keeps parity for a new company whose unset rule follows a dated firm default, before and after later versions" do
      expect(company.payday_rule_baseline).to be_nil
      create_profile!
      firm_default!({ rule => "previous_business_day" }, effective_on: today - 10)

      expect(features.option(rule)).to eq("previous_business_day")
      expect(payday_differences).to be_empty

      period!(today)
      update_profile!(changes: { "payday.calendar" => "fed_only" })
      expect(payday_differences).to be_empty
      period!(today + 14)
      update_profile!(effective_on: today + 14, changes: { rule => "next_business_day" })
      expect(payday_differences(on: today + 14)).to be_empty
    end

    it "stores the rule when unpinning makes it an explicit override, so later firm defaults don't move it" do
      create_profile!
      profile = update_profile!(reset: %w[tips.default])

      expect(profile.explicit_override_keys).to include(rule)
      expect(profile.options.dig("payday", "non_business_day_rule")).to eq("keep_in_calendar_year")
      firm_default!({ rule => "previous_business_day" })
      resolution = features.config_resolver.resolve(rule)
      expect(resolution).to have_attributes(value: "keep_in_calendar_year", provenance: :client)
      expect(payday_differences).to be_empty
    end

    it "keeps an untouched existing company on scheduled dates through an unrelated reset" do
      company.update!(payday_rule_baseline: "no_shift")
      create_profile!
      firm_default!({ rule => "previous_business_day" })
      update_profile!(reset: %w[tips.default])

      expect(company.reload.payday_rule_baseline).to eq("no_shift")
      expect(features.option(rule)).to eq("no_shift")
    end

    it "lets an existing company inherit once staff adopt firm defaults, ending the baseline in the audited save" do
      company.update!(payday_rule_baseline: "no_shift")
      create_profile!
      firm_default!({ rule => "previous_business_day" })

      profile = update_profile!(adopt: true)
      expect(company.reload).to have_attributes(payday_rule_baseline: "no_shift", payday_rule_baseline_until: today)
      expect(features.option(rule)).to eq("previous_business_day")
      expect(features(on: today - 1).option(rule)).to eq("no_shift")
      metadata = audit_for(profile).metadata
      expect(metadata).to include("payday_rule_baseline_until" => { "before" => nil, "after" => today.iso8601 })
      expect(metadata.dig("resolved_before_values", "features", rule)).to eq("no_shift")
      expect(metadata.dig("resolved_after_values", "features", rule)).to eq("previous_business_day")
      expect(payday_differences).to be_empty
    end

    it "keeps no_shift until a scheduled adoption takes effect, and leaves earlier dates alone" do
      company.update!(payday_rule_baseline: "no_shift")
      create_profile!
      firm_default!({ rule => "previous_business_day" })
      later = today + 14
      period!(later)

      update_profile!(effective_on: later, adopt: true)
      expect(company.reload.payday_rule_baseline_until).to eq(later)
      expect(features.option(rule)).to eq("no_shift")
      expect(features(on: later - 1).option(rule)).to eq("no_shift")
      expect(features(on: later).option(rule)).to eq("previous_business_day")
      expect(payday_differences(on: later)).to be_empty
    end

    it "clears the baseline when staff reset just the rule on an unpinned profile, instead of refusing an empty change" do
      company.update!(payday_rule_baseline: "no_shift")
      create_profile!(legacy_pinned: false, explicit_override_keys: [])
      firm_default!({ rule => "next_business_day" })
      expect(features.option(rule)).to eq("no_shift")

      profile = update_profile!(reset: [ rule ])
      expect(company.reload.payday_rule_baseline_until).to eq(today)
      expect(features.option(rule)).to eq("next_business_day")
      metadata = audit_for(profile).metadata
      expect(metadata).to include("provenance_only" => true)
      expect(metadata.dig("resolved_after_values", "features", rule)).to eq("next_business_day")
      expect(payday_differences).to be_empty
    end

    it "lets an explicit override be reset back to the firm default on an existing company" do
      company.update!(payday_rule_baseline: "no_shift")
      create_profile!(legacy_pinned: false, explicit_override_keys: [ rule ],
        options: { "payday" => { "non_business_day_rule" => "keep_in_calendar_year" } })
      firm_default!({ rule => "previous_business_day" })
      expect(features.option(rule)).to eq("keep_in_calendar_year")

      profile = update_profile!(reset: [ rule ])
      expect(company.reload.payday_rule_baseline_until).to eq(today)
      expect(features.option(rule)).to eq("previous_business_day")
      expect(audit_for(profile).metadata.dig("resolved_after_values", "features", rule)).to eq("previous_business_day")
    end

    it "records the rule it stores when an in-place amendment makes it an explicit override" do
      create_profile!
      period!(today)
      v2 = update_profile!(changes: { "payday.calendar" => "fed_only" })
      expect(v2.options.dig("payday", "non_business_day_rule")).to be_nil

      amended = update_profile!(reset: %w[tips.default])
      expect(amended.id).to eq(v2.id)
      expect(amended.reload.options.dig("payday", "non_business_day_rule")).to eq("keep_in_calendar_year")
      expect(audit_for(amended).metadata).to include("amended" => true,
        "materialized_values" => { rule => "keep_in_calendar_year" })
      firm_default!({ rule => "previous_business_day" })
      expect(payday_differences).to be_empty
    end
  end

  describe "OrganizationConfigDefaults::UpdateService" do
    it "writes same-day and future-dated versions as one non-overlapping timeline with insert-only audits" do
      first = save_firm_defaults!({ "tips.default" => "already_paid_out" })
      second = save_firm_defaults!({ "tips.default" => "paid_in_check" })
      expect(first.reload.superseded_at).to be_present
      expect(second).to have_attributes(version: 2, effective_on: today, ends_on: nil)

      future = save_firm_defaults!({ "employee_portal.former_access_years" => 4 }, effective_on: today + 30)
      expect(second.reload).to have_attributes(ends_on: today + 29, superseded_at: nil)
      expect(OrganizationConfigDefault.for_date(organization.id, today + 29)).to eq(second)
      expect(OrganizationConfigDefault.for_date(organization.id, today + 30)).to eq(future)

      earlier = save_firm_defaults!({ "employee_portal.former_access_years" => 5 }, effective_on: today + 10)
      expect(future.reload.superseded_at).to be_present
      expect(second.reload.ends_on).to eq(today + 9)
      expect(OrganizationConfigDefault.for_date(organization.id, today + 40)).to eq(earlier)

      audits = AuditLog.where(action: OrganizationConfigDefaults::UpdateService::AUDIT_ACTION, organization_id: organization.id)
      expect(audits.count).to eq(4)
      expect(audits.order(:id).last.metadata).to include("version" => 4, "superseded_versions" => [ 3 ], "closed_version" => 2,
        "after_options" => { "employee_portal.former_access_years" => 5 })
    end

    it "re-reads the actor under the organization lock, refusing one demoted or deactivated while it waited" do
      [ { role: "admin" }, { active: false } ].each do |change|
        stale = User.find(actor.id)
        service = OrganizationConfigDefaults::UpdateService.new(organization: organization, actor: stale,
          effective_on: today.iso8601, options: { "tips.default" => "already_paid_out" }, reason: "Synthetic", expected_version: nil)
        allow(OrganizationLock).to receive(:acquire!).and_wrap_original do |original, *args, **options|
          User.where(id: actor.id).update_all(change)
          original.call(*args, **options)
        end
        expect { service.call }.to raise_error(OrganizationConfigDefaults::UpdateService::Forbidden)
        expect(OrganizationConfigDefault.where(organization_id: organization.id)).to be_empty
        User.where(id: actor.id).update_all(role: "org_admin", active: true)
      end
    end

    it "validates dates, reasons, options, actor and optimistic version" do
      expect { save_firm_defaults!({ "tips.default" => "paid_in_check" }, effective_on: today - 1) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Invalid, /today/)
      expect { save_firm_defaults!({ "year_end.kind_of_employer" => "F" }) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Invalid, /can't be a firm default/)
      expect { save_firm_defaults!({ "overtime.mode" => "weekly_split", "workweek.alignment" => "warn_if_offset" }) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Invalid, /778.104/)
      expect { save_firm_defaults!({ "tips.default" => "paid_in_check" }, reason: " ") }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Invalid, /reason/)
      expect do
        OrganizationConfigDefaults::UpdateService.new(organization: organization, actor: actor, effective_on: today.iso8601,
          options: {}, reason: "x", expected_version: 3).call
      end.to raise_error(OrganizationConfigDefaults::UpdateService::Conflict)
      admin = create(:user, company: company, organization: organization, role: :admin)
      expect do
        OrganizationConfigDefaults::UpdateService.new(organization: organization, actor: admin, effective_on: today.iso8601,
          options: {}, reason: "x", expected_version: nil).call
      end.to raise_error(OrganizationConfigDefaults::UpdateService::Forbidden)
    end

    it "refuses a pay-calculation default that would reach an inheriting company's calculated period, naming the earliest safe date" do
      inheriting = company
      create_profile!(version: 1, ends_on: today - 31)
      create_profile!(effective_on: today - 30, version: 2, legacy_pinned: false)
      committed = period!(today - 14, :committed)
      period!(today, :calculated)
      period!(today + 14)

      pinned_company = create(:company, organization: organization)
      create(:pay_period, :committed, company: pinned_company, start_date: today, end_date: today + 13, pay_date: today + 18)

      error = nil
      expect { save_firm_defaults!({ "tips.default" => "already_paid_out" }, effective_on: today - 0) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Blocked) { |raised| error = raised }
      expect(error.as_json).to include(code: "pay_period_immutable", blocking_company_id: inheriting.id,
        earliest_safe_effective_on: (today + 14).iso8601)
      expect(OrganizationConfigDefault.where(organization_id: organization.id)).to be_empty
      expect(committed.reload.status).to eq("committed")

      # Non-pay defaults and the earliest safe date go through; drafts take the new value.
      save_firm_defaults!({ "employee_portal.former_access_years" => 4 })
      save_firm_defaults!({ "tips.default" => "already_paid_out", "employee_portal.former_access_years" => 4 }, effective_on: today + 14)
      expect(settings_for_draft = PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook",
        on: today + 27)).to be_present
      expect(CompanyFeatures.for(company, on: today + 27).tips_default).to eq("already_paid_out")
      expect(CompanyFeatures.for(company, on: today + 13).tips_default).to eq("paid_in_check")
      expect(settings_for_draft.to_evidence).to be_present
    end

    it "treats a firm overtime pair equal to the platform default as a change for a semimonthly workbook schedule" do
      company.update!(pay_frequency: "semimonthly", payroll_intake_source_types: %w[cornerstone_workbook])
      create_workbook_baseline!(before: today - 30)
      firm_default!({ "employee_portal.former_access_years" => 5 }, effective_on: today - 90)
      update_profile!(adopt: true)
      start = today.day <= 15 ? today.beginning_of_month : today.change(day: 16)
      finish = start.day == 1 ? start + 14 : start.end_of_month
      period = create(:pay_period, :calculated, company: company, start_date: start, end_date: finish, pay_date: finish + 5)
      resolved = -> { PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", pay_period: period) }
      expect(resolved.call.overtime_mode).to eq("source_reports")
      platform_pair = { "overtime.mode" => "weekly_split", "workweek.alignment" => "aligned" }

      expect { save_firm_defaults!(platform_pair.merge("employee_portal.former_access_years" => 5)) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Blocked) { |error| expect(error.pay_period).to eq(period) }
      expect(resolved.call.overtime_mode).to eq("source_reports")

      # Dropping a firm pair that equals the platform default flips the schedule back.
      OrganizationConfigDefault.update_all(superseded_at: Time.current)
      firm_default!(platform_pair.merge("employee_portal.former_access_years" => 5), effective_on: today - 90)
      expect(resolved.call.overtime_mode).to eq("weekly_split")
      expect { save_firm_defaults!({ "employee_portal.former_access_years" => 5 }) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Blocked) { |error| expect(error.pay_period).to eq(period) }
      expect(resolved.call.overtime_mode).to eq("weekly_split")
    end

    it "evaluates inheritance per period on the profile version in effect on its end date, including scheduled versions" do
      create_profile!
      draft = period!(today + 14)
      update_profile!(effective_on: draft.start_date, reset: %w[tips.default])
      period!(today, :calculated)
      draft.update_columns(status: "calculated")

      expect { save_firm_defaults!({ "tips.default" => "already_paid_out" }) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Blocked) { |error|
          expect(error.pay_period).to eq(draft)
          expect(error.earliest_safe_effective_on).to eq(draft.end_date + 1)
        }

      # An explicit override (not inheriting) and a training baseline are judged the same way.
      draft.update_columns(status: "draft")
      allow_any_instance_of(PayPeriod).to receive(:training_baseline?) { |period| period.id == draft.id }
      expect { save_firm_defaults!({ "tips.default" => "already_paid_out" }) }
        .to raise_error(OrganizationConfigDefaults::UpdateService::Blocked)
      company.client_operating_profiles.order(:version).last.update_columns(explicit_override_keys: %w[tips.default])
      expect(save_firm_defaults!({ "tips.default" => "already_paid_out" })).to be_persisted
    end
  end
end
