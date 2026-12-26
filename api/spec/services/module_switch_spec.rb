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

  it "keeps Final pay rehearsal under cutoff notices, like clock rules, so Phone clock closes it too" do
    expect(described_class::PARENTS.values_at("timekeeping.final_pay_rehearsal", "timekeeping.clock_rules", "timekeeping.cutoff_controls"))
      .to eq(%w[timekeeping.cutoff_controls timekeeping.cutoff_controls timekeeping.phone_clock])
    expect(described_class.family_root_key("timekeeping.final_pay_rehearsal")).to eq("timekeeping.phone_clock")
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

  describe "payroll.filing_corrections_and_notices Phase 1 switch" do
    let(:phase1_key) { ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY }

    it "is default OFF for live companies, has no parent or second-factor requirement, and stays blocked on practice copies" do
      expect(described_class::KEYS).to include(phase1_key)
      expect(described_class::LABELS.fetch(phase1_key)).to eq("Corrected filings, notices & commit receipts")
      expect(described_class::PARENTS).not_to have_key(phase1_key)
      expect(described_class::SECOND_FACTOR_KEYS).not_to include(phase1_key)
      expect(described_class.on?(company, phase1_key)).to be(false)

      activation = turn_on(key: phase1_key)
      expect(activation).to be_open
      expect(described_class.on?(company, phase1_key)).to be(true)

      turn_off(activation, reason: "Pause Phase 1")
      expect(described_class.on?(company, phase1_key)).to be(false)

      practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      practice_actor = create(:user, company: practice, organization: company.organization, role: "org_admin")
      expect { described_class.turn_on!(practice, phase1_key, actor: practice_actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, /practice copies/)
      expect(described_class.on?(practice, phase1_key)).to be(false)
    end

    it "refuses legacy-shape demos on turn_on! (including stale objects) while allowing new-shape demos and turn_off!" do
      legacy_demo = create(:company,
        organization: company.organization,
        name: "Legacy Shape Demo Co",
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "demo",
        migration_rehearsal_status: "ready",
        demo: false,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "legacy-shape-demo" })
      new_shape_demo = create(:company,
        organization: company.organization,
        name: "New Shape Demo Co",
        payroll_environment: "live",
        demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "new-shape-demo" })

      expect { described_class.turn_on!(legacy_demo, phase1_key, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Forbidden, /new-shape demo company/)

      stale_legacy = Company.find(legacy_demo.id)
      stale_legacy.demo = true
      stale_legacy.payroll_environment = "live"
      expect { described_class.turn_on!(stale_legacy, phase1_key, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Forbidden, /new-shape demo company/)
      expect(described_class.on?(legacy_demo, phase1_key)).to be(false)

      # Existing already-open activation on a legacy-shape demo can still be turned off cleanly.
      existing = CompanyModuleSwitch.create!(company: legacy_demo, key: phase1_key, turned_on_at: Time.current, turned_on_by: actor)
      closed = described_class.turn_off!(legacy_demo, phase1_key, actor: actor, expected_id: existing.id, reason: "Close legacy row")
      expect(closed).not_to be_open
      expect(described_class.on?(legacy_demo, phase1_key)).to be(false)

      # New-shape demo still works via turn_on!.
      demo_activation = described_class.turn_on!(new_shape_demo, phase1_key, actor: actor, expected_id: nil)
      expect(demo_activation).to be_open
      expect(described_class.on?(new_shape_demo, phase1_key)).to be(true)
    end
  end

  describe "payroll.firm_ops Phase 2 switch" do
    let(:firm_ops_key) { ModuleSwitch::FIRM_OPS_KEY }

    it "is default OFF, toggles on live and new-shape demo companies, and is rejected on practice copies and legacy demos" do
      expect(described_class::KEYS).to include(firm_ops_key)
      expect(described_class::LABELS.fetch(firm_ops_key)).to eq("Run deadlines & cycle reminders")
      expect(described_class::PARENTS).not_to have_key(firm_ops_key)
      expect(described_class::SECOND_FACTOR_KEYS).not_to include(firm_ops_key)
      expect(described_class.on?(company, firm_ops_key)).to be(false)

      activation = turn_on(key: firm_ops_key)
      expect(described_class.on?(company, firm_ops_key)).to be(true)
      turn_off(activation, reason: "Pause firm deadlines")
      expect(described_class.on?(company, firm_ops_key)).to be(false)

      new_shape_demo = create(:company, organization: company.organization, name: "New Shape Demo Co", payroll_environment: "live",
        demo: true, test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "new-shape-demo" })
      # A fresh actor: accessible company ids are memoized per user object.
      demo_actor = User.find(actor.id)
      demo_activation = described_class.turn_on_for_demo!(new_shape_demo, firm_ops_key, actor: demo_actor, expected_id: nil)
      expect(demo_activation).to be_open
      expect(described_class.on?(new_shape_demo, firm_ops_key)).to be(true)

      legacy_demo = create(:company, organization: company.organization, name: "Legacy Shape Demo Co",
        payroll_environment: "migration_rehearsal", test_workspace_purpose: "demo", migration_rehearsal_status: "ready", demo: false,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "legacy-shape-demo" })
      expect { described_class.turn_on!(legacy_demo, firm_ops_key, actor: User.find(actor.id), expected_id: nil) }
        .to raise_error(described_class::Forbidden, /new-shape demo company/)

      practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      practice_actor = create(:user, company: practice, organization: company.organization, role: "org_admin")
      expect { described_class.turn_on!(practice, firm_ops_key, actor: practice_actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, /practice copies/)
      expect(described_class.on?(practice, firm_ops_key)).to be(false)
    end

    it "leaves the organization Firm Operations switch and entitlement module untouched" do
      expect(OrganizationModuleSwitch::FIRM_OPS_KEY).to eq("org.firm_ops.enabled")
      expect(PlatformEntitlements::FirmOperations::MODULE_KEY).to eq("org.firm_ops")
      # payroll.firm_ops joins the payroll lifecycle lock chain for fulfillment step generation,
      # and payroll.loan_deduction_schedules for scheduled loan commits and voids
      # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §8), and payroll.certified_payroll for the certified
      # money gate (docs/certified-payroll/CALCULATION_DESIGN.md D5).
      expect(described_class::PAYROLL_LIFECYCLE_LOCK_KEYS).to eq([ described_class::CERTIFIED_PAYROLL_KEY,
        described_class::FILING_CORRECTIONS_AND_NOTICES_KEY, firm_ops_key, described_class::LOAN_DEDUCTION_SCHEDULES_KEY ].sort)
    end
  end

  describe ".with_open_locks" do
    it "acquires Organization FOR KEY SHARE -> Company FOR UPDATE -> sorted open CompanyModuleSwitch FOR SHARE" do
      w4 = turn_on(key: "hr.w4_summary")
      checklists = turn_on(key: "hr.checklists")
      phase1 = turn_on(key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)

      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        queries << sql
      end

      yielded = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.with_open_locks(
          company,
          [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, "hr.w4_summary", "hr.checklists", "hr.w4_summary" ]
        ) { |result| result }
      end

      expect(yielded[:company].id).to eq(company.id)
      expect(yielded[:activations]).to eq(
        "hr.checklists" => checklists,
        "hr.w4_summary" => w4,
        ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY => phase1
      )

      org_idx = queries.index { |sql| sql.include?('"organizations"') && sql.include?("FOR KEY SHARE") }
      company_idx = queries.index { |sql| sql.include?('"companies"') && sql.include?("FOR UPDATE") }
      switch_idx = queries.index { |sql| sql.include?('"company_module_switches"') && sql.include?("FOR SHARE") }
      expect(org_idx).not_to be_nil
      expect(company_idx).not_to be_nil
      expect(switch_idx).not_to be_nil
      expect(org_idx).to be < company_idx
      expect(company_idx).to be < switch_idx
      expect(queries[switch_idx]).to include('ORDER BY "company_module_switches"."key" ASC, "company_module_switches"."id" ASC')
    end

    it "supports company_lock: 'FOR NO KEY UPDATE' and rejects weak company lock modes" do
      turn_on(key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)

      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        queries << sql
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.with_open_locks(
          company,
          [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ],
          company_lock: "FOR NO KEY UPDATE"
        ) { |result| result }
      end

      org_idx = queries.index { |sql| sql.include?('"organizations"') && sql.include?("FOR KEY SHARE") }
      company_idx = queries.index { |sql| sql.include?('"companies"') && sql.include?("FOR NO KEY UPDATE") }
      switch_idx = queries.index { |sql| sql.include?('"company_module_switches"') && sql.include?("FOR SHARE") }
      expect(org_idx).not_to be_nil
      expect(company_idx).not_to be_nil
      expect(switch_idx).not_to be_nil
      expect(org_idx).to be < company_idx
      expect(company_idx).to be < switch_idx

      expect do
        described_class.with_open_locks(company, [], company_lock: "FOR KEY SHARE") { nil }
      end.to raise_error(described_class::Invalid, /Unsupported company lock mode/)
    end

    it "supports organization_lock: 'FOR SHARE', rejects unsupported modes, and enforces nested upgrade safety" do
      turn_on(key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)

      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        queries << sql
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.with_open_locks(
          company,
          [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ],
          organization_lock: "FOR SHARE"
        ) do
          expect(OrganizationLock.held_mode(company.organization_id)).to eq("FOR SHARE")
          # Nested equal/weaker request succeeds without issuing another organization lock query.
          described_class.with_open_locks(
            company,
            [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ],
            organization_lock: "FOR SHARE"
          ) { :nested_equal }
          described_class.with_open_locks(
            company,
            [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ],
            organization_lock: "FOR KEY SHARE"
          ) { :nested_weaker }
        end
      end

      org_locks = queries.select { |sql| sql.include?('"organizations"') && sql.include?("FOR ") }
      expect(org_locks.size).to eq(1)
      expect(org_locks.first).to include("FOR SHARE")
      expect(OrganizationLock.held_mode(company.organization_id)).to be_nil

      # Nested weaker-to-stronger upgrade fails fast with OrganizationLock::NestedUpgradeError.
      expect do
        described_class.with_open_locks(company, [], organization_lock: "FOR KEY SHARE") do
          described_class.with_open_locks(company, [], organization_lock: "FOR SHARE") { :never }
        end
      end.to raise_error(OrganizationLock::NestedUpgradeError, /FOR KEY SHARE to FOR SHARE/)

      expect do
        described_class.with_open_locks(company, [], organization_lock: "INVALID") { nil }
      end.to raise_error(described_class::Invalid, /Unsupported organization lock mode/)
    end

    it "acquires Organization FOR SHARE -> Company FOR KEY SHARE before the module-switch advisory lock during transitions" do
      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        sql = payload[:sql].to_s
        next if payload[:name] == "SCHEMA" || sql.start_with?("BEGIN", "COMMIT", "SAVEPOINT", "RELEASE")

        queries << sql
      end

      activation = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        turn_on(key: "hr.checklists")
      end

      org_idx = queries.index { |sql| sql.include?('"organizations"') && sql.include?("FOR SHARE") }
      company_idx = queries.index { |sql| sql.include?('"companies"') && sql.include?("FOR KEY SHARE") }
      advisory_idx = queries.index { |sql| sql.include?("pg_advisory_xact_lock") }
      switch_idx = queries.index { |sql| sql.include?('"company_module_switches"') && sql.include?("FOR UPDATE") }

      expect(org_idx).not_to be_nil
      expect(company_idx).not_to be_nil
      expect(advisory_idx).not_to be_nil
      expect(switch_idx).not_to be_nil
      expect(org_idx).to be < company_idx
      expect(company_idx).to be < advisory_idx
      expect(advisory_idx).to be < switch_idx

      queries.clear
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        turn_off(activation)
      end

      off_org_idx = queries.index { |sql| sql.include?('"organizations"') && sql.include?("FOR SHARE") }
      off_company_idx = queries.index { |sql| sql.include?('"companies"') && sql.include?("FOR KEY SHARE") }
      off_advisory_idx = queries.index { |sql| sql.include?("pg_advisory_xact_lock") }
      expect(off_org_idx).not_to be_nil
      expect(off_company_idx).not_to be_nil
      expect(off_advisory_idx).not_to be_nil
      expect(off_org_idx).to be < off_company_idx
      expect(off_company_idx).to be < off_advisory_idx
    end

    it "raises OrganizationChanged during transition if the company moved organizations before locking" do
      other_org = create(:organization)
      stale_company = Company.find(company.id)
      stale_company.organization_id = other_org.id

      expect do
        described_class.turn_on!(stale_company, "hr.checklists", actor: actor, expected_id: nil)
      end.to raise_error(described_class::OrganizationChanged, /organization changed/)
    end

    it "skips the organization lock when lock_organization: false and yields empty activations on practice copies or OFF switches" do
      company # materialize company before capturing SQL
      queries = []
      callback = ->(_n, _s, _f, _id, payload) { queries << payload[:sql].to_s }

      result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        described_class.with_open_locks(company, [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ], lock_organization: false) { |r| r }
      end
      expect(result[:activations]).to eq({})
      expect(queries.none? { |sql| sql.include?('"organizations"') }).to be(true)

      practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
      CompanyModuleSwitch.create!(company: practice, key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY,
        turned_on_at: Time.current, turned_on_by: actor)
      practice_result = described_class.with_open_locks(practice, [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ]) { |r| r }
      expect(practice_result[:company].id).to eq(practice.id)
      expect(practice_result[:activations]).to eq({})
    end

    it "rejects unknown module keys" do
      expect { described_class.with_open_locks(company, [ "payroll.nonexistent" ]) { } }
        .to raise_error(described_class::Invalid, /Unknown module key/)
    end

    it "requires organization_id when lock_organization is true and fails closed immediately on organization mismatch" do
      orgless = Company.new(id: company.id, organization_id: nil)
      expect { described_class.with_open_locks(orgless, []) { :never } }
        .to raise_error(ArgumentError, /organization_id is required/)

      other_org = create(:organization)
      [ false, true ].each do |requires_new|
        stale_company = Company.find(company.id)
        stale_company.organization_id = other_org.id
        block_ran = false

        expect do
          described_class.with_open_locks(stale_company, [ ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY ], requires_new: requires_new) do
            block_ran = true
          end
        end.to raise_error(described_class::OrganizationChanged, /organization changed/)

        expect(block_ran).to be(false)
      end
    end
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
        payroll.remittance_estimates payroll.remittance_tax_dates payroll.remittance_queue
        payroll.loan_deduction_schedules timekeeping.cutoff_controls timekeeping.clock_rules
        timekeeping.final_pay_rehearsal]).each do |module_key|
        checks = described_class::CHECKS.fetch(module_key, {}).transform_values { "Verified fixture" }
        expect(described_class.turn_on!(company, module_key, actor: actor, expected_id: nil, checks: checks)).to be_persisted
      end
      expect(described_class::SECOND_FACTOR_KEYS).to eq(
        %w[hr.w4_digital hr.w4_assisted_signing hr.w9_digital hr.signed_form_uploads hr.form_requests payroll.certified_payroll timekeeping.phone_clock]
      )
    end

    it "asks for the second factor before turning on timekeeping.phone_clock" do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, note: "Client approved",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      phone_clock_checks = described_class::CHECKS.fetch("timekeeping.phone_clock").transform_values { "Verified fixture" }

      expect do
        described_class.turn_on!(company, "timekeeping.phone_clock", actor: actor, expected_id: nil, checks: phone_clock_checks)
      end.to raise_error(described_class::StepUpRequired, /Phone clock/)
      expect(CompanyModuleSwitch.where(company: company, key: "timekeeping.phone_clock")).to be_empty

      activation = described_class.turn_on!(company, "timekeeping.phone_clock", actor: actor, expected_id: nil,
        checks: phone_clock_checks, session_claims: claims(fva: [ 30, 0 ]))
      expect(activation).to be_open
      expect(described_class.on?(company, "timekeeping.phone_clock")).to be(true)
    end

    it "keeps a pre-GA Phone clock row on a real company inert, while a demo company's row still counts" do
      # A stray open row without go-live readiness results (written before general availability).
      CompanyModuleSwitch.create!(company: company, key: "timekeeping.phone_clock", turned_on_at: Time.current, turned_on_by: actor)
      expect(described_class.on?(company, "timekeeping.phone_clock")).to be(false)
      expect(described_class.enabled_company_ids([ company ], "timekeeping.phone_clock")).to be_empty
      expect(described_class.with_open_or_skip(company, "timekeeping.phone_clock") { raise "unexpected write" }).to be_nil
      expect { described_class.with_open!(company, "timekeeping.phone_clock") { raise "unexpected write" } }
        .to raise_error(described_class::Off)

      demo = create_live_demo_company(organization: company.organization)
      CompanyModuleSwitch.create!(company: demo, key: "timekeeping.phone_clock", turned_on_at: Time.current, turned_on_by: actor)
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

  describe ".with_open_locks organization verification" do
    it "raises ArgumentError when lock_organization is true and company.organization_id is blank" do
      unassigned = Company.new(id: company.id, organization_id: nil)

      expect do
        described_class.with_open_locks(unassigned, [ key ], lock_organization: true) { :never }
      end.to raise_error(ArgumentError, /organization_id is required/)
    end

    it "raises ModuleSwitch::OrganizationChanged (< ModuleSwitch::Error) when organization_id mismatches inside an already-open transaction" do
      other_org = create(:organization)
      stale_company = Company.find(company.id)
      stale_company.organization_id = other_org.id

      expect(described_class::OrganizationChanged < described_class::Error).to be(true)
      expect do
        described_class.with_open_locks(stale_company, [ key ], lock_organization: true) { :never }
      end.to raise_error(described_class::OrganizationChanged, /organization changed/)
    end

    it "raises ModuleSwitch::OrganizationChanged when expected_organization_id mismatches even when lock_organization is false" do
      other_org = create(:organization)
      fresh_company = Company.find(company.id)
      block_ran = false

      expect do
        described_class.with_open_locks(fresh_company, [ key ], lock_organization: false, expected_organization_id: other_org.id) do
          block_ran = true
        end
      end.to raise_error(described_class::OrganizationChanged, /organization changed/)
      expect(block_ran).to be(false)

      stale_company = Company.find(company.id)
      stale_company.organization_id = other_org.id
      expect do
        described_class.with_open_locks(stale_company, [ key ], lock_organization: false) do
          block_ran = true
        end
      end.to raise_error(described_class::OrganizationChanged, /organization changed/)
      expect(block_ran).to be(false)
    end
  end

  # p1.08 B5 (defaults-policy-research-memo 5.2): a real company needs the
  # client's recorded wording approval before the kiosk or phone clock is
  # turned on. Demo companies don't. The rest of the Phone clock go-live gates
  # are in module_switch_phone_clock_ga_spec.rb.
  describe "kiosk wording approval before switch-on" do
    let(:phone_clock) { Timekeeping::PhoneClock::SWITCH_KEY }
    let(:phone_clock_checks) { described_class::CHECKS.fetch(phone_clock).transform_values { "Verified fixture" } }
    let(:session_claims) { { "sub" => "user_admin", "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

    def approve!(target)
      Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: actor, note: "Dafne confirmed",
        expected_version: Timekeeping::PolicySettings.for(target).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
    end

    def turn_on_phone_clock(target = company)
      described_class.turn_on!(target, phone_clock, actor: actor, expected_id: nil, checks: phone_clock_checks,
        session_claims: session_claims)
    end

    it "lets a demo company turn on the phone clock without an approval" do
      demo = create_live_demo_company(organization: company.organization)
      expect(Timekeeping::PolicySettings.for(demo).kiosk_wording_approved?).to be(false)
      expect(turn_on_phone_clock(demo)).to be_open
    end

    it "refuses a real company without a recorded approval, then turns on once it is recorded" do
      expect { turn_on_phone_clock }
        .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty

      approve!(company)
      expect(turn_on_phone_clock).to be_open
    end

    it "refuses once the wording revision changes after the approval, until the new revision is approved" do
      approve!(company)
      stub_const("Timekeeping::PolicySettings::KIOSK_WORDING_REVISION", "a-later-revision")
      expect { turn_on_phone_clock }
        .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: phone_clock)).to be_empty

      approve!(company)
      expect(turn_on_phone_clock).to be_open
    end

    it "refuses again after the approval is withdrawn" do
      approve!(company)
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: actor, approved: false,
        expected_version: Timekeeping::PolicySettings.for(company).version)
      expect { turn_on_phone_clock }
        .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
    end

    it "reads the approval under a share lock so a withdrawal in flight can't race the switch-on" do
      approve!(company)
      locks = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        locks << payload[:sql] if payload[:sql].include?("timekeeping_policy_settings") && payload[:sql].include?("FOR SHARE")
      end
      begin
        turn_on_phone_clock
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end
      expect(locks).not_to be_empty
    end

    it "doesn't ask other modules for it" do
      expect(described_class.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)).to be_open
    end
  end
end
