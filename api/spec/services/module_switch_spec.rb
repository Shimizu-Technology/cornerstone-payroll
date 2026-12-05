# frozen_string_literal: true

require "rails_helper"

RSpec.describe ModuleSwitch do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:key) { "hr.checklists" }

  def turn_on(key: self.key, expected_id: nil, **)
    described_class.turn_on!(company, key, actor: actor, expected_id: expected_id, **)
  end

  def turn_off(activation, reason: "Pause rollout")
    described_class.turn_off!(company, activation.key, actor: actor, expected_id: activation.id, reason: reason)
  end

  it "tracks distinct same-Guam-day activation windows and rejects jobs pinned to A after B opens" do
    before_a = Time.utc(2026, 12, 1, 17)
    a_start = before_a + 1.hour
    a_stop = a_start + 1.hour
    gap = a_stop + 1.hour
    b_start = gap + 1.hour
    a = travel_to(a_start) { turn_on }
    inside_a = a_start + 30.minutes
    job_activation_id = described_class.with_open!(company, key, &:id)
    travel_to(a_stop) { turn_off(a) }
    expect { described_class.with_open!(company, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
    b = travel_to(b_start) { turn_on(expected_id: a.id, catch_up_from: "2026-12-02") }

    expect([ a_start, a_stop, b_start ].map { |time| PayrollBusinessClock.date_for(time) }.uniq).to eq([ Date.new(2026, 12, 2) ])
    expect(b.id).not_to eq(a.id)
    expect(b.catch_up_from).to eq(Date.new(2026, 12, 2))
    expect(a.reload).to have_attributes(turned_on_at: a_start, turned_off_at: a_stop, off_reason: "Pause rollout")
    times = [ before_a, inside_a, gap, b_start + 30.minutes ]
    expect(times.filter { |time| time >= a.turned_on_at && time < a.turned_off_at }).to eq([ inside_a ])
    expect(times.filter { |time| time >= b.turned_on_at }).to eq([ b_start + 30.minutes ])
    expect(described_class.with_open!(company, key) { |open| :write if open.id == job_activation_id }).to be_nil
    expect(CompanyModuleSwitch.where(company: company).count).to eq(2)
  end

  it "lets existing operations proceed with the switch off and propagates block results when on" do
    saved = []
    CompanyModuleSwitch.transaction do
      saved << :legacy_write
      expect(described_class.with_open_or_skip(company, key) { saved << :extra }).to be_nil
    end
    expect(saved).to eq([ :legacy_write ])
    activation = turn_on
    expect(described_class.with_open_or_skip(company, key, &:id)).to eq(activation.id)
  end

  it "closes children together with the parent and retains independently gated modules" do
    parent = turn_on
    child = turn_on(key: "hr.checklists.client_view", checks: { "staff_script" => "Passed rehearsal" })
    independent = turn_on(key: "hr.w4_summary")
    expect { turn_off(parent) }.to change(AuditLog.where(action: "module_switch#turned_off"), :count).by(2)
    expect(child.reload).to have_attributes(turned_off_at: parent.reload.turned_off_at, turned_off_by_id: actor.id,
      off_reason: "Parent hr.checklists turned off: Pause rollout")
    expect(independent.reload).to be_open
    expect(child.checks).to eq([ { "key" => "staff_script", "label" => "Staff checklist walkthrough passed for this client",
      "result" => "Passed rehearsal" } ])
    turn_on(expected_id: parent.id)
    expect(described_class.on?(company, child.key)).to be(false)
  end

  it "rejects missing checks and opening a child without its parent" do
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /Turn on Staff checklists first/)
    turn_on
    expect { turn_on(key: "hr.checklists.client_view") }.to raise_error(described_class::Invalid, /each readiness check/)
    expect { turn_on(key: "hr.pto_handoff") }.to raise_error(described_class::Invalid, /payroll PTO/)
  end

  it "verifies a real active credential type on the server before turning on hr.credentials" do
    turn_on

    # Zero credential types: refused even if caller supplies a typed attestation.
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)
    expect { turn_on(key: "hr.credentials", checks: { "credential_type" => "Typed bypass" }) }
      .to raise_error(described_class::Invalid, /active credential type/)

    # Another company's active credential type does not satisfy this company's readiness check.
    other_company = create(:company)
    other_actor = create(:user, company: other_company, role: "org_admin")
    EmployeeCredentials::Manager.create_type!(
      company: other_company, actor: other_actor, attrs: { name: "Foreign Health Cert" }
    )
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)

    # Archived-only credential types do not satisfy the check.
    archived = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "Old Permit" }
    )
    EmployeeCredentials::Manager.update_type!(
      credential_type: archived, actor: actor, attrs: { status: "archived" }
    )
    expect { turn_on(key: "hr.credentials") }.to raise_error(described_class::Invalid, /active credential type/)

    # Creating an active credential type while off creates no tasks or notifications and unlocks turn-on.
    active = EmployeeCredentials::Manager.create_type!(
      company: company, actor: actor, attrs: { name: "DPHSS Health Certificate" }
    )
    expect(EmployeeHrTask.where(company: company)).to be_empty
    expect(PortalNotificationEvent.where(company: company)).to be_empty

    activation = turn_on(key: "hr.credentials")
    expect(activation).to be_open
    expect(activation.checks).to contain_exactly(include(
      "key" => "credential_type",
      "label" => "At least one active credential type defined",
      "result" => "1 active type: DPHSS Health Certificate",
      "credential_type_ids" => [ active.id ]
    ))
  end

  it "refuses edits and deletion of activation history at the database boundary" do
    activation = turn_on
    expect do
      CompanyModuleSwitch.transaction(requires_new: true) { activation.update_columns(checks: [ "changed" ]) }
    end.to raise_error(ActiveRecord::StatementInvalid, /closed once/)
    turn_off(activation.reload)
    expect do
      CompanyModuleSwitch.transaction(requires_new: true) { activation.delete }
    end.to raise_error(ActiveRecord::StatementInvalid, /must be retained/)
  end

  it "keeps practice copies off even if a row was copied into one" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: company, migration_rehearsal_status: "ready")
    create(:user, company: practice, role: "org_admin").tap do |practice_actor|
      CompanyModuleSwitch.create!(company: practice, key: key, turned_on_at: Time.current, turned_on_by: practice_actor)
    end
    expect(described_class.on?(practice, key)).to be(false)
    expect(described_class.with_open_or_skip(practice, key) { raise "unexpected write" }).to be_nil
    expect { described_class.with_open!(practice, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
  end

  describe "Digital W-4 second-factor step-up" do
    let(:checks) { { "staff_script" => "Walkthrough passed" } }
    let(:now) { Time.zone.parse("2026-12-02 01:00:00 UTC") }

    # The owner can administer the other and demo companies below.
    let(:actor) { create(:user, company: company, role: "super_admin") }

    def claims(fva:, enrolled: true, iat: now.to_i)
      { "sub" => "user_admin", "iat" => iat, "fva" => fva, "two_factor_enabled" => enrolled }
    end

    def turn_on_digital(target: company, session_claims: nil, **options)
      described_class.turn_on!(target, "hr.w4_digital", actor: actor, expected_id: nil,
        checks: checks, session_claims: session_claims, **options)
    end

    around { |example| travel_to(now) { example.run } }

    def with_require_mfa(value)
      saved = ENV.fetch("REQUIRE_MFA", nil)
      ENV["REQUIRE_MFA"] = value
      yield
    ensure
      ENV["REQUIRE_MFA"] = saved
    end

    before { described_class.turn_on!(company, "hr.w4_summary", actor: actor, expected_id: nil) }

    it "refuses missing, first-factor-only, stale, unenrolled and impersonated claims without writing anything" do
      refused = {
        "missing" => nil,
        "not a hash" => "token",
        "first factor only" => claims(fva: [ 0, -1 ]),
        "stale second factor" => claims(fva: [ 0, 10 ]),
        "second factor aged by the token" => claims(fva: [ 0, 5 ], iat: (now - 5.minutes).to_i),
        "not enrolled" => claims(fva: [ 0, 0 ], enrolled: false),
        "Clerk impersonation" => claims(fva: [ 0, 0 ]).merge("act" => { "sub" => "user_support" })
      }

      %w[false true].each do |require_mfa|
        with_require_mfa(require_mfa) do
          refused.each do |label, session_claims|
            expect { turn_on_digital(session_claims: session_claims) }
              .to raise_error(described_class::StepUpRequired, /second sign-in step/), "#{label} (REQUIRE_MFA=#{require_mfa})"
          end
        end
      end
      expect(CompanyModuleSwitch.where(company: company, key: "hr.w4_digital")).to be_empty
      expect(AuditLog.where(action: "module_switch#turned_on", record_type: "CompanyModuleSwitch").count).to eq(1)
    end

    it "turns on with a second factor verified in the last 10 minutes, even while REQUIRE_MFA is off" do
      activation = with_require_mfa("false") { turn_on_digital(session_claims: claims(fva: [ 30, 9 ])) }

      expect(activation).to have_attributes(key: "hr.w4_digital", turned_on_by: actor)
      expect(activation.checks).to eq([
        { "key" => "staff_script", "label" => "Staff paper W-4 and exempt walkthrough passed for this client",
          "result" => "Walkthrough passed" }
      ])
      expect(described_class.on?(company, "hr.w4_digital")).to be(true)
    end

    it "checks the parent and readiness results before asking for a second factor" do
      other = create(:company, organization: company.organization)
      expect { turn_on_digital(target: other) }.to raise_error(described_class::Invalid, "Turn on Paper W-4 summary first")
      expect { turn_on_digital(checks: {}) }.to raise_error(described_class::Invalid, /readiness check/)
    end

    it "leaves every other key's turn-on unchanged without session claims" do
      (described_class::KEYS - described_class::SECOND_FACTOR_KEYS - described_class::DEMO_ONLY_KEYS - %w[hr.w4_summary hr.pto_handoff hr.credentials
        payroll.remittance_estimates payroll.remittance_tax_dates payroll.remittance_queue]).each do |module_key|
        checks = described_class::CHECKS.fetch(module_key, {}).transform_values { "Verified fixture" }
        expect(described_class.turn_on!(company, module_key, actor: actor, expected_id: nil, checks: checks)).to be_persisted
      end
      expect(described_class::SECOND_FACTOR_KEYS).to eq(%w[hr.w4_digital hr.w4_assisted_signing hr.w9_digital hr.signed_form_uploads])
    end

    it "keeps timekeeping.phone_clock demo-only in Phase 1 even if a stray activation row exists on a real company" do
      expect do
        described_class.turn_on!(company, "timekeeping.phone_clock", actor: actor, expected_id: nil)
      end.to raise_error(described_class::Invalid, described_class::DEMO_ONLY_KEY_BLOCKER)

      # Even a stray persisted row in a real company stays switched off.
      CompanyModuleSwitch.create!(company: company, key: "timekeeping.phone_clock", turned_on_at: Time.current, turned_on_by: actor)
      expect(described_class.on?(company, "timekeeping.phone_clock")).to be(false)
      expect(described_class.enabled_company_ids([ company ], "timekeeping.phone_clock")).to be_empty
      expect(described_class.with_open_or_skip(company, "timekeeping.phone_clock") { raise "unexpected write" }).to be_nil
      expect { described_class.with_open!(company, "timekeeping.phone_clock") { raise "unexpected write" } }
        .to raise_error(described_class::Off)

      demo = create_live_demo_company(organization: company.organization)
      activation = described_class.turn_on!(demo, "timekeeping.phone_clock", actor: actor, expected_id: nil)
      expect(activation).to be_open
      expect(described_class.on?(demo, "timekeeping.phone_clock")).to be(true)
      expect(described_class.enabled_company_ids([ company, demo ], "timekeeping.phone_clock")).to eq([ demo.id ])
    end

    it "closes with its paper W-4 summary parent" do
      activation = turn_on_digital(session_claims: claims(fva: [ 0, 0 ]))
      parent = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.w4_summary")

      turn_off(parent)

      expect(activation.reload.off_reason).to eq("Parent hr.w4_summary turned off: Pause rollout")
    end

    it "holds the demo company to the same rule" do
      %i[create_live_demo_company create_demo_company].each do |factory|
        demo = public_send(factory, organization: company.organization)
        described_class.turn_on!(demo, "hr.w4_summary", actor: actor, expected_id: nil)

        expect { turn_on_digital(target: demo, session_claims: claims(fva: [ 0, -1 ])) }
          .to raise_error(described_class::StepUpRequired)
        expect(turn_on_digital(target: demo, session_claims: claims(fva: [ 0, 0 ]))).to be_persisted
      end
    end

    it "requires a fresh second factor and walkthrough checks for hr.signed_form_uploads without needing a parent switch" do
      other = create(:company, organization: company.organization)
      upload_checks = {
        "upload_walkthrough" => "Upload walkthrough passed",
        "r2_private_bucket" => "Verified private bucket with no r2.dev or custom domain",
        "r2_no_overwrite_412" => "Verified second PUT returns 412 on staging R2"
      }

      expect do
        described_class.turn_on!(other, "hr.signed_form_uploads", actor: actor, expected_id: nil,
          checks: upload_checks, session_claims: claims(fva: [ 0, -1 ]))
      end.to raise_error(described_class::StepUpRequired, /second sign-in step/)

      expect do
        described_class.turn_on!(other, "hr.signed_form_uploads", actor: actor, expected_id: nil,
          checks: { "upload_walkthrough" => "Only one check" }, session_claims: claims(fva: [ 0, 0 ]))
      end.to raise_error(described_class::Invalid, /readiness check/)

      activation = described_class.turn_on!(other, "hr.signed_form_uploads", actor: actor, expected_id: nil,
        checks: upload_checks, session_claims: claims(fva: [ 15, 2 ]))
      expect(activation).to have_attributes(key: "hr.signed_form_uploads", turned_on_by: actor)
      expect(activation.checks).to eq([
        {
          "key" => "upload_walkthrough",
          "label" => "Signed paper form upload, download, private-bucket and role-restriction walkthrough passed for this client",
          "result" => "Upload walkthrough passed"
        },
        {
          "key" => "r2_private_bucket",
          "label" => "Production bucket has no r2.dev or custom-domain public access",
          "result" => "Verified private bucket with no r2.dev or custom domain"
        },
        {
          "key" => "r2_no_overwrite_412",
          "label" => "A second PUT to the same key on staging R2 returns 412",
          "result" => "Verified second PUT returns 412 on staging R2"
        }
      ])
      expect(described_class.on?(other, "hr.signed_form_uploads")).to be(true)
    end
  end
end
