# frozen_string_literal: true

require "rails_helper"

# Which route a W-4 invite takes (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §3):
# an emailed W-4 link for a worker who doesn't use the employee app, the app
# for one who does.
RSpec.describe OnboardingForms::W4Delivery do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLinkHelpers
  include W4ReviewSpecHelpers

  let(:company) { create(:company, name: "Route Synthetic Co") }
  let(:staff) { create(:user, company: company, organization: company.organization, role: :org_admin, clerk_id: "user_w4_route_staff") }
  let(:employee) { create(:employee, company: company, first_name: "Rowan", last_name: "Synthetic", email: "route.worker@example.test") }
  let(:delivered) { [] }

  around { |example| travel_to(Time.utc(2026, 6, 20, 17, 45)) { example.run } }

  before do
    W4CeremonyVersion.create!(company: company, version: "synthetic-approved", text: W4EmployeeSigning::DRAFT_TEXT,
      status: "approved", approved_at: 1.day.ago, approval_reference: "Synthetic test approval")
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return("synthetic DRT answer")
    enable_w4_review!(company, staff)
    allow(W4LinkEmail).to receive(:deliver_invite) { |invite:, token:, **| delivered << [ invite.id, token ]; :sent }
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def send_one(worker = employee)
    in_company { OnboardingForms::W4Invite.call(employee: worker, actor: staff) }
  end

  def link_choice!(value)
    in_company { OnboardingFormSetting.for(company).tap { |setting| setting.update!(w4_link_delivery: value) } }
  end

  describe ".route_for" do
    it "sends a link to a worker without the app, when the company's link choice is on" do
      expect(in_company { described_class.route_for(employee) }).to eq(:link)
      expect(in_company { described_class.route_for(employee, link_enabled: false) }).to eq(:app)
    end

    it "keeps an active app user on the app while online W-4 signing is open there" do
      app_link = Struct.new(:active?).new(true)
      expect(in_company { described_class.route_for(employee, link: app_link, online_open: true) }).to eq(:app)
      expect(in_company { described_class.route_for(employee, link: app_link, online_open: false) }).to eq(:link)
      expect(in_company { described_class.route_for(employee, link: Struct.new(:active?).new(false), online_open: true) }).to eq(:link)
    end

    it "follows the company's link choice and the link gates" do
      link_choice!(false)
      expect(in_company { described_class.link_enabled?(company) }).to be(false)
      link_choice!(true)
      expect(in_company { described_class.link_enabled?(company) }).to be(true)
      allow(ENV).to receive(:[]).with(W4GoLiveGates::DRT_REFERENCE_ENV).and_return(nil)
      allow(ENV).to receive(:[]).with(W4GoLiveGates::AGENCY_POSITION_REFERENCE_ENV).and_return(nil)
      expect(in_company { described_class.link_enabled?(company) }).to be(false)
    end
  end

  describe "a W-4 invite to a worker who doesn't use the app" do
    it "emails a one-time link, recorded on the send, with no app invite" do
      expect(EmployeeLinks::Invite).not_to receive(:call)
      result = send_one

      invite = in_company { EmployeeW4Invite.sole }
      expect(result.send_record).to have_attributes(channel: "w4_link", status: "sent", employee_w4_invite_id: invite.id,
        employee_account_link_id: nil)
      expect(invite).to have_attributes(status: "pending", recipient_email: "route.worker@example.test", invited_by_id: staff.id)
      expect(delivered.size).to eq(1)
      expect(EmployeeW4Invite.digest_token(delivered.first.last)).to eq(invite.token_digest)
      expect(AuditLog.where(company_id: company.id).pluck(:metadata).to_s).not_to include(delivered.first.last)

      row = in_company { OnboardingForms::Tracker.new(company).row_for(employee.id, form: "w4") }
      expect(row.request_line).to eq("W-4 link sent Jun 21")
      expect(row.send_block).to be_nil
    end

    it "keeps the single-send cooldown and the daily cap" do
      send_one
      expect { send_one }.to raise_error(OnboardingForms::W4Invite::Refused, /Wait \d+ minutes? before sending again/)
      travel OnboardingForms::W4Invite::RESEND_COOLDOWN + 1.minute
      send_one
      expect(in_company { EmployeeW4Invite.order(:id).pluck(:status, :revoke_reason) }).to eq([ %w[revoked reissued], [ "pending", nil ] ])
    end

    it "falls back to the app route when the company's link choice is off" do
      link_choice!(false)
      expect { send_one }.to raise_error(OnboardingForms::W4Invite::Refused)
      expect(in_company { EmployeeW4Invite.count }).to eq(0)
      expect(delivered).to be_empty
    end

    it "sends the batch's links, and a cancel closes the links already sent" do
      other = create(:employee, company: company, first_name: "Avery", last_name: "Synthetic", email: "route.other@example.test")
      batch, = in_company do
        OnboardingForms::Batch.start!(company: company, actor: staff, employee_ids: [ employee.id, other.id ], request_key: SecureRandom.uuid)
      end
      first, second = batch.sends.order(:id).to_a
      # The job has sent the first link when the manager cancels.
      in_company { OnboardingForms::W4Invite.call(employee: Employee.find(first.employee_id), actor: staff, batch_send: first) }
      expect(first.reload).to have_attributes(channel: "w4_link", status: "sent")

      in_company { OnboardingForms::Batch.cancel!(batch: batch.reload, actor: staff) }
      invite = in_company { EmployeeW4Invite.find(first.employee_w4_invite_id) }
      expect(invite).to have_attributes(status: "revoked", revoke_reason: "cancelled", otp_session_digest: nil)
      expect(first.reload).to have_attributes(status: "revoked", message: "Link closed after the batch was cancelled")
      expect(second.reload.status).to eq("cancelled")
      expect(delivered.size).to eq(1)
    end

    it "closes on cancel only the links still open, and audits them" do
      other = create(:employee, company: company, first_name: "Avery", last_name: "Synthetic", email: "route.other@example.test")
      batch, = in_company do
        OnboardingForms::Batch.start!(company: company, actor: staff, employee_ids: [ employee.id, other.id ], request_key: SecureRandom.uuid)
      end
      first, second = batch.sends.order(:id).to_a
      [ first, second ].each do |send|
        in_company { OnboardingForms::W4Invite.call(employee: Employee.find(send.employee_id), actor: staff, batch_send: send) }
      end
      # The first worker's link was replaced by a newer one before the cancel.
      in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(first.employee_id), actor: staff)
        end
      end

      in_company { OnboardingForms::Batch.cancel!(batch: batch.reload, actor: staff) }
      expect(first.reload.status).to eq("sent")
      expect(second.reload).to have_attributes(status: "revoked", message: "Link closed after the batch was cancelled")
      audit = AuditLog.where(action: "employee_w4#links_closed").where("metadata ->> 'reason' = ?", "cancelled").sole
      expect(audit.metadata).to include("reason" => "cancelled", "invite_ids" => [ second.employee_w4_invite_id ])
    end

    it "settles a queued link send whose run stopped after recording its link, when the link closed before the cancel" do
      batch, = in_company do
        OnboardingForms::Batch.start!(company: company, actor: staff, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
      end
      send = batch.sends.sole
      # deliver_link committed the link on the send, then the process stopped
      # before the email and record!: the send is still queued.
      invite, = in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(employee.id), actor: staff)
        end
      end
      send.update_columns(channel: "w4_link", employee_w4_invite_id: invite.id)
      # The link was replaced before the manager cancelled.
      in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(employee.id), actor: staff)
        end
      end
      expect(in_company { invite.reload.status }).to eq("revoked")

      in_company { OnboardingForms::Batch.cancel!(batch: batch.reload, actor: staff) }
      expect(send.reload).to have_attributes(status: "cancelled", reason_code: "unconfirmed",
        message: OnboardingForms::Batch::CANCELLED_UNCONFIRMED, sent_at: nil)
    end

    it "lets a worker be picked for a bulk send again once a link that reached the wrong person is fixed" do
      send_one
      invite = in_company { EmployeeW4Invite.find(delivered.last.first) }
      session = W4LinkService.exchange!(invite: invite, token_digest: EmployeeW4Invite.digest_token(delivered.last.last))
      W4LinkService.report_misdirected!(invite: invite, exchange_digest: EmployeeW4Invite.digest_token(session))
      expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "recipient_reported")

      in_company { employee.update_columns(email: "route.fixed@example.test") }
      tracker = in_company { OnboardingForms::Tracker.new(company, staff: true) }
      row = tracker.row_for(employee.id, form: "w4")
      expect(row.open_request).to be_nil
      preview = in_company { OnboardingForms::Batch.preview(company: company, actor: staff, employee_ids: [ employee.id ]) }
      expect(preview[:recipients].map(&:employee_id)).to eq([ employee.id ])
      expect(preview[:excluded]).to be_empty
    end

    it "treats a link locked out by wrong codes as closed, not an open request" do
      send_one
      invite = in_company { EmployeeW4Invite.find(delivered.last.first) }
      in_company { invite.update_columns(otp_attempts: W4LinkRules::OTP_MAX_ATTEMPTS) }
      tracker = in_company { OnboardingForms::Tracker.new(company, staff: true) }
      row = tracker.row_for(employee.id, form: "w4")
      expect(row.open_request).to be_nil
      expect(row.request_line).to eq("W-4 link closed")
    end

    it "sends every link in a batch run" do
      other = create(:employee, company: company, first_name: "Avery", last_name: "Synthetic", email: "route.other@example.test")
      batch, = in_company do
        OnboardingForms::Batch.start!(company: company, actor: staff, employee_ids: [ employee.id, other.id ], request_key: SecureRandom.uuid)
      end
      in_company { OnboardingForms::Batch.process!(batch) }
      expect(batch.sends.reload.map { |send| [ send.channel, send.status ] }).to all(eq(%w[w4_link sent]))
      expect(delivered.size).to eq(2)
      expect(in_company { EmployeeW4Invite.where(status: "pending").count }).to eq(2)
    end
  end

  describe "a W-4 invite to an employee app user" do
    let(:worker) { create(:user, role: :portal_employee, organization: company.organization, company: company, clerk_id: "user_w4_route_worker") }

    before do
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true,
        options: { "employee_portal" => { "features" => { "tax_forms" => true, "w4_requests" => true } } }
      )
      activate_employee_app!(company)
      allow(MfaPolicy).to receive(:enabled?).and_return(true)
      allow(OnboardingForms::W4RequestEmail).to receive(:deliver).and_return(:sent)
    end

    it "keeps the app route and closes any W-4 link still open" do
      issued, = in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(employee.id), actor: staff)
        end
      end
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active")

      result = send_one
      expect(result.send_record).to have_attributes(channel: "app_request", employee_w4_invite_id: nil)
      expect(in_company { issued.reload }).to have_attributes(status: "revoked", revoke_reason: "app_route")
      expect(delivered).to be_empty
    end

    it "leaves a queued send alone once another run recorded a W-4 link on it, with no app email" do
      batch, = in_company do
        OnboardingForms::Batch.start!(company: company, actor: staff, employee_ids: [ employee.id ], request_key: SecureRandom.uuid)
      end
      send = batch.sends.sole
      # A duplicate job's deliver_link committed the link, then the worker
      # became an app user, so this run routes to the app.
      invite, = in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(employee.id), actor: staff)
        end
      end
      send.update_columns(channel: "w4_link", employee_w4_invite_id: invite.id)
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active")

      in_company { OnboardingForms::W4Invite.call(employee: Employee.find(employee.id), actor: staff, batch_send: send) }
      expect(send.reload).to have_attributes(status: "queued", channel: "w4_link", employee_w4_invite_id: invite.id,
        employee_account_link_id: nil)
      expect(in_company { invite.reload }).to be_pending
      expect(OnboardingForms::W4RequestEmail).not_to have_received(:deliver)
    end

    it "takes the app route when the worker's app login activated after the link route was chosen" do
      EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active")
      # route_for ran before the activation committed and chose the link.
      allow(OnboardingForms::W4Delivery).to receive(:route_for).and_return(:link)

      result = send_one
      expect(result.send_record).to have_attributes(channel: "app_request", employee_w4_invite_id: nil)
      expect(in_company { EmployeeW4Invite.where(employee_id: employee.id).count }).to eq(0)
      expect(delivered).to be_empty
      expect(OnboardingForms::W4RequestEmail).to have_received(:deliver)
    end

    it "closes open W-4 links when an app login activates or is claimed" do
      issued, = in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          W4LinkService.issue!(employee: Employee.lock("FOR NO KEY UPDATE").find(employee.id), actor: staff)
        end
      end
      in_company do
        Employee.transaction do
          EmployeeLinks.lock_company!(company.id)
          locked = Employee.lock("FOR NO KEY UPDATE").find(employee.id)
          expect(OnboardingForms::W4Request).to receive(:online_open?).with(company).and_return(false)
          expect(W4Routes.close_for_app_login!(locked, actor: worker)).to eq([])
          expect(issued.reload).to be_pending
          allow(OnboardingForms::W4Request).to receive(:online_open?).and_call_original
          expect(W4Routes.close_for_app_login!(locked, actor: worker).map(&:id)).to eq([ issued.id ])
        end
      end
      expect(in_company { issued.reload }).to have_attributes(status: "revoked", revoke_reason: "app_route", revoked_by_id: worker.id)
    end
  end
end
