# frozen_string_literal: true

require "rails_helper"

# p1.02: profile versions are never rewritten in place, derived versions keep
# their provenance, portal preferences can wait while a portal is off, and
# operating_profiles:parity replays versions split ahead of scheduled ones.
RSpec.describe "Operating profile immutability and parity" do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:actor) { create(:user, company: company, organization: organization, role: :org_admin) }
  let(:today) { PayrollBusinessClock.today }
  let(:audit_action) { ClientOperatingProfiles::UpdateService::AUDIT_ACTION }
  let(:activated_at) { 3.days.ago.change(usec: 0) }

  before { create(:company_assignment, user: actor, company: company) }

  def create_profile!(effective_on: today - 60, version: 1, options: {}, **attributes)
    base = ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: effective_on)
    ClientOperatingProfile.create!(base.merge(version: version, options: base.fetch(:options).deep_merge(options), **attributes))
  end

  def create_workbook_baseline!(before:, **attributes)
    base = ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(company, before: before)
    ClientOperatingProfile.create!(base.merge(attributes))
  end

  def draft_period!(start_date)
    create(:pay_period, company: company, start_date: start_date, end_date: start_date + 13, pay_date: start_date + 18)
  end

  def update_profile!(effective_on:, changes:, reason: "Document the synthetic client's operating terms")
    lock_version = company.client_operating_profiles.history_order.first&.lock_version || 0
    ClientOperatingProfiles::UpdateService.new(company: company, actor: actor, effective_on: effective_on.iso8601,
      changes: changes, reason: reason, lock_version: lock_version).call
  end

  def write_switches!(values, reason: "Synthetic switch change")
    company.with_lock do
      EmployeeAppSwitch::ProfileWriter.apply!(company: company, actor: actor, values: values, reason: reason)
    end
  end

  def parity(on: today)
    ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: on)
  end

  def workbook_settings(on: today)
    PayrollIntake::EffectiveSettings.for(company: company, source_type: "cornerstone_workbook", on: on)
  end

  def creation_audit(profile)
    AuditLog.where(action: audit_action, record_id: profile.id).order(:id).first
  end

  def expect_same_workbook_resolution(before, after)
    expect(after).to have_attributes(
      tips_default: before.tips_default, overtime_mode: before.overtime_mode,
      workweek_alignment: before.workweek_alignment, required_sources: before.required_sources
    )
    expect(after.source).to eq("operating_profile")
  end

  describe "provenance columns" do
    it "defaults every version to legacy-pinned with no explicit overrides and validates the override list" do
      profile = create_profile!
      expect(profile.reload).to have_attributes(legacy_pinned: true, explicit_override_keys: [])
      expect(ClientOperatingProfile.columns_hash.fetch("legacy_pinned")).to have_attributes(null: false, default: "true")
      expect(ClientOperatingProfile.columns_hash.fetch("explicit_override_keys")).to have_attributes(null: false)

      [ %w[tips.default tips.default], %w[not.a.setting], { "tips.default" => true } ].each do |keys|
        expect(profile.update(explicit_override_keys: keys)).to be(false)
      end
      expect(profile.update(explicit_override_keys: %w[tips.default employee_portal.former_access_years])).to be(true)
      expect do
        ClientOperatingProfile.transaction(requires_new: true) { profile.update_columns(explicit_override_keys: {}) }
      end.to raise_error(ActiveRecord::StatementInvalid, /explicit_override_keys_array_check/)
    end
  end

  describe "carrying provenance forward" do
    it "keeps legacy_pinned and explicit overrides on versions the editor and the employee app switch derive" do
      create_profile!(client_portal_enabled: true, legacy_pinned: false, explicit_override_keys: %w[tips.default])

      switched = write_switches!({ "client_portal_enabled" => false }).sole
      expect(switched).to have_attributes(version: 2, effective_on: today, legacy_pinned: false,
        explicit_override_keys: %w[tips.default])

      draft_period!(today + 8)
      edited = update_profile!(effective_on: today + 8, changes: { "tips.default" => "already_paid_out" })
      expect(edited).to have_attributes(version: 3, legacy_pinned: false, explicit_override_keys: %w[tips.default])
      expect(parity).to be_passed
      expect(parity(on: today + 8)).to be_passed
    end

    it "leaves a lazily created baseline and the version split from it legacy-pinned" do
      draft_period!(today + 8)
      edited = update_profile!(effective_on: today + 8, changes: { "tips.default" => "already_paid_out" })

      expect(company.client_operating_profiles.order(:version).pluck(:version, :legacy_pinned, :explicit_override_keys))
        .to eq([ [ 1, true, [] ], [ 2, true, [] ] ])
      expect(edited.version).to eq(2)
    end
  end

  describe "splitting a version 1 workbook backfill baseline" do
    before do
      company.update!(pay_frequency: "biweekly", payroll_intake_source_types: %w[cornerstone_workbook],
        payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } })
    end

    it "keeps what payroll resolves when the employee app switch closes the client portal" do
      baseline = create_workbook_baseline!(before: today - 30)
      expect(baseline).to be_legacy_workbook_baseline
      expect(baseline).to have_attributes(client_portal_enabled: true)
      expect(baseline.option_value("tips.default")).to eq("paid_in_check")
      kept = baseline.attributes.slice("options", "changed_by_id", "reason", "effective_on", "version", "legacy_pinned")
      before = workbook_settings
      expect(before.source).to eq("company_intake_settings")

      split = write_switches!({ "client_portal_enabled" => false }, reason: "Plan downgrade").sole

      expect(split).to have_attributes(version: 2, effective_on: today, client_portal_enabled: false, legacy_pinned: true)
      expect(split).to be_inherits_legacy_workbook_defaults
      expect(split.option_value("tips.default")).to eq("already_paid_out")
      expect(split.option_value("intake.required_sources")).to be_nil
      expect(baseline.reload.attributes.slice(*kept.keys)).to eq(kept)
      expect(baseline.ends_on).to eq(today - 1)
      expect_same_workbook_resolution(before, workbook_settings)

      audit = creation_audit(split)
      expect(audit).to have_attributes(actor_type: "staff_user", user_id: actor.id)
      expect(audit.metadata).to include(
        "changed_fields" => match_array(%w[client_portal_enabled tips.default]),
        "before_values" => { "client_portal_enabled" => true, "tips.default" => "paid_in_check" },
        "after_values" => { "client_portal_enabled" => false, "tips.default" => "already_paid_out" }
      )
      expect(audit.metadata).not_to have_key("parent_version")
      expect(parity).to be_passed
    end

    it "moves a same-day baseline to yesterday instead of changing it" do
      baseline = create_workbook_baseline!(before: today + 1, effective_on: today)
      expect(baseline.effective_on).to eq(today)
      before = workbook_settings

      split = write_switches!({ "client_portal_enabled" => false }).sole

      expect(baseline.reload).to have_attributes(effective_on: today - 1, ends_on: today - 1, changed_by_id: nil,
        reason: ClientOperatingProfiles::LegacyProfileBuilder::BACKFILL_REASON, client_portal_enabled: true)
      expect(split).to have_attributes(version: 2, effective_on: today)
      expect_same_workbook_resolution(before, workbook_settings)
      expect(parity).to be_passed
    end

    it "keeps what payroll resolves when the editor splits a lazily created baseline, without freezing required sources" do
      start = today + 8
      draft_period!(start)
      before = workbook_settings(on: start)

      edited = update_profile!(effective_on: start, changes: { "year_end.contact.name" => "Synthetic Filing Contact" })

      baseline = company.client_operating_profiles.find_by!(version: 1)
      expect(baseline).to be_legacy_workbook_baseline
      expect(edited).to have_attributes(version: 2, effective_on: start)
      expect(edited.option_value("tips.default")).to eq("already_paid_out")
      expect(edited.option_value("intake.required_sources")).to be_nil
      expect_same_workbook_resolution(before, workbook_settings(on: start))
      expect(creation_audit(edited).metadata.fetch("changed_fields")).to match_array(%w[tips.default year_end.contact.name])
      expect(parity).to be_passed
      expect(parity(on: start)).to be_passed

      # Required sources still follow the company's own intake settings.
      company.update!(payroll_intake_settings: company.payroll_intake_settings.deep_merge(
        "cornerstone_workbook" => { "required_sources" => [] }
      ))
      expect(workbook_settings(on: start).required_sources).to eq([])
    end

    it "audits an edit back to the baseline's stored tip default as a change from the resolved value" do
      baseline = create_workbook_baseline!(before: today - 30)
      kept = baseline.attributes.slice("options", "changed_by_id", "reason", "effective_on", "version", "legacy_pinned")
      start = today + 8
      draft_period!(start)
      expect(baseline.option_value("tips.default")).to eq("paid_in_check")
      expect(workbook_settings(on: start).tips_default).to eq("already_paid_out")

      edited = update_profile!(effective_on: start, changes: { "tips.default" => "paid_in_check" })

      expect(edited).to have_attributes(version: 2, effective_on: start)
      expect(edited.option_value("tips.default")).to eq("paid_in_check")
      expect(workbook_settings(on: start).tips_default).to eq("paid_in_check")
      expect(baseline.reload.attributes.slice(*kept.keys)).to eq(kept)
      audit = creation_audit(edited)
      expect(audit.metadata).to include(
        "changed_fields" => [], "before_values" => {}, "after_values" => {}, "baseline_split" => true,
        "resolved_before_values" => { "tips.default" => "already_paid_out" },
        "resolved_after_values" => { "tips.default" => "paid_in_check" }
      )
      expect(parity).to be_passed
      expect(parity(on: start)).to be_passed

      # An empty audit without the baseline split's resolved values explains nothing.
      AuditLog.record!(user: actor, company_id: company.id, organization_id: organization.id, action: audit_action,
        record_type: edited.class.name, record_id: edited.id, subject_name: company.name, event_category: "configuration",
        metadata: audit.metadata.except("baseline_split", "resolved_before_values", "resolved_after_values"))
      expect(parity(on: start).differences.map(&:field)).to include("profile.audit.v2")
    end

    it "refuses an edit that would only carry the baseline's resolved values" do
      draft_period!(today + 8)

      expect { update_profile!(effective_on: today + 8, changes: { "tips.default" => "already_paid_out" }) }
        .to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /Change at least one setting/)
    end
  end

  describe "splitting today's version ahead of a scheduled one" do
    it "numbers each new version after the highest and keeps parity on today and the scheduled dates" do
      create_profile!(client_portal_enabled: true)
      draft_period!(today + 7)
      scheduled = update_profile!(effective_on: today + 7, changes: { "tips.default" => "already_paid_out" })
      expect(scheduled.version).to eq(2)

      written = write_switches!({ "client_portal_enabled" => false }, reason: "Plan downgrade")
      split = written.find { |profile| profile.effective_on == today }
      expect(written.map(&:version)).to contain_exactly(2, 3)
      expect(split).to have_attributes(version: 3, ends_on: today + 6, client_portal_enabled: false)
      expect(scheduled.reload.client_portal_enabled).to be(false)
      expect(creation_audit(split).metadata).to include("parent_version" => 1, "version" => 3)
      expect(parity).to be_passed
      expect(parity(on: today + 7)).to be_passed

      draft_period!(today + 21)
      later = update_profile!(effective_on: today + 21, changes: { "year_end.contact.name" => "Synthetic Filing Contact" })
      expect(later).to have_attributes(version: 4, effective_on: today + 21)
      expect(creation_audit(later).metadata).to include("parent_version" => 2, "version" => 4)
      expect(company.client_operating_profiles.order(:version).pluck(:version)).to eq([ 1, 2, 3, 4 ])
      [ today, today + 7, today + 21 ].each { |date| expect(parity(on: date)).to be_passed }
    end

    describe "a split written with a single creation audit" do
      before do
        create_profile!(client_portal_enabled: true)
        draft_period!(today + 7)
        update_profile!(effective_on: today + 7, changes: { "tips.default" => "already_paid_out" })
      end

      # Writes version 3 from version 1 for today, ahead of scheduled version 2.
      def write_split!(changes, parent_version:)
        baseline = company.client_operating_profiles.find_by!(version: 1)
        before = OperatingProfileCatalog.values_for(baseline)
        baseline.update!(ends_on: today - 1)
        split = ClientOperatingProfile.create!(
          **OperatingProfileCatalog.attributes_from(before.merge(changes)),
          company: company, version: 3, effective_on: today, ends_on: today + 6, changed_by: actor, reason: "Synthetic split"
        )
        AuditLog.record!(user: actor, company_id: company.id, organization_id: organization.id, action: audit_action,
          record_type: split.class.name, record_id: split.id, subject_name: company.name, event_category: "configuration",
          metadata: { version: 3, effective_on: today.iso8601, reason: split.reason, amended: false,
                      changed_fields: changes.keys, before_values: before.slice(*changes.keys), after_values: changes,
                      parent_version: parent_version })
        split
      end

      it "replays from the parent its audit names" do
        write_split!({ "client_portal_enabled" => false, "tips.default" => "already_paid_out" }, parent_version: 1)

        expect(parity).to be_passed
      end

      it "flags a version that names itself as its parent" do
        # Version 2 explains this audit too, so only the parent number fails.
        write_split!({ "client_portal_enabled" => false }, parent_version: 3)

        expect(parity.differences.map(&:field)).to include("profile.audit.v3")
      end

      it "flags a version whose named parent doesn't explain its audit" do
        # Version 2 already pays tips out, so its values don't match the audit's before values.
        write_split!({ "tips.default" => "already_paid_out" }, parent_version: 2)

        expect(parity.differences.map(&:field)).to include("profile.audit.v3")
      end
    end
  end

  describe "turning portals off" do
    it "closes the client portal on today's and scheduled versions, clearing lifecycle activation only on rows it writes" do
      create_profile!(ends_on: today - 31)
      past = create_profile!(
        version: 2, effective_on: today - 30, ends_on: today + 13, client_portal_enabled: true,
        options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed", "uploaders" => [ actor.id ],
                                        "sensitive_documents_visible" => true } },
        lifecycle_mode_activated_at: activated_at
      )
      scheduled = create_profile!(
        version: 3, effective_on: today + 14, client_portal_enabled: true,
        options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } },
        lifecycle_mode_activation_failed_at: activated_at, lifecycle_mode_activation_blockers: { "staff_notifications" => 0 }
      )

      written = write_switches!({ "client_portal_enabled" => false }, reason: "Plan downgrade")

      split = written.find { |profile| profile.effective_on == today }
      expect(written.map(&:version)).to contain_exactly(3, 4)
      cleared = { lifecycle_mode_activated_at: nil, lifecycle_mode_activation_failed_at: nil, lifecycle_mode_activation_blockers: {} }
      expect(split).to have_attributes(version: 4, client_portal_enabled: false, ends_on: today + 13, **cleared)
      expect(split.option_value("client_portal.employee_lifecycle_mode")).to eq("client_managed")
      expect(split.option_value("client_portal.uploaders")).to eq([ actor.id ])
      expect(split.option_value("client_portal.sensitive_documents_visible")).to be(true)
      expect(scheduled.reload).to have_attributes(client_portal_enabled: false, **cleared)
      expect(past.reload).to have_attributes(client_portal_enabled: true, ends_on: today - 1, lifecycle_mode_activated_at: activated_at)
      expect(CompanyFeatures.for(company.reload).employee_lifecycle_mode).to eq("approval_first")
      expect(creation_audit(split).metadata).to include("parent_version" => 2)
      expect(AuditLog.where(action: audit_action, company_id: company.id).pluck(:actor_type).uniq).to eq([ "staff_user" ])
    end

    it "leaves rows that are already closed alone" do
      create_profile!(client_portal_enabled: false, lifecycle_mode_activation_failed_at: activated_at)

      expect(write_switches!({ "client_portal_enabled" => false })).to eq([])
      expect(company.client_operating_profiles.sole.lifecycle_mode_activation_failed_at).to eq(activated_at)
    end

    it "turns the client portal on only from the operating profile editor" do
      create_profile!

      expect { write_switches!({ "client_portal_enabled" => true }) }
        .to raise_error(EmployeeAppSwitch::Invalid, /operating profile editor/)
    end

    it "stops a demo's employee app while it keeps a non-default former access window" do
      demo = create_demo_company(organization: organization)
      demo.with_lock do
        EmployeeAppSwitch::ProfileWriter.apply!(company: demo, actor: actor, reason: "Fixture",
          values: { "employee_portal_enabled" => true, "employee_portal.features.stubs" => true })
      end
      current = ClientOperatingProfile.for_date(demo.id, today)
      current.update!(options: current.options.deep_merge("employee_portal" => { "former_access_years" => 5 }))

      EmployeeAppSwitch::DemoStop.call(organization: organization, actor: actor, reason: "Rehearsal over")

      stopped = ClientOperatingProfile.for_date(demo.id, today)
      expect(stopped.employee_portal_enabled).to be(false)
      expect(stopped.option_value("employee_portal.features.stubs")).to be(false)
      expect(stopped.option_value("employee_portal.former_access_years")).to eq(5)
    end
  end

  describe "dormant portal preferences" do
    it "allows only the dormant preferences to differ from their defaults while a portal is off" do
      values = OperatingProfileCatalog.values_for(create_profile!)
      dormant = values.merge("client_portal.sensitive_documents_visible" => true, "employee_portal.former_access_years" => 5)
      expect(OperatingProfileCatalog.change_errors(dormant)).to be_empty

      started = values.merge("client_portal.employee_lifecycle_mode" => "client_managed")
      expect(OperatingProfileCatalog.change_errors(started, before: values)).to include(/requires Client portal enabled/)

      on = started.merge("client_portal_enabled" => true, "employee_portal_enabled" => true, "employee_portal.features.stubs" => true)
      off = on.merge("client_portal_enabled" => false, "employee_portal_enabled" => false)
      expect(OperatingProfileCatalog.change_errors(off, before: on)).to include(/pay stubs requires Employee portal enabled/)
      expect(OperatingProfileCatalog.change_errors(off.merge("employee_portal.features.stubs" => false), before: on)).to be_empty

      # Forthcoming employee portal features turn off with the portal too.
      %w[employee_portal.features.documents employee_portal.features.pto employee_portal.features.bank_requests].each do |key|
        featured = values.merge("employee_portal_enabled" => true, key => true)
        expect(OperatingProfileCatalog.change_errors(featured.merge("employee_portal_enabled" => false), before: featured))
          .to include("#{OperatingProfileCatalog.fetch(key).label} requires Employee portal enabled.")
      end
    end

    it "exempts only the former access window from the employee portal's milestone lock" do
      expect(OperatingProfileCatalog.locked_milestone_for(OperatingProfileCatalog.fetch("employee_portal.former_access_years"))).to be_nil
      expect(OperatingProfileCatalog.locked_keys).to include("employee_portal_enabled", *EmployeeAppSwitch::KEYS, *CompanyFeatures::LOCKED_OFF)
      expect(OperatingProfileCatalog.locked_keys).not_to include("employee_portal.former_access_years")
    end
  end
end
