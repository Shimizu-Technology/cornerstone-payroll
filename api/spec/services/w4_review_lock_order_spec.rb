# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "W-4 submission and review lock order", :postgres_concurrency do
  self.use_transactional_tests = false
  include W4ReviewSpecHelpers

  let!(:company) { create(:company) }
  let!(:employee) { create(:employee, company: company, department: nil, hire_date: Date.new(2026, 1, 1), ssn_encrypted: "900-46-1111") }
  let!(:admin) { create(:user, role: :org_admin, company: company, organization: company.organization, clerk_id: "w43_#{SecureRandom.hex(6)}") }
  let!(:signer) { create(:user, role: :portal_employee, company: company, organization: company.organization) }
  let!(:link) { EmployeeAccountLink.create!(company: company, employee: employee, user: signer, status: "active") }
  let!(:ceremony) { W4CeremonyVersion.create!(company: company, version: "synthetic", text: "Synthetic ceremony") }

  before do
    stub_w4_fingerprint_key!
    enable_w4_review!(company, admin)
  end

  after do
    TenantScope.as_system(reason: "Remove only this example's committed W-4 fixtures") do
      connection = ActiveRecord::Base.connection
      connection.transaction do
        %w[employee_w4_elections employee_w4_signatures w4_ceremony_versions].each do |table|
          connection.execute("ALTER TABLE #{table} DISABLE TRIGGER #{table}_append_only")
        end
        PortalNotificationDelivery.where(company_id: company.id).delete_all
        PortalNotificationEvent.where(company_id: company.id).delete_all
        AuditLog.where(company_id: company.id).delete_all
        EmployeeW4Election.where(company_id: company.id).delete_all
        EmployeeChangeRequest.where(company_id: company.id).delete_all
        EmployeeW4Signature.where(company_id: company.id).delete_all
        W4CeremonyVersion.where(company_id: company.id).delete_all
        %w[employee_w4_elections employee_w4_signatures w4_ceremony_versions].each do |table|
          connection.execute("ALTER TABLE #{table} ENABLE TRIGGER #{table}_append_only")
        end
        EmployeeAccountLink.where(company_id: company.id).delete_all
        EmployeeCompensationChange.where(company_id: company.id).delete_all
        Employee.where(company_id: company.id).delete_all
        Department.where(company_id: company.id).delete_all
        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(company_id: company.id).delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
        User.where(id: [ admin.id, signer.id ]).delete_all
        Company.where(id: company.id).delete_all
        Organization.where(id: company.organization_id).delete_all
      end
    end
  end

  def sign(date)
    W4ReviewSubmission.signed!(employee: Employee.find(employee.id), actor: signer, link: link) do |locked|
      yield if block_given?
      synthetic_w4_signature!(employee: locked, user: signer, link: link, ceremony: ceremony, signed_on: date)
    end
  end

  def race(first_operation, &other_operation)
    holding = Queue.new
    release = Queue.new
    ready = Queue.new
    first = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        TenantScope.with_company(company.id) do
          first_operation.call do
            holding << true
            Timeout.timeout(10) { release.pop }
          end
        end
      end
    end
    Timeout.timeout(10) { holding.pop }
    second = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        ready << connection.select_value("SELECT pg_backend_pid()")
        TenantScope.with_company(company.id, &other_operation)
      end
    end
    pid = Timeout.timeout(10) { ready.pop }
    Timeout.timeout(10) do
      loop do
        state = ActiveRecord::Base.connection.select_value("SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
        break if state == "Lock"

        sleep 0.01
      end
    end
    release << true
    Timeout.timeout(15) { [ first.value, second.value ] }
  ensure
    release << true
    [ first, second ].compact.each { |thread| Timeout.timeout(15) { thread.join } }
  end

  it "serializes concurrent supersedes and keeps exactly one pending request" do
    original = sign("2026-02-01")
    first, second = race(->(&hold) { sign("2026-02-02", &hold) }) { sign("2026-02-03") }

    expect(second.supersedes_w4_request_id).to eq(first.id)
    expect(first.supersedes_w4_request_id).to eq(original.id)
    expect([ original.reload.status, first.reload.status, second.reload.status ]).to eq(%w[superseded superseded pending])
    expect(EmployeeChangeRequest.w4.pending.where(employee_id: employee.id).ids).to eq([ second.id ])
  end

  it "makes apply return a replaced error if a competing signature commits first" do
    original = sign("2026-02-01")
    effective_on = original.w4_timing.default_target.effective_on
    replacement, conflict = race(->(&hold) { sign("2026-02-02", &hold) }) do
      EmployeeChangeRequest.find(original.id).apply!(actor: admin, effective_on: effective_on)
    rescue W4ReviewDecision::Conflict => error
      error.message
    end

    expect(conflict).to match(/replaced by a newer submission/)
    expect(original.reload).to be_superseded
    expect(replacement.reload).to be_pending
    expect(employee.employee_w4_elections).to be_empty
  end
  it "applies the first request cleanly when review commits before the new signature" do
    original = sign("2026-02-01")
    effective_on = original.w4_timing.default_target.effective_on
    apply_under_lock = lambda do |&hold|
      Company.transaction do
        Company.lock.find(company.id)
        hold.call
        EmployeeChangeRequest.find(original.id).apply!(actor: admin, effective_on: effective_on)
      end
    end
    election, replacement = race(apply_under_lock) { sign("2026-02-02") }

    expect(original.reload).to be_approved
    expect(election.employee_change_request_id).to eq(original.id)
    expect(replacement).to be_pending
    expect(replacement.supersedes_w4_request_id).to be_nil
  end

  it "serializes apply and invalidation and writes only the winning decision" do
    original = sign("2026-02-01")
    effective_on = original.w4_timing.default_target.effective_on
    apply_under_lock = lambda do |&hold|
      Company.transaction do
        Company.lock.find(company.id)
        hold.call
        EmployeeChangeRequest.find(original.id).apply!(actor: admin, effective_on: effective_on)
      end
    end
    election, conflict = race(apply_under_lock) do
      EmployeeChangeRequest.find(original.id).reject!(actor: admin, invalid_reason: "identity_doubt", review_notes: nil)
    rescue W4ReviewDecision::Conflict => error
      error
    end

    expect(conflict).to be_a(W4ReviewDecision::Conflict)
    expect(original.reload).to be_approved
    expect(employee.employee_w4_elections.sole).to eq(election)
    expect(AuditLog.where(company_id: company.id, action: "employee_w4#invalid")).to be_empty
  end
end
