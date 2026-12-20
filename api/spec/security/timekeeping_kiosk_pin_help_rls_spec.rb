# frozen_string_literal: true

require "rails_helper"

# p3.04 (#877): under enforced row-level security as the runtime role, kiosk
# PIN help reads and changes only the scoped company's workers. Another
# company's worker is invisible, so a reset or unlock for it is the same
# not-found answer as a missing worker.
RSpec.describe "Kiosk PIN help RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org) { create(:organization, slug: "pin-rls-org-#{SecureRandom.hex(4)}") }
  let!(:company_a) { demo_company("a") }
  let!(:company_b) { demo_company("b") }
  let!(:admin) { create(:user, role: :org_admin, organization: org, company: company_a) }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: org, company: company_a, email: "rls.pin@demo-clock.example")
  end
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil, first_name: "Ana") } }
  let!(:employee_b) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_b, department: nil, first_name: "Ben") } }
  let(:auth) { ->(_locked) { admin } }
  let(:help) { Timekeeping::KioskPinHelp.new }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "rls.pin@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  def demo_company(key)
    create(:company,
      organization: org,
      name: "Pin RLS Demo #{key.upcase}",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "pin-rls-#{key}-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pin-rls-#{key}" })
  end

  def kiosk_worker!(company, employee, code, review_group: false)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      site_id = assignments.create_site!(company: company, params: { name: "Yard #{code}" }, authorize: auth)[:id]
      params = { site_ids: [ site_id ], primary_site_id: site_id }
      if review_group
        CompanyAssignment.create!(user: supervisor, company: company, granted_by: admin)
        params[:review_group_id] = assignments.create_review_group!(company: company, params: { name: "Team" }, authorize: auth)[:id]
        assignments.assign_reviewer!(company: company, review_group_id: params[:review_group_id], user_id: supervisor.id, authorize: auth)
      end
      assignments.assign_worker!(company: company, employee_id: employee.id, params: params, authorize: auth)
      Timekeeping::Kiosk.new.update_settings!(company: company, identification_mode: "worker_code_and_pin", authorize: auth)
      Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: employee.id, worker_code: code,
        pin: "5821", authorize: auth)
    end
  end

  it "keeps staff and supervisor PIN help inside the scoped company" do
    kiosk_worker!(company_a, employee_a, "1101", review_group: true)
    kiosk_worker!(company_b, employee_b, "1101")
    credential_b_id = TenantScope.with_company(company_b.id) { TimekeepingKioskWorkerCredential.sole.id }

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingKioskWorkerCredential.where(id: credential_b_id)).to be_empty

      staff = help.help_payload(company: company_a, actor: admin, scope: :staff)
      expect(staff[:workers].map { |row| row[:employee_id] }).to eq([ employee_a.id.to_s ])
      supervised = help.help_payload(company: company_a, actor: supervisor, scope: :supervisor)
      expect(supervised[:workers].map { |row| row[:employee_id] }).to eq([ employee_a.id.to_s ])

      %i[reset_worker_pin! unlock_worker!].each do |action|
        expect { help.public_send(action, company: company_a, employee_id: employee_b.id, scope: :staff, authorize: auth) }
          .to raise_error(Timekeeping::Kiosk::NotFoundError) { |error| expect(error.code).to eq("worker_not_found") }
      end

      result = help.reset_worker_pin!(company: company_a, employee_id: employee_a.id, scope: :supervisor, authorize: ->(_l) { supervisor })
      expect(result[:pin]).to match(/\A\d{6}\z/)
    end

    TenantScope.with_company(company_b.id) do
      expect(Timekeeping::KioskPinVerifier.verify_pin("5821", TimekeepingKioskWorkerCredential.find(credential_b_id).pin_verifier)).to be(true)
      expect(help.help_payload(company: company_b, actor: supervisor, scope: :supervisor)[:workers]).to eq([])
    end
  end

  it "keeps PIN-only resets and pause counts inside the scoped company" do
    kiosk_worker!(company_a, employee_a, "1101", review_group: true)
    kiosk_worker!(company_b, employee_b, "1101")
    credential_b = TenantScope.with_company(company_b.id) { TimekeepingKioskWorkerCredential.sole }
    [ company_a, company_b ].each do |company|
      TenantScope.with_company(company.id) do
        kiosk = Timekeeping::Kiosk.new
        kiosk.assign_all_worker_pins!(company: company, authorize: auth)
        kiosk.update_settings!(company: company, identification_mode: "pin_only", authorize: auth)
      end
    end
    digest_b = TenantScope.with_company(company_b.id) { credential_b.reload.pin_lookup_digest }

    TenantScope.with_company(company_a.id) do
      payload = help.help_payload(company: company_a, actor: supervisor, scope: :supervisor)
      expect(payload).to include(identification_mode: "pin_only", can_reset: true)
      expect(payload[:kiosk_pauses]).to eq(company_paused: false, paused_device_count: 0, requires_manager: false, manager_locked: false)

      expect { help.reset_worker_pin!(company: company_a, employee_id: employee_b.id, scope: :staff, authorize: auth) }
        .to raise_error(Timekeeping::Kiosk::NotFoundError)
      result = help.reset_worker_pin!(company: company_a, employee_id: employee_a.id, scope: :supervisor, authorize: ->(_l) { supervisor })
      expect(result[:pin]).to match(/\A\d{6}\z/)
      expect(Timekeeping::KioskPinLookup.matching(result[:pin], company_id: company_a.id).pluck(:employee_id)).to eq([ employee_a.id ])
    end

    TenantScope.with_company(company_b.id) do
      expect(credential_b.reload.pin_lookup_digest).to eq(digest_b)
    end
  end
end
