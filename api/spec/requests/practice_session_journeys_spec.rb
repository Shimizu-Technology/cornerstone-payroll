# frozen_string_literal: true

require "rails_helper"

# Whole tasks done while practicing, with no sign-in code asked anywhere, and
# what they leave behind: the activity log names both people, emails stay
# inside the demo, and another company's rows can't be read or written.
RSpec.describe "Work done while practicing", :portal_notifications, type: :request do
  include PracticeSessionHelpers
  include W9SpecHelpers
  include EnforcedRlsHelpers
  include ActiveJob::TestHelper

  let(:connection) { ActiveRecord::Base.connection }
  let(:session) { PracticeSession.order(:id).last }

  before do
    allow_any_instance_of(R2StorageService).to receive(:upload)
    allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private)
  end

  def practice_logs(action = nil)
    logs = AuditLog.where(practice_session_id: session.id).order(:id)
    action ? logs.where(action: action) : logs
  end

  def expect_every_entry_to_name_both(person)
    expect(practice_logs.pluck(:real_user_id).uniq).to eq([ root.id ])
    expect(AuditLog.where("created_at >= ?", session.created_at).where(user_id: person.id, practice_session_id: nil)).to be_empty
  end

  it "lets a manager send a file and approve a payroll" do
    ensure_verified_test_tax_years(2024)
    preparer = create(:user, role: :manager, organization: organization, company: real_company, clerk_id: "user_practice_preparer")
    CompanyAssignment.create!(user: preparer, company: demo)
    period = create(:pay_period, :calculated, company: demo)
    create(:payroll_item, company: demo, employee: create(:employee, company: demo), pay_period: period, gross_pay: 1_200, net_pay: 1_100)
    PayrollReview::RevisionService.new(pay_period: period, actor: preparer).issue!
    post "/api/v1/admin/pay_periods/#{period.id}/approve", headers: staff_headers(preparer, fva: [ 0, 0 ])
    expect(response).to have_http_status(:ok), response.body

    pass = practice_pass
    post "/api/v1/client/documents", headers: as_manager(pass),
      params: { title: "Hours", category: "payroll_source", file: portal_upload("hours.csv", "a,b\n", "text/csv") }
    expect(response).to have_http_status(:created), response.body
    expect(ClientDocument.find(response.parsed_body.fetch("data").sole.fetch("id"))).to have_attributes(company_id: demo.id, uploaded_by_id: manager.id)

    review = period.payroll_review_packages.current.first!
    post "/api/v1/client/pay_periods/#{period.id}/approve_review", headers: as_manager(pass),
      params: { revision_id: review.id, acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, notes: "Practiced" }, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(review.reload).to have_attributes(status: "approved", approved_by_id: manager.id)

    upload = practice_logs("client_documents#create").sole
    expect(upload).to have_attributes(user_id: manager.id, real_user_id: root.id, company_id: demo.id)
    expect_every_entry_to_name_both(manager)
  end

  it "lets a contractor sign a W-9" do
    stub_w9_fingerprint_key!
    ceremony = create_approved_w9_ceremony!
    TenantScope.with_company(demo.id) { enable_w9_digital!(demo, root) }
    pass = practice_pass(employee)
    entries = synthetic_w9_entries("tin" => W9SpecHelpers::DEMO_SYNTHETIC_SSN, "line1_name" => "Tomas Example")

    post "/api/v1/employee/w9/preview", params: { w9: entries }, headers: as_worker(pass), as: :json
    expect(response).to have_http_status(:ok), response.body
    reviewed = response.parsed_body.fetch("data").slice("payload_sha256", "preview_token")
    sign = { w9: entries, typed_name: "Tomas Example", ceremony_version_id: ceremony.id }.merge(reviewed)

    # What was reviewed in one practice session can't be signed in another.
    post "/api/v1/employee/w9/sign", params: sign, headers: as_worker(practice_pass(employee)), as: :json
    expect(response).to have_http_status(:conflict)

    post "/api/v1/employee/w9/sign", params: sign, headers: as_worker(pass), as: :json
    expect(response).to have_http_status(:created), response.body
    expect(practice_or_earlier_logs.pluck(:real_user_id).uniq).to eq([ root.id ])
  end

  def practice_or_earlier_logs
    AuditLog.where(practice_session_id: PracticeSession.where(staff_user: root).ids)
  end

  it "lets a worker change their time clock PIN" do
    sam = create(:employee, company: demo, department: nil, first_name: "Sam", last_name: "Example", email: "sam@example.test")
    sam_user = create(:user, role: :portal_employee, organization: organization, company: demo, email: "sam@example.test", clerk_id: "user_practice_sam")
    sam_link = EmployeeAccountLink.create!(user: sam_user, company: demo, employee: sam, status: "active")
    allowed = ->(_locked) { root }
    TenantScope.with_company(demo.id) do
      ModuleSwitch.turn_on_for_demo!(demo, Timekeeping::PhoneClock::SWITCH_KEY, actor: root, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      site = assignments.create_site!(company: demo, params: { name: "Harbor Yard", code: "HY" }, authorize: allowed)[:id]
      assignments.assign_worker!(company: demo, employee_id: sam.id, params: { site_ids: [ site ], primary_site_id: site }, authorize: allowed)
      KioskSpecHelpers.use_worker_code_and_pin!(demo, actor: root)
      Timekeeping::Kiosk.new.configure_worker_credential!(company: demo, employee_id: sam.id, worker_code: "1101", pin: "2468", authorize: allowed)
    end
    change = lambda do |headers|
      patch "/api/v1/employee/kiosk_pin", params: { pin: "7391", pin_confirmation: "7391" }, headers: headers, as: :json
    end

    # The worker's own stale sign-in is still asked to confirm; a practice one isn't.
    change.call(staff_headers(sam_user, azp: employee_site, fva: [ 30, 30 ]).merge("Origin" => employee_site, "X-Employee-Link-Id" => sam_link.id.to_s))
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.dig("clerk_error", "reason")).to eq("reverification-error")

    change.call(as_worker(practice_pass(sam), link_id: sam_link.id))
    expect(response).to have_http_status(:ok), response.body
    expect_every_entry_to_name_both(sam_user)
    expect(practice_logs.count).to be >= 1
  end

  describe "the activity log" do
    it "reads back both people to the firm, and only 'practice' to anyone else" do
      pass = practice_pass
      post "/api/v1/client/documents", headers: as_manager(pass),
        params: { title: "Hours", category: "payroll_source", file: portal_upload("hours.csv", "a,b\n", "text/csv") }
      entry = practice_logs("client_documents#create").sole
      expect(AuditLogPresenter.new(entry, staff_view: true).headline).to start_with("Marisol Example (practice, by Rae Root)")
      expect(AuditLogPresenter.new(entry).headline).to start_with("Marisol Example (practice)")
      expect(AuditLogPresenter.new(entry).headline).not_to include("Rae Root")

      get "/api/v1/admin/audit_logs", headers: staff_headers(fva: [ 0, 0 ]), params: { company_id: demo.id }
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body.fetch("data").find { |log| log["id"] == entry.id }
      expect(row).to include("practice_session_id" => session.id, "practiced_by" => "Rae Root")
      expect(response.body).to include("Marisol Example (practice, by Rae Root)")

      started = practice_start_entry
      expect(started).to have_attributes(user_id: root.id, subject_name: "Marisol Example", company_id: demo.id, event_category: "security")
      expect(AuditLogPresenter.new(started, staff_view: true).headline).to eq("Rae Root started practicing as Marisol Example")
    end

    it "loads the super admins of a page of entries at once" do
      practice_pass
      count = lambda do |path, params|
        loads = 0
        counter = ->(*, payload) { loads += 1 if payload[:name] == "User Load" }
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
          get path, headers: staff_headers(fva: [ 0, 0 ]), params: params
        end
        expect(response).to have_http_status(:ok), response.body
        expect(response.body).to include("practice, by Rae Root")
        loads
      end
      entry = lambda do
        staff = create(:user, role: :super_admin, organization: organization, company: real_company, name: "Rae Root")
        AuditLog.create!(company: demo, user: manager, action: "employees#update", record_type: "Employee", record_id: employee.id,
          practice_session_id: session.id, real_user_id: staff.id)
      end
      lists = [ [ "/api/v1/admin/audit_logs", { company_id: demo.id } ], [ "/api/v1/admin/audit_logs/export", { company_id: demo.id } ],
        [ "/api/v1/admin/record_activities/employees/#{employee.id}", {} ] ]
      entry.call
      # The first request also records the sign-in.
      count.call(*lists.first)
      before = lists.map { |list| count.call(*list) }
      3.times { entry.call }
      expect(lists.map { |list| count.call(*list) }).to eq(before)
    end

    def practice_start_entry
      AuditLog.where(action: "practice_session#started", record_id: session.id).sole
    end

    it "marks entries written directly, and by a job the session started" do
      practice_pass
      stub_const("PracticeLogJob", Class.new(ApplicationJob) do
        self.rls_mode = :company
        def perform(company_id) = AuditLog.create!(company_id: company_id, action: "practice_spec#job", record_type: "companies")
      end)
      queued = Current.set(practice_session: session, user: manager, request_id: "req-practice") do
        AuditLog.create!(company: demo, user: manager, action: "practice_spec#direct", record_type: "companies")
        PracticeLogJob.new(demo.id).serialize
      end
      ActiveJob::Base.execute(JSON.parse(queued.to_json))

      expect(practice_logs("practice_spec#direct").sole.real_user_id).to eq(root.id)
      expect(practice_logs("practice_spec#job").sole.real_user_id).to eq(root.id)
      AuditLog.create!(company: demo, user: manager, action: "practice_spec#after", record_type: "companies")
      expect(AuditLog.find_by!(action: "practice_spec#after")).to have_attributes(practice_session_id: nil, real_user_id: nil)
    end
  end

  it "keeps emails inside the demo, as for anyone signed in there" do
    unlisted = create(:employee, company: demo, department: nil, first_name: "Una", last_name: "Listed", email: "una@real-address.test")
    with_portal_email do
      perform_enqueued_jobs do
        post "/api/v1/client/employees/#{unlisted.id}/employee_app/invite", params: { delivery: "email" }, headers: as_manager(practice_pass), as: :json
      end
      expect(response.status).to be_in([ 403, 409, 422 ]), response.body
      expect(captured_portal_emails.flat_map { |email| email[:to] }).not_to include("una@real-address.test")
    end
    expect(clerk_invitations).to be_empty
  end

  it "can't read or write another company's rows, under the real database role" do
    stranger = create(:employee, company: real_company, department: nil, first_name: "Real", last_name: "Person")
    allow(EmployeeAppSwitch::Enforcement).to receive(:current_process_guarded?).and_return(true)
    enforce_as_runtime_role!
    pass = practice_pass
    get "/api/v1/client/employees", headers: as_manager(pass)
    expect(response).to have_http_status(:ok), response.body
    expect(response.body).to include("Tomas")
    expect(response.body).not_to include("Real")
    get "/api/v1/client/employees/#{stranger.id}", headers: as_manager(pass)
    expect(response).to have_http_status(:not_found)
    patch "/api/v1/client/employees/#{stranger.id}", params: { employee: { first_name: "Changed" } }, headers: as_manager(pass), as: :json
    expect(response.status).to be_in([ 403, 404 ])

    # Pages that read across companies, and a save outside the client site.
    %w[companies auth/me].each do |path|
      get "/api/v1/#{path}", headers: as_manager(pass)
      expect(response).to have_http_status(:ok), response.body
      expect(response.body).not_to include(real_company.name)
    end
    get "/api/v1/notification_settings", headers: as_manager(pass)
    key = response.parsed_body.dig("data", "categories").first.fetch("key")
    patch "/api/v1/notification_settings", params: { preferences: { key => "off" } }, headers: as_manager(pass), as: :json
    expect(response).to have_http_status(:ok), response.body
    saved = TenantScope.with_company(demo.id) { AuditLog.find_by!(action: "notification_settings#update", user_id: manager.id) }
    expect(saved).to have_attributes(company_id: demo.id, organization_id: organization.id, real_user_id: root.id)
    get "/api/v1/employee/links", headers: as_worker(practice_pass(employee)).except("X-Employee-Link-Id")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["links"].pluck("id")).to eq([ link.id ])

    TenantScope.with_company(real_company.id) do
      expect(Employee.find(stranger.id).first_name).to eq("Real")
      expect(PracticeSession.count).to eq(0)
      expect { PracticeSession.transaction(requires_new: true) { PracticeSession.insert!(PracticeSession.new(company_id: demo.id,
        staff_user_id: root.id, target_user_id: manager.id, token_digest: "a" * 64, expires_at: 1.hour.from_now, created_at: Time.current,
        updated_at: Time.current).attributes.except("id")) } }.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
  end
end
