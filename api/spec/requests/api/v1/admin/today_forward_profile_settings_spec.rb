# frozen_string_literal: true

require "rails_helper"

# Phone sign-in, former employee access and the year-end contact may start
# today. Pay must resolve the same before and after, on every period.
RSpec.describe "Operating profile settings that start today", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) do
    create(:company, name: "Fictional Payroll Client", payroll_intake_source_types: %w[mosa_revel cornerstone_workbook],
      payroll_intake_primary_portal_source: "mosa_revel")
  end
  let(:role) { "org_admin" }
  let(:actor) { create(:user, company: company, organization: company.organization, role: role) }
  let(:path) { "/api/v1/admin/companies/#{company.id}/operating_profile" }
  let(:today) { PayrollBusinessClock.today }
  let(:access_changes) do
    { "employee_portal.phone_sign_in" => true, "employee_portal.former_access_years" => 4, "year_end.contact.name" => "Fictional Filing Contact",
      "year_end.contact.phone" => "671-555-0142", "year_end.contact.email" => "filing@example.test" }
  end

  # Past committed, one calculated across today, and a later draft.
  let!(:periods) do
    [ [ today - 24, :committed ], [ today - 10, :calculated ], [ today + 4, nil ] ].map do |start, status|
      create(:pay_period, *status, company: company, start_date: start, end_date: start + 13, pay_date: start + 18)
    end
  end

  before do
    create(:company_assignment, user: actor, company: company)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
  end

  def save(changes: access_changes, on: today, **overrides)
    lock_version = company.client_operating_profiles.history_order.first&.lock_version || 0
    patch path, params: { effective_on: on.iso8601, lock_version: lock_version, reason: "Restaurant staff have no email", changes: changes }
      .merge(overrides), as: :json
  end

  def profile!(version: 1, effective_on: today - 60, options: {}, **attributes)
    ClientOperatingProfile.create!({
      company: company, effective_on: effective_on, version: version, offering: "payroll_service", hours_source: "manual",
      client_portal_enabled: true, employee_portal_enabled: true, options: options, reason: "Synthetic version #{version}"
    }.merge(attributes))
  end

  # Everything payroll reads, from saved data alone: every resolved setting on
  # each period and date, except the ones being changed.
  def pay_rules
    company.reload
    dates = periods.map { |period| { pay_period: period } } + [ today - 1, today, today + 1, today + 30, today + 90 ].map { |date| { on: date } }
    dates.map do |at|
      date = at[:on] || at[:pay_period].end_date
      profile = ClientOperatingProfile.for_date(company.id, date)
      resolved = ClientOperatingProfiles::ResolvedSettings.values(company: company, profile: profile,
        source_types: PayrollIntake::Registry.keys, **at)
      resolved["features"] = resolved.fetch("features").except(*ClientOperatingProfiles::TodayForwardWriter::KEYS)
      features = CompanyFeatures.for(company, on: date)
      sources = PayrollIntake::Registry.keys.index_with do |key|
        PayrollIntake::EffectiveSettings.for(company: company, source_type: key, **at).to_h.slice(:tips_default, :overtime_mode, :workweek_alignment, :required_sources)
      end
      [ resolved, sources, features.profile.hours_source, features.profile.intake_adapter, features.profile.effective_intake_rules_format ]
    end
  end

  def parity_passes?
    [ today, today + 30 ].all? { |on| ClientOperatingProfiles::ParityChecker.call(companies: Company.where(id: company.id), on: on).passed? }
  end

  it "allows exactly these settings, none of which payroll calculates from" do
    expect(ClientOperatingProfiles::TodayForwardWriter::KEYS).to match_array(access_changes.keys)
    expect(ClientOperatingProfiles::TodayForwardWriter::KEYS & PlatformConfigCatalog::PAY_CALC_KEYS).to be_empty
    get path
    expect(response.parsed_body.fetch("today_forward_keys")).to match_array(access_changes.keys)
  end

  {
    "no saved profile" => ->(_spec) { },
    "a workbook client with no saved profile on a semimonthly schedule" => lambda { |spec|
      spec.company.update!(payroll_intake_source_types: %w[cornerstone_workbook], pay_frequency: "semimonthly")
    },
    "a workbook client whose saved per-file tips differ" => lambda { |spec|
      spec.company.update!(payroll_intake_source_types: %w[cornerstone_workbook],
        payroll_intake_settings: { "cornerstone_workbook" => { "tips_default" => "already_paid_out" } })
      ClientOperatingProfile.create!(ClientOperatingProfiles::LegacyProfileBuilder.baseline_attributes_for(spec.company, before: spec.today - 60))
    },
    "a workbook version with overtime left unset" => lambda { |spec|
      spec.company.update!(pay_frequency: "semimonthly")
      spec.profile!(version: 2, hours_source: "intake_adapter", intake_adapter: "cornerstone_workbook")
    },
    "a Revel client with explicit pay rules" => lambda { |spec|
      spec.profile!(version: 2, hours_source: "intake_adapter", intake_adapter: "mosa_revel",
        options: { "tips" => { "default" => "already_paid_out" }, "overtime" => { "mode" => "source_reports" }, "workweek" => { "alignment" => "warn_if_offset" } })
    },
    "a client that follows firm defaults, with another starting later" => lambda { |spec|
      from = spec.today
      firm_default = lambda do |version, **attributes|
        OrganizationConfigDefault.create!(organization: spec.company.organization, version: version, reason: "Firm standard", changed_by: spec.actor, **attributes)
      end
      spec.travel_to(90.days.ago) { firm_default.call(1, effective_on: from - 90, ends_on: from + 9, options: { "tips.default" => "paid_in_check" }) }
      firm_default.call(2, effective_on: from + 10, options: { "tips.default" => "already_paid_out" })
      spec.profile!(version: 2, legacy_pinned: false, explicit_override_keys: [])
    }
  }.each do |name, setup|
    it "leaves every pay rule and finished payroll as it was for #{name}" do
      setup.call(self)
      items = periods.first(2).map { |period| create(:payroll_item, pay_period: period, employee: create(:employee, company: company), gross_pay: 1200, net_pay: 950) }
      finished = -> { [ *periods.first(2), *items ].map { |record| record.reload.attributes } }
      rules = pay_rules
      records = finished.call

      save
      expect(response).to have_http_status(:ok), response.body

      expect(pay_rules).to eq(rules)
      expect(finished.call).to eq(records)
      now = CompanyFeatures.for(company.reload)
      expect(now.profile.effective_on).to eq(today)
      access_changes.each { |key, value| expect(now.option(key)).to eq(value) }
      expect(CompanyFeatures.for(company, on: today - 1).phone_sign_in?).to be(false)
    end
  end

  it "stores only the named settings, and leaves unset ones unset" do
    before = profile!(version: 2, options: { "tips" => { "default" => "already_paid_out" } })
    save(changes: { "employee_portal.phone_sign_in" => true })
    expect(response).to have_http_status(:ok), response.body
    saved = company.client_operating_profiles.find_by!(version: 3)
    expect(saved.options).to eq("tips" => { "default" => "already_paid_out" }, "employee_portal" => { "phone_sign_in" => true })
    expect(before.reload).to have_attributes(ends_on: today - 1, options: { "tips" => { "default" => "already_paid_out" } })
  end

  it "gives a scheduled version the change without losing its own, and audits both" do
    profile!(effective_on: company.created_at.to_date - 400, ends_on: today + 3, employee_portal_enabled: false, client_portal_enabled: false)
    scheduled = profile!(version: 2, effective_on: today + 4, hours_source: "intake_adapter", intake_adapter: "mosa_revel", lock_version: 3,
      options: { "tips" => { "default" => "already_paid_out" }, "overtime" => { "mode" => "source_reports" } })
    rules = pay_rules

    expect { save(changes: { "employee_portal.phone_sign_in" => true }) }
      .to change { AuditLog.where(action: ClientOperatingProfiles::UpdateService::AUDIT_ACTION, company_id: company.id).count }.by(2)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("saved")).to include("version" => 3, "effective_on" => today.iso8601, "ends_on" => (today + 3).iso8601)
    expect(response.parsed_body.fetch("lock_version")).to eq(4)
    expect(scheduled.reload).to have_attributes(effective_on: today + 4, ends_on: nil, hours_source: "intake_adapter", intake_adapter: "mosa_revel",
      options: { "tips" => { "default" => "already_paid_out" }, "overtime" => { "mode" => "source_reports" }, "employee_portal" => { "phone_sign_in" => true } })
    expect(pay_rules).to eq(rules)
    split = AuditLog.find_by!(record_id: response.parsed_body.dig("saved", "id"), record_type: "ClientOperatingProfile")
    expect(split).to have_attributes(user: actor)
    expect(split.metadata).to include("source" => "today_forward_settings", "parent_version" => 1, "amended" => false,
      "before_values" => { "employee_portal.phone_sign_in" => false }, "after_values" => { "employee_portal.phone_sign_in" => true })
  end

  it "moves the conflict check on even when the scheduled version already had the value" do
    profile!(ends_on: today + 3)
    scheduled = profile!(version: 2, effective_on: today + 4, options: { "employee_portal" => { "phone_sign_in" => true } })
    stale = scheduled.lock_version
    save(changes: { "employee_portal.phone_sign_in" => true })
    expect(response).to have_http_status(:ok), response.body
    save(changes: { "employee_portal.phone_sign_in" => false }, lock_version: stale)
    expect(response).to have_http_status(:conflict)
  end

  it "amends the version that already started today, and keeps the audit trail replayable" do
    save(changes: { "employee_portal.phone_sign_in" => true })
    expect(response).to have_http_status(:ok), response.body
    expect { save(changes: { "year_end.contact.name" => "Second Contact" }) }.not_to change { company.client_operating_profiles.count }
    expect(response).to have_http_status(:ok), response.body
    expect(CompanyFeatures.for(company.reload)).to have_attributes(phone_sign_in?: true)
    expect(CompanyFeatures.for(company).option("year_end.contact.name")).to eq("Second Contact")
    expect(parity_passes?).to be(true)

    expect { save(changes: { "year_end.contact.name" => "Second Contact" }) }.not_to change(AuditLog, :count)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "makes former employee access this client's own choice when it followed the firm" do
    profile!(version: 2, legacy_pinned: false, explicit_override_keys: %w[tips.default])
    save(changes: { "employee_portal.former_access_years" => 5 })
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("saved")).to include("legacy_pinned" => false,
      "explicit_override_keys" => %w[employee_portal.former_access_years tips.default])
    expect(CompanyFeatures.for(company.reload).former_access_years).to eq(5)
  end

  it "keeps a client-managed company's activation" do
    activated_at = 3.days.ago.change(usec: 0)
    profile!(version: 2, lifecycle_mode_activated_at: activated_at)
    save(changes: { "employee_portal.phone_sign_in" => true })
    expect(company.client_operating_profiles.find_by!(version: 3).lifecycle_mode_activated_at).to eq(activated_at)
  end

  it "refuses a mixed save as a whole with a plain message" do
    profile!
    [ { "tips.default" => "already_paid_out" }, { "year_end.kind_of_employer" => "S" }, { "client_portal.sensitive_documents_visible" => true } ].each do |other|
      expect { save(changes: access_changes.merge(other)) }
        .not_to change { [ ClientOperatingProfile.order(:id).map(&:attributes), AuditLog.count ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to start_with("Nothing was saved. Phone sign-in, former employee access and the year-end contact can start today only")
    end
  end

  it "keeps today's rule for every other setting and every other date" do
    profile!
    { "tips.default" => "already_paid_out", "year_end.kind_of_employer" => "S", "client_portal.sensitive_documents_visible" => true }.each do |key, value|
      expect { save(changes: { key => value }) }.not_to change(ClientOperatingProfile, :count)
      expect(response).to have_http_status(:unprocessable_entity), key
    end
    [ today - 1, today + 1 ].each do |date|
      expect { save(on: date) }.not_to change(ClientOperatingProfile, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end
    save(on: today + 4)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("saved", "effective_on")).to eq((today + 4).iso8601)
  end

  it "saves nothing if any other setting would resolve differently" do
    profile!
    original = ClientOperatingProfiles::ResolvedSettings.method(:values)
    allow(ClientOperatingProfiles::ResolvedSettings).to receive(:values) do |**args|
      original.call(**args).tap { |result| result["features"]["withholding.supplemental_method"] = "changed" if args[:profile]&.version == 2 }
    end
    expect { save }.not_to change { [ ClientOperatingProfile.order(:id).map(&:attributes), AuditLog.count ] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("error")).to include("would also change a pay setting, so nothing was saved")
  end

  it "rejects a value that isn't allowed" do
    profile!
    [ { "employee_portal.former_access_years" => 40 }, { "employee_portal.phone_sign_in" => "yes" } ].each do |changes|
      expect { save(changes: changes) }.not_to change { [ ClientOperatingProfile.order(:id).map(&:attributes), AuditLog.count ] }
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  context "as an accountant" do
    let(:role) { "accountant" }

    it "keeps each setting's own permission" do
      profile!
      %w[employee_portal.phone_sign_in employee_portal.former_access_years].each do |key|
        expect { save(changes: access_changes.slice(key)) }.not_to change(ClientOperatingProfile, :count)
        expect(response).to have_http_status(:forbidden)
      end
      save(changes: access_changes.slice("year_end.contact.name"))
      expect(response).to have_http_status(:ok), response.body
    end
  end
end
