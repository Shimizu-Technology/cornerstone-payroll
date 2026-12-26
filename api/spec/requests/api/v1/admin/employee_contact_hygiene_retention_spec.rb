# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a PR B: staff's bulk clear of a
# shared placeholder email leaves the email of a worker on certified payroll
# that must still be kept (29 CFR 5.5(a)(3)) and clears the others.
# Synthetic data only.
RSpec.describe "Admin Employee Contact Hygiene with retained certified payroll", type: :request do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:project) { j2.fetch(:project) }
  let(:shared) { "front.desk@example.test" }
  let(:path) { "/api/v1/admin/employee_contact_hygiene/clear_shared_emails" }

  before do
    open_certified_switch!(company, admin)
    # A committed certified paycheck for the worker on the J2 project, and its weekly report.
    certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
    certified_calculate!(run, worker)
    certified_approve!(run, admin)
    run.update_columns(status: "committed", committed_at: Time.current)
    raw_certified_report!(company: company, project: project, actor: admin, week: run.start_date, pay_period: run)

    worker.update_columns(email: shared)
    EmployeePlaceholderEmail.create!(organization: company.organization, email: shared, marked_by: admin)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin)
    # Certified payroll runs only on demo companies today, and clearing shared
    # emails only on live clients, so the request treats this company as live:
    # the case this guard is for once certified payroll goes live.
    allow_any_instance_of(Company).to receive(:contained?).and_return(false)
  end

  def clear!(**extra)
    post path, headers: { "X-Company-Id" => company.id.to_s }, params: { company_id: company.id, email: shared, **extra }
  end

  def receipts
    AuditLog.where(company_id: company.id, action: "employee_contact_hygiene#clear_shared_emails").order(:id)
  end

  # An emailed W-4 link the worker got at the shared inbox, with an open session.
  def open_w4_link!
    TenantScope.with_company(company.id) do
      EmployeeW4Invite.create!(company: company, employee: worker, invited_by: admin, recipient_email: shared,
        token_digest: EmployeeW4Invite.digest_token(SecureRandom.urlsafe_base64(32)), status: "pending",
        expires_at: 14.days.from_now, exchange_session_digest: Digest::SHA256.hexdigest("session"),
        exchange_session_expires_at: 1.hour.from_now)
    end
  end

  # An app invite for the worker: emailed to the shared inbox, or a printed sign-up code staff hand over.
  def app_invite!(delivery)
    TenantScope.with_company(company.id) do
      EmployeeAccountLink.create!(company: company, employee: worker, status: "invited", invite_delivery: delivery,
        invite_email: delivery == "email" ? shared : nil, invite_expires_at: 7.days.from_now, invite_generation: 1,
        invite_token_digest: Digest::SHA256.hexdigest(SecureRandom.hex(16)),
        invite_code_digest: delivery == "code" ? Digest::SHA256.hexdigest(SecureRandom.hex(16)) : nil)
    end
  end

  def invite_closes
    AuditLog.where(action: "employee_links#invite_closed_by_email_change").count
  end

  it "closes an app invite emailed to the shared inbox once, and a retry closes and records nothing more" do
    link = app_invite!("email")

    clear!
    expect(response).to have_http_status(:ok), response.body
    expect(link.reload).to have_attributes(invite_token_digest: nil, invite_generation: 2)
    expect(link.invite_open?).to be(false)
    expect(invite_closes).to eq(1)
    expect(receipts.sole.metadata).to include("retained_access_closed_employee_ids" => [ worker.id ])

    expect { clear! }.not_to change(AuditLog, :count)
    expect(link.reload.invite_generation).to eq(2)
  end

  describe "close_links_only (the panel's Close shared-inbox links)" do
    it "closes what was emailed to the shared inbox, changes no email, and says so" do
      w4_link = open_w4_link!

      clear!(close_links_only: true)

      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["data"]).to include("cleared_count" => 0, "retained_employee_ids" => [ worker.id ],
        "retained_access_closed_employee_ids" => [ worker.id ])
      expect(response.parsed_body["message"]).to end_with("Links emailed to #{shared} were closed for 1 of them.")
      expect(w4_link.reload.status).to eq("revoked")
      expect(worker.reload.email).to eq(shared)
    end

    it "refuses with a 409 and changes nothing when a record can be cleared now (a hold released since the report)" do
      other = create(:employee, company: company, email: shared)
      w4_link = open_w4_link!

      expect { clear!(close_links_only: true) }.not_to change(AuditLog, :count)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "clearable_records_changed")
      expect(response.parsed_body["error"]).to match(/can now be cleared.*Refresh the report/)
      expect([ worker.reload.email, other.reload.email ]).to eq([ shared, shared ])
      expect(w4_link.reload.status).to eq("pending")
    end
  end

  it "leaves a printed sign-up code open: it never went to the shared inbox" do
    link = app_invite!("code")

    clear!
    expect(response).to have_http_status(:ok), response.body
    expect(link.reload).to have_attributes(invite_generation: 1, invite_code_digest: be_present)
    expect(link.invite_open?).to be(true)
    expect(invite_closes).to eq(0)
    expect(receipts.sole.metadata).to include("retained_access_closed_employee_ids" => [])
  end

  it "writes a receipt for another staff user's request even when nothing changed" do
    clear!
    other_admin = create(:user, company: company, organization: company.organization, role: "super_admin", name: "Second Admin")
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(other_admin)

    expect { clear! }.to change(receipts, :count).by(1)
    expect(receipts.last.user_id).to eq(other_admin.id)
    expect { clear! }.not_to change(AuditLog, :count)
  end

  it "counts kept workers for the report in one query, and runs none for a client with no certified payroll" do
    allow(DemoOutbound).to receive(:demo_target?).and_return(false)
    create(:employee, company: company, email: shared)
    report = -> { EmployeeContactHygiene::SharedEmailReport.new(actor: admin, organization_id: company.organization_id, company_id: company.id).call }
    holds = lambda do |&block|
      count = 0
      counter = ->(*, payload) { count += 1 if payload[:sql].include?(CertifiedPayroll::RetainedEmployee::HOLD_FUNCTION) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { TenantScope.with_company(company.id) { block.call } }
      count
    end

    entry = nil
    expect(holds.call { entry = report.call[:companies].sole[:emails].find { |row| row[:email] == shared } }).to eq(1)
    expect(entry).to include(total_count: 2, retained_count: 1)

    plain = create(:company, organization: company.organization)
    2.times { create(:employee, company: plain, email: shared) }
    plain_report = -> { EmployeeContactHygiene::SharedEmailReport.new(actor: admin, organization_id: company.organization_id, company_id: plain.id).call }
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].include?(CertifiedPayroll::RetainedEmployee::HOLD_FUNCTION) }
    plain_entry = nil
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      TenantScope.with_company(plain.id) { plain_entry = plain_report.call[:companies].sole[:emails].find { |row| row[:email] == shared } }
    end
    expect(count).to eq(0)
    expect(plain_entry).to include(total_count: 2, clearable: true, retained_count: 0)
  end

  it "reports the kept worker, clears the others, keeps the worker's email, closes what went to the shared inbox, and says why" do
    other = create(:employee, company: company, email: shared)
    w4_link = open_w4_link!
    # The report reads a demo company's placeholder marks as private; this one stands in for a live client.
    allow(DemoOutbound).to receive(:demo_target?).and_return(false)

    get "/api/v1/admin/employee_contact_hygiene/shared_emails", headers: { "X-Company-Id" => company.id.to_s }
    expect(response).to have_http_status(:ok), response.body
    entry = response.parsed_body["companies"].find { |row| row["company_id"] == company.id }["emails"].find { |row| row["email"] == shared }
    expect(entry).to include("total_count" => 2, "clearable" => true, "retained_count" => 1)

    clear!

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 1, "retained_employee_ids" => [ worker.id ])
    expect(response.parsed_body["message"]).to eq(
      "Cleared #{shared} from 1 employee record at #{company.name}. 1 employee on certified payroll that must be kept " \
      "(29 CFR 5.5(a)(3)) kept #{shared}; change their email to a real address instead of clearing it. " \
      "Links emailed to #{shared} were closed for 1 of them."
    )
    expect([ worker.reload.email, other.reload.email ]).to eq([ shared, nil ])
    expect(w4_link.reload).to have_attributes(status: "revoked", revoke_reason: "email_changed", exchange_session_digest: nil)
    expect(receipts.sole.metadata).to include("employee_ids" => [ other.id ], "retained_employee_ids" => [ worker.id ],
      "retained_access_closed_employee_ids" => [ worker.id ])
  end

  it "writes no second entry on a retry, and answers it without a 422 after the address is unmarked" do
    other = create(:employee, company: company, email: shared)
    clear!
    expect(other.reload.email).to be_nil

    expect { clear! }.not_to change(AuditLog, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 0, "retained_employee_ids" => [ worker.id ])
    expect(response.parsed_body["message"]).to eq(
      "No employee records at #{company.name} were changed. 1 employee on certified payroll that must be kept " \
      "(29 CFR 5.5(a)(3)) kept #{shared}; change their email to a real address instead of clearing it."
    )

    EmployeePlaceholderEmail.where(email: shared).delete_all
    expect { clear! }.not_to change(AuditLog, :count)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 0, "retained_employee_ids" => [ worker.id ])
    expect(worker.reload.email).to eq(shared)
  end

  it "records a first request that finds only kept workers, once" do
    w4_link = open_w4_link!

    expect { clear! }.to change(AuditLog, :count).by_at_least(1)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 0, "retained_employee_ids" => [ worker.id ])
    expect(receipts.sole.metadata).to include("employee_ids" => [], "retained_employee_ids" => [ worker.id ],
      "retained_access_closed_employee_ids" => [ worker.id ])
    expect(receipts.sole.user_id).to eq(admin.id)
    expect(w4_link.reload.status).to eq("revoked")

    expect { clear! }.not_to change(AuditLog, :count)
    expect(worker.reload.email).to eq(shared)
  end
end
