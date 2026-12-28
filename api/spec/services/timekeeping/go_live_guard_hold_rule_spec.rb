# frozen_string_literal: true

require "rails_helper"

# W-F PR 4 (docs/design/TIMEKEEPING_WF_HOLD_RULE_AND_SEALS_2026-12-21.md 5.4):
# with PAYROLL_SOURCE_HOLD_RULE=on the go-live guard lists only runs the new
# rule would hold or refuse to commit, never a voided run, and a company whose
# clock is already on skips that list for a new subject. Whatever the setting,
# a real company with AIRE time history stays blocked until
# PayrollSourceFreshness.excludes_converted_history? (W-F PR 5) says otherwise.
RSpec.describe Timekeeping::GoLiveGuard, "with the W-F hold rule" do
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { Timekeeping::PhoneClock::SWITCH_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, payroll_environment: "live") }
  let(:actor) { create(:user, company: company, organization: organization, role: "org_admin") }
  let(:now) { Time.zone.parse("2026-12-14 01:00:00 UTC") }
  let(:readiness) { ModuleSwitch::CHECKS.fetch(key).transform_values { |label| "Confirmed: #{label}" } }
  let(:claims) { { "sub" => "user_admin", "iat" => now.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true } }
  let(:digest) { "a" * 64 }
  let(:hold_env) { PayrollSourceFreshness::HOLD_RULE_ENV }

  around do |example|
    previous = ENV.fetch(PayrollSourceFreshness::HOLD_RULE_ENV, nil)
    travel_to(now) { example.run }
  ensure
    previous.nil? ? ENV.delete(PayrollSourceFreshness::HOLD_RULE_ENV) : ENV[PayrollSourceFreshness::HOLD_RULE_ENV] = previous
  end

  def with_rule(mode)
    previous = ENV.fetch(hold_env, nil)
    ENV[hold_env] = mode
    yield
  ensure
    previous.nil? ? ENV.delete(hold_env) : ENV[hold_env] = previous
  end

  # Pay Nov 13 covers Oct 25 - Nov 7 (a Sunday-start workweek, so no leading days).
  def run!(target = company, status: "committed", purpose: "regular", pay_date: Date.new(2026, 11, 13), **attributes)
    create(:pay_period, company: target, status: status, run_purpose: purpose, pay_date: pay_date,
      start_date: pay_date - 19, end_date: pay_date - 6, committed_at: (Time.current if status == "committed"),
      includes_base_salary: purpose == "regular", **attributes)
  end

  def confirm!(period)
    TenantScope.with_company(company.id) do
      PayrollSourceSeal.create!(company_id: company.id, pay_period_id: period.id, stage: PayrollSourceFreshness::CONFIRMATION_STAGE,
        payable_revision_digest: digest, source_digest: digest, spanning_started_on: period.start_date,
        spanning_ended_on: period.end_date, material_ended_on: period.end_date, sealed_at: Time.current, evidence: {},
        confirmation_reason: "Checked the timesheets against the paid hours", idempotency_key: "confirm-#{period.id}-key",
        request_fingerprint: digest)
    end
  end

  def approve_wording!(target = company)
    Timekeeping::PolicySettings.record_wording_approval!(company: target, actor: actor, note: "Client approved the wording",
      expected_version: Timekeeping::PolicySettings.for(target).version,
      expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
  end

  def turn_on(target = company)
    latest = CompanyModuleSwitch.where(company: target, key: key).order(id: :desc).pick(:id)
    ModuleSwitch.turn_on!(target, key, actor: actor, expected_id: latest, checks: readiness, session_claims: claims)
  end

  def turn_off(activation)
    ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: activation.id, reason: "Pausing the rollout")
  end

  # A worker with a clock subject and one shift on `date`, recorded while the clock was on.
  def native_time!(activation, date, first_name: "Kai")
    TenantScope.with_company(company.id) do
      employee = create(:employee, :hourly, company: company, first_name: first_name, last_name: "Native")
      subject = TimekeepingClockSubject.create!(company: company, employee: employee, subject_kind: "employee")
      in_at = Time.find_zone!("Pacific/Guam").local(date.year, date.month, date.day, 8).utc
      TimekeepingShift.create!(company: company, clock_subject: subject, module_switch: activation, status: "completed",
        entry_source: "phone", clocked_in_at: in_at, clocked_out_at: in_at + 8.hours, clock_in_work_date: date,
        clock_out_work_date: date, workweek_started_on: date - date.wday.days, timezone: "Pacific/Guam",
        worked_seconds: 8 * 3600, paid_break_seconds: 0, unpaid_break_seconds: 0)
      employee
    end
  end

  def aire_source!(target = company, active: true)
    create(:time_tracking_source, company: target, source_type: "aire_services", active: active,
      cutoff_enforcement_starts_on: Date.new(2027, 1, 16))
  end

  def snapshot!(target = company)
    TenantScope.with_company(target.id) do
      ExternalWorkforceSnapshot.create!(company: target, source_system: "aire", snapshot_key: "wf-pr4-#{SecureRandom.hex(4)}",
        contract_version: 1, bundle_sha256: SecureRandom.hex(32), manifest_canonical: "{}",
        manifest_sha256: Digest::SHA256.hexdigest("{}"), expected_record_count: 0, started_by_user: actor,
        last_attempt_at: Time.current)
    end
  end

  def readiness_blocking(target = company)
    result = TaxCutover::ReadinessChecker.new(organization_id: organization.id.to_s, practice_company_id: target.id.to_s,
      mode: :pre_cutover, env: {}).call
    result[:checks].find { |entry| entry[:key] == "phone_clock" }[:blocking_checks]
  end

  describe "the earlier-payroll list" do
    it "is empty for a company with no native time, so Phone clock starts with old checks outstanding" do
      approve_wording!
      run!
      run!(status: "approved", purpose: "bonus", pay_date: Date.new(2026, 12, 4))

      with_rule("off") { expect(described_class.blocker(company)).to include("It has 2 pay runs approved or committed") }
      with_rule("on") do
        expect(described_class.unsealed_runs(company)).to be_empty
        expect(described_class.blocker(company)).to be_nil
        expect(readiness_blocking).not_to include(described_class::CODE)
        expect(turn_on).to be_open
      end
    end

    it "lists, with the setting on, a committed run the new rule would hold until it is confirmed, and links nothing stale" do
      approve_wording!
      period = run!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      turn_off(activation)

      with_rule("on") do
        message = described_class.blocker(company)
        expect(message).to start_with("Time tracking can't start for this company yet. It has 1 pay run to review first: " \
          "regular payroll paid Nov 13, 2026 (committed, time needs an admin's review).")
        expect(message).not_to include("until the fix for earlier payroll ships")
        expect(described_class.blocking_details(company)).to include(code: described_class::CODE,
          runs: [ { id: period.id, label: "regular payroll paid Nov 13, 2026 (committed, time needs an admin's review)" } ])
        expect(readiness_blocking).to include(described_class::CODE)
        expect { turn_on }.to raise_error(ModuleSwitch::Invalid, message)

        confirm!(period)
        expect(described_class.unsealed_runs(company)).to be_empty
        expect(described_class.blocker(company)).to be_nil
      end
      # Setting off: #1480's list, exactly as merged.
      with_rule("off") do
        expect(described_class.blocker(company)).to include("regular payroll paid Nov 13, 2026 (committed)")
          .and include("until the fix for earlier payroll ships")
      end
    end

    it "lists an approved run that couldn't commit under the new rule, and not one with no time on its dates" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 30))
      turn_off(activation)
      blocked = run!(status: "approved", pay_date: Date.new(2026, 12, 11)) # Nov 22 - Dec 5
      run!(status: "approved", pay_date: Date.new(2026, 11, 13))

      with_rule("on") do
        expect(described_class.unsealed_runs(company)).to eq([ blocked ])
        expect(described_class.blocker(company)).to include("regular payroll paid Dec 11, 2026 (approved, can't be committed)")
      end
    end

    it "leaves out a voided run with the setting on, though the rule would hold it (null-safe on correction_status)" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      turn_off(activation)
      voided = run!(correction_status: "voided", voided_at: Time.current, void_reason: "Wrong week")
      kept = run!(pay_date: Date.new(2026, 11, 14))
      expect(kept.correction_status).to be_nil

      with_rule("on") do
        expect(PayrollSourceFreshness.new(voided, hold_rule: "on").missing_seal_hold_code).to eq("payroll_source_unconfirmed")
        expect(described_class.unsealed_runs(company)).to eq([ kept ])
      end
      with_rule("off") do
        expect(described_class.unsealed_runs(company)).to contain_exactly(voided, kept)
        expect(described_class.blocker(company)).to include("regular payroll paid Nov 13, 2026 (committed, voided)")
      end
    end

    it "treats shadow like off" do
      approve_wording!
      committed = run!
      approved = run!(status: "approved", purpose: "bonus", pay_date: Date.new(2026, 12, 4))

      with_rule("shadow") do
        expect(described_class.unsealed_runs(company)).to contain_exactly(committed, approved)
        expect(described_class.blocker(company)).to include("It has 2 pay runs approved or committed")
          .and include("until the fix for earlier payroll ships")
      end
    end

    it "leaves out, with the setting on, a bonus run that pays no hours though native time is on its dates" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      turn_off(activation)
      bonus = run!(purpose: "bonus")
      regular = run!(pay_date: Date.new(2026, 11, 14))

      with_rule("on") do
        expect(PayrollSourceFreshness.new(bonus, hold_rule: "on").pays_no_hours?).to be(true)
        expect(described_class.unsealed_runs(company)).to eq([ regular ])
      end
    end

    it "labels a committed run paid from native time with no saved time record" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      employee = native_time!(activation, Date.new(2026, 11, 2))
      turn_off(activation)
      period = run!
      TenantScope.with_company(company.id) do
        create(:payroll_item, pay_period: period, employee: employee)
          .update_columns(timekeeping_source: Timekeeping::NativePayApply::TIMEKEEPING_SOURCE)
      end

      with_rule("on") do
        label = "regular payroll paid Nov 13, 2026 (committed, saved time record missing)"
        expect(described_class.blocker(company)).to include(label)
        expect(described_class.blocking_details(company)).to include(runs: [ { id: period.id, label: label } ])
      end
    end
  end

  describe "a new clock subject" do
    let!(:hire) { create(:employee, company: company, first_name: "New", last_name: "Hire") }

    def create_subject
      TenantScope.with_company(company.id) do
        ActiveRecord::Base.transaction do
          locked = Company.lock("FOR SHARE").find(company.id)
          Timekeeping::Assignments.new.send(:find_or_create_clock_subject!, locked, hire)
        end
      end
    end

    it "skips the held-runs check once the clock is on, with the setting on only" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      run!

      with_rule("off") do
        expect { create_subject }.to raise_error(Timekeeping::Assignments::ConflictError) { |error|
          expect(error.code).to eq(described_class::CODE)
        }
      end
      with_rule("on") do
        expect(described_class.blocker(company)).to be_present
        expect(create_subject).to have_attributes(company_id: company.id, employee_id: hire.id)
      end
    end

    it "keeps the held-runs check while the clock is off" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      turn_off(activation)
      run!

      with_rule("on") do
        expect { create_subject }.to raise_error(Timekeeping::Assignments::ConflictError) { |error|
          expect(error.code).to eq(described_class::CODE)
        }
      end
    end

    it "still enforces the AIRE block with the clock on, whatever the setting" do
      approve_wording!
      with_rule("on") { turn_on }
      snapshot!
      allow(described_class).to receive(:converted_history_excluded?).and_return(false)

      %w[off on].each do |mode|
        with_rule(mode) do
          expect { create_subject }.to raise_error(Timekeeping::Assignments::ConflictError) { |error|
            expect(error.code).to eq(described_class::AIRE_CODE)
            expect(error.message).to eq(described_class::AIRE_MESSAGE)
          }
        end
      end
      expect(TenantScope.with_company(company.id) { TimekeepingClockSubject.where(company_id: company.id).count }).to eq(0)
    end
  end

  describe "the AIRE blocker" do
    before do
      allow(described_class).to receive(:converted_history_excluded?).and_return(false)
    end

    it "uses the design's text" do
      expect(described_class::AIRE_MESSAGE).to eq("Time tracking can't start for this company yet. Its earlier time records " \
        "come from AIRE, and the update that keeps them apart from new clock time hasn't shipped.")
    end

    {
      "an active AIRE source" => ->(spec) { spec.aire_source! },
      "only a deactivated AIRE source" => ->(spec) { spec.aire_source!(active: false) },
      "only an external workforce snapshot" => ->(spec) { spec.snapshot! }
    }.each do |label, setup|
      it "blocks a real company with #{label}, with the setting off and on, until converted history is excluded" do
        setup.call(self)

        %w[off on].each do |mode|
          with_rule(mode) do
            expect(described_class.blocker(company)).to eq(described_class::AIRE_MESSAGE)
            expect(described_class.blocking(company)).to eq([ described_class::AIRE_CODE, described_class::AIRE_MESSAGE ])
            expect(described_class.new_subject_blocker(company)).to eq(described_class::AIRE_MESSAGE)
            expect(readiness_blocking).to include(described_class::AIRE_CODE)
          end
        end

        allow(described_class).to receive(:converted_history_excluded?).and_return(true)
        expect(described_class.aire_history_blocker(company)).to be_nil
        expect(readiness_blocking).not_to include(described_class::AIRE_CODE)
      end
    end

    it "refuses switch-on for a deactivated source or a snapshot, before any earlier-payroll check" do
      approve_wording!
      aire_source!(active: false)
      run!

      %w[off on].each do |mode|
        with_rule(mode) { expect { turn_on }.to raise_error(ModuleSwitch::Invalid, described_class::AIRE_MESSAGE) }
      end
      expect(CompanyModuleSwitch.where(company: company, key: key)).to be_empty
    end

    it "is not lifted by the evidence version alone" do
      snapshot!
      stub_const("PayrollSourceFreshness::EVIDENCE_VERSION", 4)
      allow(described_class).to receive(:converted_history_excluded?).and_call_original
      allow(PayrollSourceFreshness).to receive(:respond_to?).and_call_original
      allow(PayrollSourceFreshness).to receive(:respond_to?).with(:excludes_converted_history?).and_return(false)
      expect(described_class.blocker(company)).to eq(described_class::AIRE_MESSAGE)
    end

    it "refuses history conversion with its own code" do
      snapshot!
      expect(described_class.blocking(company).first).to eq("converted_history_not_excluded")
    end

    it "exempts demo companies and test workspaces" do
      demo = create(:company, organization: organization, payroll_environment: "live", demo: true)
      snapshot!(demo)
      expect(described_class.blocker(demo)).to be_nil
      expect(described_class.aire_history_blocker(demo)).to be_nil
    end
  end

  describe "Cornerstone Tax" do
    it "is not affected: a cornerstone_tax source and no snapshot never trip the AIRE blocker, with the setting off or on" do
      tax = create(:company, organization: organization, payroll_environment: "live", name: "Cornerstone Tax")
      create(:time_tracking_source, company: tax, source_type: "cornerstone_tax", active: false)
      approve_wording!(tax)
      run!(tax)

      with_rule("off") do
        expect(described_class.aire_history_blocker(tax)).to be_nil
        expect(readiness_blocking(tax)).not_to include(described_class::AIRE_CODE)
      end
      with_rule("on") do
        expect(described_class.aire_history_blocker(tax)).to be_nil
        expect(described_class.blocker(tax)).to be_nil
        expect(readiness_blocking(tax)).not_to include(described_class::AIRE_CODE, described_class::CODE)
        expect(turn_on(tax)).to be_open
      end
    end
  end

  describe "bulk Give PINs" do
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

    def give_pins
      TenantScope.with_company(company.id) do
        Timekeeping::Kiosk.new.assign_all_worker_pins!(company: company, authorize: ->(_locked) { admin })
      end
    end

    it "skips workers new to time tracking for an AIRE company, using the new-subject blocker" do
      approve_wording!
      with_rule("on") { turn_on }
      create(:employee, company: company, first_name: "Ben", last_name: "Santos")
      snapshot!
      allow(described_class).to receive(:converted_history_excluded?).and_return(false)

      result = with_rule("on") { give_pins }
      expect(result).to include(created_count: 0, skipped_for_unsealed_payroll_count: 1)
      expect(TenantScope.with_company(company.id) { TimekeepingClockSubject.where(company_id: company.id).count }).to eq(0)
    end

    it "gives a new worker a PIN under the setting on while the clock is on, despite a held run" do
      approve_wording!
      activation = with_rule("on") { turn_on }
      native_time!(activation, Date.new(2026, 11, 2))
      run!
      newcomer = create(:employee, company: company, first_name: "Ben", last_name: "Santos")

      with_rule("on") do
        expect(described_class.blocker(company)).to be_present
        result = give_pins
        expect(result).to include(skipped_for_unsealed_payroll_count: 0)
        expect(result[:pins].map { |slip| slip[:employee_id] }).to include(newcomer.id.to_s)
      end
    end
  end

  describe "the switch-screen warning" do
    it "warns when a committed or approved run covers today or later, never for a voided or past one" do
      run!(pay_date: Date.new(2026, 12, 4))
      expect(described_class.covered_dates_warning(company)).to be_nil
      run!(pay_date: Date.new(2026, 12, 25), correction_status: "voided", voided_at: Time.current, void_reason: "Wrong week")
      expect(described_class.covered_dates_warning(company)).to be_nil

      run!(status: "approved", pay_date: Date.new(2026, 12, 20)) # Dec 1 - Dec 14, today in Guam
      expect(described_class.covered_dates_warning(company)).to eq("Time clocked on dates already covered by a committed " \
        "payroll will pause that payroll's checks until an admin reviews it. Start on the first day of a pay period to avoid this.")
    end
  end
end
