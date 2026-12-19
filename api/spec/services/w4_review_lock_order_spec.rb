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

  around do |example|
    previous = ENV[W4GoLiveGates::DRT_REFERENCE_ENV]
    ENV[W4GoLiveGates::DRT_REFERENCE_ENV] = "TEST-DRT-ANSWER"
    example.run
  ensure
    ENV[W4GoLiveGates::DRT_REFERENCE_ENV] = previous
  end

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
        with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
        EmployeeW4Draft.where(company_id: company.id).delete_all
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

  context "with a reviewed employee draft" do
    include ActiveSupport::Testing::TimeHelpers

    let!(:ceremony) do
      W4CeremonyVersion.create!(company: company, version: "synthetic-approved", text: W4EmployeeSigning::DRAFT_TEXT,
        status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic test approval")
    end
    let(:claims) { { "sid" => "sess_w4_concurrency", "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true } }
    let(:stored) { Concurrent::Map.new }
    let(:uploaded) { Queue.new }
    let(:storage) { instance_double(R2StorageService) }

    around { |example| travel_to(Time.utc(2026, 6, 20, 17, 45)) { example.run } }

    before do
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_feature?).and_call_original
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_feature?).with(:tax_forms).and_return(true)
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_feature?).with(:w4_requests).and_return(true)
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:upload_immutable_private) do |key, pdf, **|
        stored[key] = pdf
        uploaded << key
      end
      allow(storage).to receive(:delete) { |key| stored.delete(key) }
      allow(EmployeeW4Signature).to receive(:create!).and_wrap_original do |create_signature, attributes|
        Thread.current[:w4_before_signature_insert]&.call if attributes[:renderer_version] == W4OfficialPdf::VERSION
        create_signature.call(attributes)
      end
    end

    def signing_service
      W4EmployeeSigning.new(link: EmployeeAccountLink.find(link.id), user: signer, claims: claims)
    end

    def signing_arguments
      TenantScope.with_company(company.id) do
        service = signing_service
        identity = employee.attributes.slice(*EmployeeW4Signature::SIGNER_FIELDS)
          .merge("middle_initial" => employee.middle_name.to_s.first, "nonresident_alien" => false)
        draft = service.save_step!(step: "identity", year: 2026, draft_id: nil, entries: identity,
          ssn: "900-46-1111", payload_sha256: nil)
        id = draft.fetch(:id)
        { "filing" => { "filing_status" => "married" }, "jobs" => {}, "credits" => {}, "adjustments" => {},
          "exempt" => { "withholding_exempt" => false } }.each do |step, entries|
          draft = service.save_step!(step: step, year: 2026, draft_id: id, entries: entries, ssn: nil, payload_sha256: nil)
        end
        hash = draft.dig(:preview, :payload_sha256)
        service.save_step!(step: "review", year: 2026, draft_id: id, entries: {}, ssn: nil, payload_sha256: hash)
        confirmation = service.confirm!(draft_id: id, payload_sha256: hash)
        { draft_id: id, entries: confirmation.dig(:review, :entries), payload_sha256: hash,
          ceremony_id: confirmation.dig(:ceremony, :id), ceremony_digest: confirmation.dig(:ceremony, :digest),
          typed_name: employee.legal_name, ip_address: "192.0.2.80", user_agent: "Synthetic browser" }
      end
    end

    def sign_employee(arguments, &hold)
      Thread.current[:w4_before_signature_insert] = hold
      signing_service.sign!(**arguments)
    ensure
      Thread.current[:w4_before_signature_insert] = nil
    end

    it "accepts only one simultaneous signing of the same draft and removes the other PDF" do
      arguments = signing_arguments
      accepted, rejected = race(->(&hold) { sign_employee(arguments, &hold) }) do
        sign_employee(arguments)
      rescue W4EmployeeSigning::Error => error
        error
      end

      expect(rejected).to have_attributes(code: "w4_draft_changed")
      expect(uploaded.size).to eq(2)
      expect(EmployeeW4Signature.where(employee_id: employee.id).ids).to eq([ accepted.employee_w4_signature_id ])
      expect(EmployeeChangeRequest.w4.pending.where(employee_id: employee.id).ids).to eq([ accepted.id ])
      expect(EmployeeW4Draft.for_link(link)).not_to exist
      expect(stored.keys).to eq([ accepted.employee_w4_signature.pdf_storage_key ])
    end

    it "makes a racing staff apply recheck the old request after the new draft is signed" do
      original = sign("2026-06-20")
      effective_on = original.w4_timing.default_target.effective_on
      arguments = signing_arguments
      accepted, conflict = race(->(&hold) { sign_employee(arguments, &hold) }) do
        EmployeeChangeRequest.find(original.id).apply!(actor: admin, effective_on: effective_on)
      rescue W4ReviewDecision::Conflict => error
        error
      end

      expect(conflict.message).to include("replaced by a newer submission")
      expect(original.reload).to be_superseded
      expect(accepted.reload).to be_pending
      expect(accepted.supersedes_w4_request_id).to eq(original.id)
      expect(employee.employee_w4_elections).to be_empty
      expect(stored.keys).to eq([ accepted.employee_w4_signature.pdf_storage_key ])
    end
  end
end
