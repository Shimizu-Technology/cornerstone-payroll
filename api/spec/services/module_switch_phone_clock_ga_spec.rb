# frozen_string_literal: true

require "rails_helper"

# docs/TIMEKEEPING_PHONE_CLOCK_GA.md: timekeeping.phone_clock is generally
# available (off by default for every company) and a real company turns it on
# only once every go-live gate holds. The still-dark Phase 3 and native pay
# apply features stay demo-only.
RSpec.describe ModuleSwitch, "Phone clock go-live gates" do
  include ActiveSupport::Testing::TimeHelpers
  include PeriodOwnershipFenceHelpers

  let(:key) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  # Cornerstone Tax's practice company shape: a live company, no external time source.
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:now) { Time.zone.parse("2026-12-14 01:00:00 UTC") }
  let(:readiness) { described_class::CHECKS.fetch(key).transform_values { |label| "Confirmed: #{label}" } }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

  around { |example| travel_to(now) { example.run } }

  def approve_wording!(target = company, by: actor)
    Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: by, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(target).version,
      expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
  end

  def turn_on(target = company, user: actor, checks: readiness, session_claims: claims)
    described_class.turn_on!(target, key, actor: user, expected_id: nil, checks: checks, session_claims: session_claims)
  end

  # AIRE's shape: a live company connected to aire-services.
  def connect_aire!(target = company)
    create(:time_tracking_source, company: target, source_type: "aire_services", name: "AIRE")
  end

  describe "registration" do
    it "leaves the demo-only list, joins the second-factor list and names two readiness checks" do
      expect(described_class::DEMO_ONLY_KEYS).to eq([ described_class::CERTIFIED_PAYROLL_KEY, described_class::CERTIFIED_PAYROLL_PORTAL_EXPORTS_KEY,
        described_class::ACCOUNTING_ENTRIES_KEY ])
      expect(described_class::SECOND_FACTOR_KEYS).to include(key)
      expect(described_class::CHECKS.fetch(key).keys).to eq(%w[workweek_and_breaks walkthrough])
      expect(described_class::LABELS.fetch(key)).to eq("Phone clock")
    end

    it "keeps certified payroll demo-only and lets cutoff notices wait for Phone clock on a real company" do
      dark_key = described_class::CERTIFIED_PAYROLL_KEY
      expect(described_class.demo_only_key?(dark_key)).to be(true)
      expect(described_class.key_allowed_for_company?(company, dark_key)).to be(false)
      expect { described_class.turn_on!(company, dark_key, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, described_class.demo_only_blocker(dark_key))

      cutoff = described_class::CUTOFF_CONTROLS_KEY
      expect(described_class.demo_only_key?(cutoff)).to be(false)
      expect(described_class.key_allowed_for_company?(company, cutoff)).to be(true)
      expect { described_class.turn_on!(company, cutoff, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, "Turn on Phone clock first")
      expect(described_class.key_allowed_for_company?(company, key)).to be(true)
    end
  end

  describe "off by default" do
    it "is off for a real company with nothing written" do
      expect(described_class.on?(company, key)).to be(false)
      expect(described_class.enabled_company_ids([ company ], key)).to be_empty
      expect { described_class.with_open!(company, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end
  end

  describe "turning it on for a real company" do
    it "refuses without the client's recorded wording approval" do
      expect { turn_on }.to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
      expect(described_class.on?(company, key)).to be(false)
    end

    it "refuses a company with an active AIRE connection, in plain English, before asking for a second factor" do
      approve_wording!
      connect_aire!

      expect(described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER).to eq(
        "Disconnect or deactivate the active external timekeeping source before turning on Phone clock so workers cannot clock in two systems."
      )
      expect(described_class.phone_clock_single_clock_blocker(company)).to eq(described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect { turn_on(session_claims: nil) }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
      expect(described_class.on?(company, key)).to be(false)
    end

    it "treats a custom or Cornerstone Tax external source the same as AIRE" do
      approve_wording!
      create(:time_tracking_source, company: company, source_type: "custom")
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
    end

    it "lets a company turn it on once its external source is disconnected" do
      approve_wording!
      source = connect_aire!
      expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)

      source.update!(active: false)
      expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
      # W-F PR 4: a deactivated AIRE source still holds Phone clock off until
      # converted history is kept apart from clock time (W-F PR 5).
      allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(false)
      expect { turn_on }.to raise_error(described_class::Invalid, Timekeeping::GoLiveGuard::AIRE_MESSAGE)
      allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(true)
      expect(turn_on).to be_open
    end

    it "only reads another company's source as that company's" do
      approve_wording!
      other = create(:company, organization: organization, payroll_environment: "live")
      connect_aire!(other)
      expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
      expect(turn_on).to be_open
    end

    context "with a period ownership fence (p3.16)" do
      it "still refuses while the fence row is not bound to the active source" do
        approve_wording!
        connect_aire!
        force_fence!(company, actor, state: "legacy_only", generation: 0, source: nil)

        expect(described_class.phone_clock_single_clock_blocker(company)).to eq(described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
        expect { turn_on }.to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
      end

      it "lets Phone clock on once the fence binds the active source, which keeps one writer per date" do
        approve_wording!
        source = connect_aire!
        force_fence!(company, actor, state: "activating_native", source: source)

        expect(described_class.phone_clock_single_clock_blocker(company)).to be_nil
        # W-F PR 4: AIRE's clock also waits for W-F PR 5.
        allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(false)
        expect { turn_on }.to raise_error(described_class::Invalid, Timekeeping::GoLiveGuard::AIRE_MESSAGE)
        allow(Timekeeping::GoLiveGuard).to receive(:converted_history_excluded?).and_return(true)
        expect(turn_on).to be_open
      end
    end

    it "needs a fresh second factor, never a first factor or an impersonation token" do
      approve_wording!
      refused = {
        "missing" => nil,
        "first factor only" => claims.merge("fva" => [ 0, -1 ]),
        "stale" => claims.merge("fva" => [ 0, 30 ]),
        "not enrolled" => claims.merge("two_factor_enabled" => false),
        "impersonated" => claims.merge("act" => { "sub" => "user_support" })
      }
      refused.each do |label, session_claims|
        expect { turn_on(session_claims: session_claims) }.to raise_error(described_class::StepUpRequired, /Phone clock/), label
      end
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end

    it "needs a result for each readiness check, before the second factor" do
      approve_wording!
      expect { turn_on(checks: {}, session_claims: nil) }.to raise_error(described_class::Invalid, /readiness check/)
      expect { turn_on(checks: { "walkthrough" => "Passed" }) }.to raise_error(described_class::Invalid, /readiness check/)
      expect { turn_on(checks: readiness.merge("walkthrough" => " ")) }.to raise_error(described_class::Invalid, /readiness result/)
    end

    it "turns on, records who verified what, and audits the change when every gate holds" do
      approve_wording!

      activation = turn_on
      expect(activation).to be_open
      expect(activation.checks.map { |check| check["key"] }).to eq(%w[workweek_and_breaks walkthrough])
      expect(described_class.on?(company, key)).to be(true)
      expect(described_class.enabled_company_ids([ company ], key)).to eq([ company.id ])
      expect(AuditLog.where(action: "module_switch#turned_on", record_id: activation.id, company_id: company.id)).to exist

      off = described_class.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pause for the weekend")
      expect(off.reload).not_to be_open
      expect(described_class.on?(company, key)).to be(false)
    end

    it "keeps the Phase 3 features dark with only Phone clock on, until cutoff notices are turned on" do
      approve_wording!
      turn_on

      expect(Timekeeping::Cutoff.controls_enabled?(company)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(company)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(company)).to be(false)
      expect(WorkerStatements.available?(company)).to be(false)
      expect(Timekeeping::RealCompanyRollout.opted_in?(company)).to be(false)

      cutoff = described_class.turn_on!(company, described_class::CUTOFF_CONTROLS_KEY, actor: actor, expected_id: nil)
      expect(cutoff).to be_persisted
      expect(Timekeeping::Cutoff.controls_enabled?(company)).to be(true)
      expect(Timekeeping::LeaveRequests.available?(company)).to be(true)
      expect(ExternalWorkforceHistory::Gate.enabled?(company)).to be(true)

      # Turning Phone clock off closes cutoff notices with it.
      phone = CompanyModuleSwitch.open.find_by!(company: company, key: key)
      described_class.turn_off!(company, key, actor: actor, expected_id: phone.id, reason: "Pause the rollout")
      expect(described_class.on?(company, described_class::CUTOFF_CONTROLS_KEY)).to be(false)
      expect(Timekeeping::Cutoff.controls_enabled?(company)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(company)).to be(false)
    end

    it "refuses cutoff notices for a real company that isn't active or isn't running live payroll" do
      approve_wording!
      turn_on
      company.update_columns(active: false)
      expect { described_class.turn_on!(company.reload, described_class::CUTOFF_CONTROLS_KEY, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Invalid, described_class::CUTOFF_CONTROLS_READINESS_BLOCKER)
      expect(CompanyModuleSwitch.where(company: company, key: described_class::CUTOFF_CONTROLS_KEY)).to be_empty
    end
  end

  describe "a Phone clock row that predates general availability" do
    def stray_row!(target = company, checks: [])
      CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: 1.day.ago, turned_on_by: actor, checks: checks)
    end

    it "stays inert on a real company with no readiness results, everywhere the switch is read" do
      stray_row!

      expect(described_class.on?(company, key)).to be(false)
      expect(described_class.enabled_company_ids([ company ], key)).to be_empty
      expect(described_class.ever_activated?(company, key)).to be(false)
      expect(described_class.ever_activated_company_ids([ company ], key)).to be_empty
      expect(described_class.with_open_or_skip(company, key) { raise "unexpected write" }).to be_nil
      expect { described_class.with_open!(company, key) { raise "unexpected write" } }.to raise_error(described_class::Off)
      described_class.with_open_locks(company, [ key ]) { |locked| expect(locked.fetch(:activations)).to be_empty }
      described_class.with_open_family(company, parent_key: key, required_keys: [ key ]) { raise "unexpected write" }
    end

    it "stays inert when a readiness result is missing, blank or malformed" do
      [
        [ { "key" => "workweek_and_breaks", "result" => "Confirmed" } ],
        [ { "key" => "workweek_and_breaks", "result" => "Confirmed" }, { "key" => "walkthrough", "result" => "  " } ],
        [ { "key" => "workweek_and_breaks", "result" => "Confirmed" }, { "key" => "other", "result" => "Passed" } ],
        [ "walkthrough", { "key" => "workweek_and_breaks" } ]
      ].each do |checks|
        row = stray_row!(checks: checks)
        expect(described_class.on?(company, key)).to be(false), checks.inspect
        row.update_columns(turned_off_at: Time.current, turned_off_by_id: actor.id, off_reason: "Spec reset")
      end
    end

    it "counts once it carries every readiness result, and a demo company's older row always counts" do
      stray_row!(checks: described_class::CHECKS.fetch(key).map { |check_key, label| { "key" => check_key, "label" => label, "result" => "Confirmed" } })
      expect(described_class.on?(company, key)).to be(true)
      expect(described_class.ever_activated?(company, key)).to be(true)

      demo = create_live_demo_company(organization: organization)
      stray_row!(demo)
      expect(described_class.on?(demo, key)).to be(true)
      expect(described_class.enabled_company_ids([ company, demo ], key)).to contain_exactly(company.id, demo.id)
    end

    it "is replaced, not blocked, when an admin turns Phone clock on through the gates" do
      approve_wording!
      stray = stray_row!

      activation = turn_on_with_expected(stray.id)
      expect(activation).to be_open
      expect(stray.reload).to have_attributes(off_reason: /Replaced by a Phone clock activation/)
      expect(stray).not_to be_open
      expect(described_class.on?(company, key)).to be(true)
      expect(CompanyModuleSwitch.open.where(company: company, key: key).count).to eq(1)
    end

    it "still has to pass every gate to replace it" do
      stray = stray_row!
      expect { turn_on_with_expected(stray.id) }
        .to raise_error(described_class::Invalid, Timekeeping::PolicySettings::KIOSK_WORDING_APPROVAL_BLOCKER)
      expect(stray.reload).to be_open
      expect(described_class.on?(company, key)).to be(false)
    end

    def turn_on_with_expected(expected_id)
      described_class.turn_on!(company, key, actor: actor, expected_id: expected_id, checks: readiness, session_claims: claims)
    end
  end

  describe "the readiness results rule, in SQL and in Ruby" do
    let(:valid) { "Confirmed with the client" }
    # Activation rows are immutable once written (a database trigger), so each case gets its own company.
    def row_with(checks)
      target = create(:company, organization: organization, payroll_environment: "live")
      [ target, CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: 1.day.ago, turned_on_by: actor, checks: checks) ]
    end

    def checks_with(result, key_name: "walkthrough")
      described_class::CHECKS.fetch(key).keys.map do |check_key|
        { "key" => check_key, "label" => "Label", "result" => check_key == key_name ? result : valid }
      end
    end

    def verdicts(checks)
      _target, row = row_with(checks)
      [ CompanyModuleSwitch.phone_clock_go_live_ready.exists?(id: row.id), described_class.send(:go_live_checks_recorded?, checks) ]
    end

    {
      "a normal string" => [ "Confirmed", true ],
      "a string with padding" => [ "  ok \n", true ],
      "a non-breaking space only" => [ "\u00a0", true ],
      "an empty string" => [ "", false ],
      "spaces" => [ "   ", false ],
      "tabs and newlines" => [ "\t\n", false ],
      "every blank character" => [ " \t\n\r\f\v ", false ],
      "a number" => [ 123, false ],
      "true" => [ true, false ],
      "false" => [ false, false ],
      "an empty array" => [ [], false ],
      "an array with text" => [ [ "Confirmed" ], false ],
      "an empty object" => [ {}, false ],
      "an object with text" => [ { "result" => "Confirmed" }, false ],
      "null" => [ nil, false ]
    }.each do |label, (result, expected)|
      it "treats #{label} the same in SQL and in Ruby (#{expected ? 'counts' : 'does not count'})" do
        expect(verdicts(checks_with(result))).to eq([ expected, expected ])
        expect(verdicts(checks_with(result, key_name: "workweek_and_breaks"))).to eq([ expected, expected ])
      end
    end

    it "treats a missing result, a result that isn't a key, a non-hash entry and a non-array the same in SQL and in Ruby" do
      [
        [ [ { "key" => "workweek_and_breaks" }, { "key" => "walkthrough", "result" => valid } ], false ],
        [ [ { "key" => 123, "result" => valid }, { "key" => "walkthrough", "result" => valid } ], false ],
        [ [ { "key" => [ "walkthrough" ], "result" => valid }, { "key" => "workweek_and_breaks", "result" => valid } ], false ],
        [ [ "walkthrough", "workweek_and_breaks" ], false ],
        [ [ { "key" => "walkthrough", "result" => valid }, { "key" => "walkthrough", "result" => valid } ], false ],
        [ [ { "key" => "walkthrough", "result" => " " }, { "key" => "walkthrough", "result" => valid },
            { "key" => "workweek_and_breaks", "result" => valid } ], true ],
        [ [], false ]
      ].each do |checks, expected|
        expect(verdicts(checks)).to eq([ expected, expected ]), checks.inspect
      end
      # The column only holds arrays, so a non-array is Ruby-only.
      expect(described_class.send(:go_live_checks_recorded?, { "walkthrough" => valid })).to be(false)
      expect(described_class.send(:go_live_checks_recorded?, nil)).to be(false)
    end

    it "keeps a row inert in both when the result is whitespace or the wrong type, so on? stays off" do
      [ "\t\n", 123, true, [], {}, nil ].each do |result|
        target, = row_with(checks_with(result))
        expect(described_class.on?(target, key)).to be(false), result.inspect
      end
      target, = row_with(checks_with(valid))
      expect(described_class.on?(target, key)).to be(true)
    end
  end

  describe "other readers of the switch ignore a pre-GA row too" do
    let(:full_checks) do
      described_class::CHECKS.fetch(key).map { |check_key, label| { "key" => check_key, "label" => label, "result" => "Confirmed" } }
    end

    def activation_for(target, checks)
      CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: 1.day.ago, turned_on_by: actor, checks: checks)
    end

    it "reports no open activation id, no open row anywhere, and no kiosk workspace for a pre-GA row" do
      activation_for(company, [])
      expect(described_class.open_activation_id(company, key)).to be_nil
      expect(described_class.any_open?(key)).to be(false)
      expect(Timekeeping::KioskLookupKey.required_versions).to eq([])
      expect { Timekeeping::Kiosk.new.workspace_payload(company: company) }.to raise_error(described_class::Off)
    end

    it "counts the row once it carries the readiness results" do
      activation = activation_for(company, full_checks)
      expect(described_class.open_activation_id(company, key)).to eq(activation.id)
      expect(described_class.any_open?(key)).to be(true)
      expect(Timekeeping::KioskLookupKey.required_versions).not_to be_empty
      expect(Timekeeping::Kiosk.new.workspace_payload(company: company)).to include(module_open: true)
    end

    it "keeps a pre-GA row from blocking a plan change, and counts a real one" do
      organization_view = PlatformEntitlements::OrganizationView.new(organization,
        OrganizationEntitlement.new(organization: organization, enforcement_mode: "enforced", enabled_module_keys: []))
      conflicts = lambda do |target|
        entitlement = CompanyEntitlement.new(company: target, organization: organization, plan_key: "base", addon_module_keys: [],
          enforcement_mode: "enforced")
        view = PlatformEntitlements::CompanyView.new(target, entitlement, organization_view)
        skip "the base plan already includes timekeeping" if view.switch_entitled?(key)
        PlatformEntitlements::ConflictChecker.for_company(company: target, proposed_view: view)[:company_switches]
      end

      expect(conflicts.call(company.tap { |target| activation_for(target, []) })).to be_empty
      real = create(:company, organization: organization, payroll_environment: "live")
      activation_for(real, full_checks)
      expect(conflicts.call(real)).to contain_exactly(include(key: key, blocking: true))
    end
  end

  describe "reading several keys from one read" do
    let(:full_checks) do
      described_class::CHECKS.fetch(key).map { |check_key, label| { "key" => check_key, "label" => label, "result" => "Confirmed" } }
    end

    def open_row(target, checks, switch_key: key)
      CompanyModuleSwitch.create!(company: target, key: switch_key, turned_on_at: 1.day.ago, turned_on_by: actor, checks: checks)
    end

    def live_company
      create(:company, organization: organization, payroll_environment: "live")
    end

    def waiver_checks
      full_checks + [ { "key" => described_class::REHEARSAL_WAIVER_CHECK_KEY, "label" => "Waived", "result" => "Waived for the rehearsal" } ]
    end

    # Every key asked about must answer the same through one read as through #on?, errors included.
    def expect_parity(target, keys = [ key, described_class::FIRM_OPS_KEY, "hr.checklists", "no.such.key" ])
      activations = described_class.open_activations(target)
      keys.each do |switch_key|
        expected = begin
          described_class.on?(target, switch_key)
        rescue described_class::Invalid
          :invalid
        end
        actual = begin
          described_class.on_among?(target, switch_key, activations)
        rescue described_class::Invalid
          :invalid
        end
        expect(actual).to eq(expected), "#{target&.id.inspect} #{switch_key}"
      end
    end

    it "answers exactly as #on? does for a proper row, a pre-GA row, no row, a demo company and another key" do
      proper = live_company
      pre_ga = live_company
      none = live_company
      demo = create_live_demo_company(organization: organization)
      open_row(proper, full_checks)
      open_row(proper, [], switch_key: described_class::FIRM_OPS_KEY)
      open_row(pre_ga, [])
      open_row(demo, [])

      [ proper, pre_ga, none, demo ].each { |target| expect_parity(target) }
      expect(described_class.on_among?(proper, key, described_class.open_activations(proper))).to be(true)
      expect(described_class.on_among?(pre_ga, key, described_class.open_activations(pre_ga))).to be(false)
      expect { described_class.on_among?(proper, "no.such.key", described_class.open_activations(proper)) }.to raise_error(described_class::Invalid)
    end

    it "answers false for a missing company or a practice copy before it looks at the key, like #on?" do
      expect(described_class.open_activations(nil)).to eq({})
      expect(described_class.on_among?(nil, key, {})).to be(false)
      expect(described_class.on_among?(nil, "no.such.key", {})).to be(false)
      expect(described_class.on?(nil, "no.such.key")).to be(false)

      copy = live_company
      open_row(copy, full_checks)
      allow(copy).to receive(:practice_copy?).and_return(true)
      expect(described_class.open_activations(copy)).to eq({})
      expect(described_class.on_among?(copy, key, {})).to be(false)
      expect(described_class.on_among?(copy, "no.such.key", {})).to be(false)
      expect_parity(copy)
    end

    it "rejects an activation that belongs to another company" do
      mine = live_company
      theirs = live_company
      activation = open_row(theirs, full_checks)
      expect(described_class.on_among?(theirs, key, { key => activation })).to be(true)
      expect(described_class.on_among?(mine, key, { key => activation })).to be(false)
      expect(described_class.on?(mine, key)).to be(false)
    end

    it "treats a malformed readiness result the same as #on? does" do
      [ "\t\n", "  ", 123, true, [], {}, nil ].each do |result|
        target = live_company
        open_row(target, full_checks.map { |check| check["key"] == "walkthrough" ? check.merge("result" => result) : check })
        expect(described_class.on?(target, key)).to be(false), result.inspect
        expect_parity(target)
      end
    end

    it "treats a rehearsal row the same as #on? does, while the rehearsal holds and after it stops" do
      target = live_company
      ClientProfitabilitySetting.for(organization).tap { |setting| setting.practice_company = target }.save!
      open_row(target, waiver_checks)

      allow(RehearsalDeployment).to receive(:rehearsal_time_history_allowed?).and_return(true)
      expect(described_class.on?(target, key)).to be(true)
      expect_parity(target)

      allow(RehearsalDeployment).to receive(:rehearsal_time_history_allowed?).and_return(false)
      expect(described_class.on?(target, key)).to be(false)
      expect_parity(target)

      allow(RehearsalDeployment).to receive(:rehearsal_time_history_allowed?).and_return(true)
      ClientProfitabilitySetting.for(organization).tap { |setting| setting.practice_company = live_company }.save!
      expect(described_class.on?(target, key)).to be(false)
      expect_parity(target)
    end
  end

  describe "connecting an external time source while Phone clock is on" do
    let(:service) { TimeTracking::SourceConfigurationService.new(company_id: company.id, actor: actor) }
    let(:source_attributes) do
      { name: "AIRE", source_type: "aire_services", base_url: "https://aire.example.com", shared_secret: "secret" }
    end

    before do
      approve_wording!
      turn_on
    end

    it "refuses a new active source, in plain English, and writes nothing" do
      expect { service.save!(source_attributes) }.to raise_error(ActiveRecord::RecordInvalid, /#{Regexp.escape(described_class::PHONE_CLOCK_SOURCE_BLOCKER)}/)
      expect(TimeTrackingSource.where(company_id: company.id)).to be_empty
    end

    it "refuses reactivating an inactive source, but lets an inactive source be saved" do
      source = create(:time_tracking_source, company: company, source_type: "aire_services", active: false)
      expect { service_for(source).save!(active: true) }
        .to raise_error(ActiveRecord::RecordInvalid, /#{Regexp.escape(described_class::PHONE_CLOCK_SOURCE_BLOCKER)}/)
      expect(source.reload.active).to be(false)

      expect(service_for(source).save!(name: "AIRE (paused)", active: false)).to have_attributes(name: "AIRE (paused)", active: false)
      expect(service.save!(source_attributes.merge(name: "Paused AIRE", active: false))).to be_persisted
    end

    it "allows the source again once Phone clock is off" do
      activation = CompanyModuleSwitch.open.find_by!(company: company, key: key)
      described_class.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Cut back to the external clock")

      expect(service.save!(source_attributes)).to have_attributes(active: true)
      expect { described_class.turn_on!(company, key, actor: actor, expected_id: activation.id, checks: readiness, session_claims: claims) }
        .to raise_error(described_class::Invalid, described_class::PHONE_CLOCK_SINGLE_CLOCK_BLOCKER)
    end

    it "refuses it at the model, so no other path can create dual clocks either" do
      expect { create(:time_tracking_source, company: company, source_type: "custom") }
        .to raise_error(ActiveRecord::RecordInvalid, /#{Regexp.escape(described_class::PHONE_CLOCK_SOURCE_BLOCKER)}/)
    end

    def service_for(source)
      TimeTracking::SourceConfigurationService.new(company_id: company.id, actor: actor, source: source)
    end
  end

  describe "demo setup" do
    it "turns it on for a demo company with no wording approval, no second factor and no external source" do
      demo = create_live_demo_company(organization: organization)
      activation = described_class.turn_on_for_demo!(demo, key, actor: actor, expected_id: nil)

      expect(activation).to be_open
      expect(activation.checks.map { |check| check["key"] }).to eq(%w[workweek_and_breaks walkthrough])
      expect(activation.checks.map { |check| check["result"] }).to all(start_with("Demo-only readiness override"))
      expect(AuditLog.find_by!(action: "module_switch#turned_on", record_id: activation.id).metadata)
        .to include("demo_setup" => true, "second_factor_waived_for_demo" => true)
    end

    it "refuses a real company, which always goes through turn_on! and its gates" do
      expect { described_class.turn_on_for_demo!(company, key, actor: actor, expected_id: nil) }
        .to raise_error(described_class::Forbidden, described_class::DEMO_ONLY_ACTIVATION_ERROR)
    end
  end
end
