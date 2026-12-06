# frozen_string_literal: true

require "rails_helper"

RSpec.describe Timekeeping::KioskLockout do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Lockout Policy Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "lockout-policy-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lockout-policy" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }
  let(:auth) { ->(_locked) { admin } }

  around do |example|
    travel_to(Time.zone.local(2026, 12, 8, 9, 0, 0)) { example.run }
  end

  def device!
    TenantScope.with_company(company.id) do
      unless CompanyModuleSwitch.open.exists?(company_id: company.id, key: Timekeeping::Kiosk::SWITCH_KEY)
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      end
      site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Site #{SecureRandom.hex(2)}" },
        authorize: auth)[:id]
      created = Timekeeping::Kiosk.new.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)
      TimekeepingKioskDevice.find(created[:device][:id])
    end
  end

  def policy(device, mode: "worker_code_and_pin", now: Time.current)
    described_class.new(company: company, device: device, identification_mode: mode, now: now)
  end

  def in_company(&block)
    TenantScope.with_company(company.id) { ActiveRecord::Base.transaction(requires_new: true, &block) }
  end

  it "refuses an unknown identification mode" do
    expect { described_class.new(company: company, device: nil, identification_mode: "badge") }.to raise_error(ArgumentError)
  end

  describe "the two identification modes" do
    it "applies the short wait only in PIN-only mode, without any typed-number digest" do
      device = device!
      in_company do
        3.times { expect(policy(device, mode: "pin_only").record_failure!(code: nil).code).to eq("invalid_credentials") }
        error = policy(device, mode: "pin_only").record_failure!(code: nil)
        expect(error).to have_attributes(code: "pin_retry_delay", retry_after: 5)
        expect(policy(device, mode: "pin_only").public_state).to eq("state" => "delay", "retry_after_seconds" => 5)
        expect { policy(device, mode: "pin_only").assert_attempt_allowed! }
          .to raise_error(Timekeeping::Kiosk::RateLimitError) { |raised| expect(raised.code).to eq("pin_retry_delay") }

        # Number + PIN mode never waits device-wide.
        expect(policy(device).public_state).to eq("state" => "open")
        expect { policy(device).assert_attempt_allowed!(code: "1234") }.not_to raise_error
        expect(TimekeepingKioskLockEvent.failures.pluck(:code_digest)).to all(be_nil)

        policy(device, mode: "pin_only").record_success!
        expect(device.reload).to have_attributes(consecutive_pin_failures: 0, pin_retry_not_before: nil)
      end
    end

    it "locks typed numbers only in number + PIN mode, keyed by the company's lookup digest" do
      device = device!
      in_company do
        4.times { expect(policy(device).record_failure!(code: "4321").code).to eq("invalid_credentials") }
        expect(policy(device).record_failure!(code: "4321")).to have_attributes(code: "pin_attempts_limited", retry_after: 900)
        expect(device.reload.consecutive_pin_failures).to eq(0)
        expect(TimekeepingKioskLockEvent.failures.pluck(:code_digest).uniq).to eq(
          [ Timekeeping::KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: "4321") ]
        )
        expect { policy(device, mode: "pin_only").assert_attempt_allowed!(code: "4321") }.not_to raise_error
        expect { policy(device).assert_attempt_allowed!(code: "4322") }.not_to raise_error
      end
    end
  end

  describe "lookup key rotation" do
    it "counts typed-number failures under every recent key version and clears them all with one unlock row per version" do
      device = device!
      in_company do
        digest = ->(version) { Timekeeping::KioskLookupKey.digest(purpose: "kiosk-code", company_id: company.id, value: "4321", version: version) }
        { 2 => 2, 1 => 3 }.each do |version, count|
          count.times do |index|
            TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device.id, kind: "failure", scope: "device",
              code_digest: digest.call(version), code_digest_key_version: version, occurred_at: Time.current - (5 - index).minutes)
          end
        end
        expect(policy(device).code_locked_until("4321")).to eq(Time.current - 3.minutes + 15.minutes)
        expect { policy(device).assert_attempt_allowed!(code: "4321") }
          .to raise_error(Timekeeping::Kiosk::RateLimitError) { |raised| expect(raised.code).to eq("pin_attempts_limited") }

        unlocks = described_class.unlock_worker_code!(company: company, code: "4321", actor: admin)
        expect(unlocks.map { |event| [ event.code_digest_key_version, event.code_digest ] })
          .to eq([ [ 1, digest.call(1) ], [ 2, digest.call(2) ] ])
        expect(policy(device).code_locked_until("4321")).to be_nil
        expect { policy(device).assert_attempt_allowed!(code: "4321") }.not_to raise_error
      end
    end
  end

  describe "device unlocks" do
    it "reflects the unlock on the same instance" do
      device = device!
      in_company do
        TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device.id, kind: "device_pause", scope: "device",
          trigger: "repeat_pause", requires_manager: true, occurred_at: Time.current)
        lockout = policy(device)
        expect(lockout.public_state).to include("state" => "paused", "requires_manager" => true)
        lockout.unlock_device!(actor: admin)
        expect(lockout.public_state).to eq("state" => "open")
        expect(lockout.device_pause_count_24h).to eq(0)
      end
    end
  end

  describe "the lock events table" do
    def insert!(**attributes)
      ActiveRecord::Base.transaction(requires_new: true) do
        TimekeepingKioskLockEvent.new({ company_id: company.id, occurred_at: Time.current }.merge(attributes)).save!(validate: false)
      end
    end

    it "refuses UPDATE, DELETE and TRUNCATE" do
      device = device!
      in_company do
        event = TimekeepingKioskLockEvent.create!(company_id: company.id, kiosk_device_id: device.id, kind: "failure", scope: "device",
          occurred_at: Time.current)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { TimekeepingKioskLockEvent.where(id: event.id).update_all(scope: "company") }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { TimekeepingKioskLockEvent.where(id: event.id).delete_all }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ActiveRecord::Base.connection.execute("TRUNCATE timekeeping_kiosk_lock_events")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect { event.update!(scope: "company") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      end
    end

    it "enforces the check constraints, including revision 4's" do
      device = device!
      in_company do
        refused = {
          "a failure without a device" => { kind: "failure", scope: "device" },
          "a failure scoped to the company" => { kind: "failure", scope: "company", kiosk_device_id: device.id },
          "an unlock without an actor" => { kind: "unlock", scope: "company" },
          "a worker-code unlock without a digest" => { kind: "unlock", scope: "worker_code", actor_user_id: admin.id },
          "an actor on a failure" => { kind: "failure", scope: "device", kiosk_device_id: device.id, actor_user_id: admin.id },
          "a device pause without a trigger" => { kind: "device_pause", scope: "device", kiosk_device_id: device.id,
                                                  paused_until: 15.minutes.from_now },
          "an unknown trigger" => { kind: "company_pause", scope: "company", trigger: "weekly_company", paused_until: 1.hour.from_now },
          "a company-scoped row with a device" => { kind: "company_pause", scope: "company", kiosk_device_id: device.id,
                                                    trigger: "hourly_company", paused_until: 1.hour.from_now },
          "a manager-only pause with an end" => { kind: "company_pause", scope: "company", trigger: "repeat_pause",
                                                  requires_manager: true, paused_until: 1.hour.from_now },
          "an automatic pause without an end" => { kind: "device_pause", scope: "device", kiosk_device_id: device.id,
                                                   trigger: "hourly_device" },
          "an end on a failure" => { kind: "failure", scope: "device", kiosk_device_id: device.id, paused_until: 1.hour.from_now },
          "a malformed digest" => { kind: "failure", scope: "device", kiosk_device_id: device.id, code_digest: "abc",
                                    code_digest_key_version: 1 },
          "a digest without a key version" => { kind: "failure", scope: "device", kiosk_device_id: device.id, code_digest: "a" * 64 },
          "a key version without a digest" => { kind: "failure", scope: "device", kiosk_device_id: device.id,
                                                code_digest_key_version: 1 }
        }
        refused.each do |label, attributes|
          expect { insert!(**attributes) }.to raise_error(ActiveRecord::StatementInvalid, /check constraint/), label
        end

        expect { insert!(kind: "company_pause", scope: "company", trigger: "daily_company", requires_manager: true) }.not_to raise_error
        expect do
          insert!(kind: "unlock", scope: "worker_code", actor_user_id: admin.id, code_digest: "b" * 64, code_digest_key_version: 1)
        end.not_to raise_error
      end
    end
  end
end
