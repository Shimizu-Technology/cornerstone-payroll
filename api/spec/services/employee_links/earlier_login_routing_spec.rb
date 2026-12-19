# frozen_string_literal: true

require "rails_helper"

# A person who already had an employee app login keeps it. Ending their
# access and changing the email on file doesn't open a new identity: a new
# invite goes back to that earlier login, in any role, ahead of the M4-3
# email guard (EmployeeLinks::Invite#route_login). And the change itself is
# told to the previous email on file and to the login's own email
# (EmployeeLinks::EmailChange).
RSpec.describe "Employee app invites for a person with an earlier login", type: :request do
  include EmployeeLinkHelpers

  let(:company) { create(:company) }
  let(:staff) { create(:user, role: :admin, company: company, clerk_id: "user_routing_staff") }
  let(:manager) do
    create(:user, role: :client, company: company, name: "Casey Manager", email: "casey.manager@example.net",
      clerk_id: "user_routing_manager").tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Drew", last_name: "Lopez", email: "drew@example.net",
      date_of_birth: Date.new(1991, 3, 4))
  end

  before { enable_employee_app!(company) }

  # A login that signed up for or claimed this record, whose access then ended.
  def earlier_login!(role:, email: "drew@example.net", name: "Drew Lopez", status: "revoked", record: employee,
    clerk_id: "user_earlier_#{role}")
    login = create(:user, role: role, company: company, email: email, name: name, clerk_id: clerk_id,
      invitation_status: "accepted")
    login.update_columns(active: false, deactivation_reason: "last_employee_link_closed", deactivated_at: 1.day.ago) if role == :portal_employee
    as_staff_in(company) do
      EmployeeAccountLink.create!(employee: record, company: company, user: login, status: status, activated_at: 2.days.ago)
    end
    login
  end

  def routing_audits(action)
    AuditLog.where(record_type: "employees", record_id: employee.id, action: "employee_links##{action}")
  end

  describe "routing a new invite" do
    it "refuses an emailed invite to a fresh address the earlier employee-only login couldn't finish, and routes a staff code to it" do
      login = earlier_login!(role: :portal_employee)
      employee.update!(email: "new.address@example.net")

      expect { invite!(employee, actor: manager) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)
      expect(EmployeeAccountLink.where(employee: employee, status: "invited")).to be_empty
      expect(routing_audits("invite_refused_earlier_login").sole).to have_attributes(user_id: manager.id, event_category: "security")
      expect(routing_audits("invite_refused_earlier_login").sole.metadata)
        .to include("reason" => "email_cant_finish", "earlier_login_ids" => [ login.id ], "delivery" => "email")

      invite = invite!(employee.reload, actor: staff, delivery: "code")

      expect(invite).to have_attributes(path: "reactivate")
      expect(invite.link.claim_user_id).to eq(login.id)
      expect(routing_audits("invite_kept_earlier_login").sole).to have_attributes(user_id: staff.id, event_category: "security")
      expect(routing_audits("invite_kept_earlier_login").sole.metadata)
        .to include("routed_login_id" => login.id, "earlier_login_ids" => [ login.id ], "delivery" => "code")
    end

    %i[client time_supervisor accountant].each do |role|
      it "keeps a new invite on an earlier #{role} login instead of opening a new sign-up" do
        login = earlier_login!(role: role)
        employee.update!(email: "new.address@example.net")

        expect { invite!(employee, actor: manager) }
          .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)
        expect { invite!(employee.reload, actor: staff) }
          .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_STAFF)
        invite = invite!(employee.reload, actor: staff, delivery: "code")

        expect(invite).to have_attributes(path: "claim")
        expect(invite.link.claim_user_id).to eq(login.id)
        expect(routing_audits("invite_kept_earlier_login").sole.metadata).to include("routed_login_id" => login.id)
      end
    end

    it "refuses an emailed invite routed to an earlier phone login, which takes a staff code" do
      login = earlier_login!(role: :portal_employee, email: "drew.phone@example.net")
      login.update_columns(email: nil, sign_in_phone_e164: "+16715550123")
      employee.update!(email: "new.address@example.net")

      expect { invite!(employee, actor: staff) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_STAFF)
      expect(invite!(employee.reload, actor: staff, delivery: "code").link.claim_user_id).to eq(login.id)
    end

    it "routes a printed code to the earlier login too" do
      login = earlier_login!(role: :client)

      invite = invite!(employee, actor: staff, delivery: "code")

      expect(invite).to have_attributes(path: "claim")
      expect(invite.link.claim_user_id).to eq(login.id)
    end

    it "refuses an email that belongs to a different login, even one the manager confirms as their own, and keeps the audit" do
      login = earlier_login!(role: :portal_employee)
      employee.update_columns(first_name: "Casey", last_name: "Manager", email: "casey.manager@example.net")

      expect { invite!(employee, actor: manager, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::DIFFERENT_LOGIN)

      expect(EmployeeAccountLink.where(employee: employee, status: "invited")).to be_empty
      refusal = routing_audits("invite_refused_earlier_login").sole
      expect(refusal).to have_attributes(user_id: manager.id, event_category: "security")
      expect(refusal.metadata).to include("reason" => "different_login", "matched_login_id" => manager.id,
        "earlier_login_ids" => [ login.id ])
    end

    it "lets Cornerstone staff route to a different login they confirm as the same person, and audits it" do
      earlier_login!(role: :portal_employee)
      other = create(:user, role: :client, company: company, name: "Drew Lopez", email: "drew.work@example.net",
        clerk_id: "user_drew_work", invitation_status: "accepted")
      employee.update!(email: "drew.work@example.net")

      expect { invite!(employee, actor: staff) }.to raise_error(EmployeeLinks::Error, /confirm this is the same person/)
      invite = invite!(employee, actor: staff, confirm_same_person_email: true)

      expect(invite).to have_attributes(path: "claim")
      expect(invite.link.claim_user_id).to eq(other.id)
      expect(routing_audits("invite_routed_to_staff_confirmed_login").sole)
        .to have_attributes(user_id: staff.id)
    end

    it "lets staff invite at an earlier login's own address once they confirm it, as before" do
      login = earlier_login!(role: :client, email: "drew.work@example.net")
      employee.update!(email: "drew.work@example.net")

      expect { invite!(employee, actor: staff) }.to raise_error(EmployeeLinks::Error, /confirm this is the same person/)
      invite = invite!(employee, actor: staff, confirm_same_person_email: true)

      expect(invite.link.claim_user_id).to eq(login.id)
      expect(routing_audits("invite_kept_earlier_login").sole.metadata).to include("routed_login_id" => login.id)
    end

    it "leaves a manager's invite at another person's earlier login address to staff, as before, and audits it" do
      login = earlier_login!(role: :client, email: "drew.work@example.net")
      employee.update!(email: "drew.work@example.net")

      expect { invite!(employee, actor: manager, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR)
      expect(routing_audits("invite_refused_earlier_login").sole.metadata)
        .to include("reason" => "earlier_login_address", "matched_login_id" => login.id)
    end

    it "lets a manager re-attach their own earlier login once they confirm it" do
      manager.update_columns(name: "Drew Lopez")
      employee.update_columns(email: manager.email)
      as_staff_in(company) do
        EmployeeAccountLink.create!(employee: employee, company: company, user: manager, status: "revoked", activated_at: 2.days.ago)
      end

      invite = invite!(employee, actor: manager, confirm_same_person_email: true)

      expect(invite).to have_attributes(path: "claim")
      expect(invite.link.claim_user_id).to eq(manager.id)
    end

    it "keeps the email check's own refusal for a manager's own email, audited, and refuses it once confirmed" do
      login = earlier_login!(role: :portal_employee)
      employee.update_columns(first_name: "Casey", last_name: "Manager", email: "casey.manager@example.net")

      expect { invite!(employee, actor: manager) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, /This is your own payroll login email/)
      expect { invite!(employee.reload, actor: manager, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::DIFFERENT_LOGIN)
      expect(routing_audits("invite_refused_earlier_login").map(&:metadata))
        .to all(include("matched_login_id" => manager.id, "earlier_login_ids" => [ login.id ]))
      expect(routing_audits("invite_refused_earlier_login").count).to eq(2)
    end

    it "leaves a login from another organization out of the refusal audit" do
      login = earlier_login!(role: :portal_employee)
      elsewhere = create(:company)
      create(:user, role: :client, company: elsewhere, name: "Drew Lopez", email: "drew.elsewhere@example.net",
        clerk_id: "user_drew_elsewhere", invitation_status: "accepted")
      employee.update_columns(email: "drew.elsewhere@example.net")

      expect { invite!(employee, actor: manager, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused)

      refusal = routing_audits("invite_refused_earlier_login").sole
      expect(refusal.metadata).to include("earlier_login_ids" => [ login.id ])
      expect(refusal.metadata).not_to have_key("matched_login_id")
    end

    it "never lets staff confirm their own login onto a person who had another" do
      earlier_login!(role: :portal_employee)
      staff.update_columns(name: "Drew Lopez")
      employee.update_columns(email: staff.email)

      expect { invite!(employee, actor: staff, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::DIFFERENT_LOGIN_OWN)
    end

    it "refuses a different login that can't sign in, even when staff confirm it" do
      earlier_login!(role: :portal_employee)
      create(:user, role: :client, company: company, name: "Drew Lopez", email: "drew.work@example.net",
        clerk_id: "user_drew_closed", invitation_status: "accepted", active: false)
      employee.update_columns(email: "drew.work@example.net")

      expect { invite!(employee, actor: staff, confirm_same_person_email: true) }.to raise_error(EmployeeLinks::Error)
      expect(EmployeeAccountLink.where(employee: employee, status: "invited")).to be_empty
      expect(routing_audits("invite_kept_earlier_login")).to be_empty
    end

    it "keeps a staff-confirmed login when staff resend the invite as a printed code" do
      earlier_login!(role: :portal_employee)
      other = create(:user, role: :client, company: company, name: "Drew Lopez", email: "drew.work@example.net",
        clerk_id: "user_drew_work", invitation_status: "accepted")
      employee.update!(email: "drew.work@example.net")
      invite = invite!(employee, actor: staff, confirm_same_person_email: true)

      resent = as_staff_in(company) { EmployeeLinks::Resend.call(link: invite.link, actor: staff, delivery: "code") }

      expect(resent.link.reload.claim_user_id).to eq(other.id)
    end

    it "sends a new invite to the most recently linked of several earlier logins" do
      older = earlier_login!(role: :portal_employee)
      newer = earlier_login!(role: :client, email: "drew.work@example.net")
      employee.update!(email: "new.address@example.net")

      invite = invite!(employee, actor: staff, delivery: "code")

      expect(invite.link.claim_user_id).to eq(newer.id)
      expect(routing_audits("invite_kept_earlier_login").sole.metadata["earlier_login_ids"]).to eq([ newer.id, older.id ])
    end

    it "finds an earlier login across several replaced records (W-2 to 1099 and back)" do
      first = create(:employee, company: company, first_name: "Drew", last_name: "Lopez", email: "drew@example.net",
        date_of_birth: Date.new(1991, 3, 4), status: "terminated")
      middle = create(:employee, :contractor, company: company, first_name: "Drew", last_name: "Lopez",
        email: "drew@example.net", date_of_birth: Date.new(1991, 3, 4), status: "terminated")
      middle.update_columns(previous_employee_id: first.id)
      employee.update_columns(previous_employee_id: middle.id)
      login = earlier_login!(role: :portal_employee, record: first)

      employee.update!(email: "casey.manager@example.net")
      expect(EmployeeEmailChangeNotice.where(employee: employee).pluck(:recipient_email)).to eq([ "drew@example.net" ])

      expect { invite!(employee.reload, actor: manager, confirm_same_person_email: true) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused)
      # A fresh read, as the next request would make.
      employee.reload.update!(email: "new.address@example.net")
      expect { invite!(employee, actor: manager) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EMAIL_CANT_FINISH_CLIENT)
      invite = invite!(employee.reload, actor: staff, delivery: "code")
      expect(invite).to have_attributes(path: "reactivate")
      expect(invite.link.claim_user_id).to eq(login.id)
      expect(EmployeeLinks::Reactivate.eligible_login?(login, employee)).to be(true)
    end

    it "follows replaced records only within the same company" do
      outside = create(:employee, email: "drew@example.net", date_of_birth: Date.new(1991, 3, 4))
      employee.update_columns(previous_employee_id: outside.id)

      expect(EmployeeLinks.record_chain_ids(employee)).to eq([ employee.id ])
    end

    it "keeps the email check's address refusals and their messages" do
      earlier_login!(role: :portal_employee)
      EmployeePlaceholderEmail.create!(organization: company.organization, email: "casey.manager@example.net", marked_by: staff)
      employee.update_columns(email: "casey.manager@example.net")

      expect { invite!(employee, actor: manager) }.to raise_error(EmployeeLinks::Error, /placeholder/)
    end

    it "still refuses when an earlier employee-only login was deactivated by an admin, even with another earlier login on" do
      closed = earlier_login!(role: :portal_employee)
      closed.update_columns(deactivation_reason: "deactivated")
      earlier_login!(role: :client, email: "drew.work@example.net")
      employee.update!(email: "new.address@example.net")

      [ [ manager, "email" ], [ staff, "email" ], [ staff, "code" ] ].each do |actor, delivery|
        expect { invite!(employee.reload, actor: actor, delivery: delivery) }
          .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EARLIER_LOGIN_CLOSED)
      end
    end

    it "keeps a refusal's audit when an outer transaction rolls back and the caller records it again" do
      earlier_login!(role: :portal_employee)
      employee.update_columns(email: "casey.manager@example.net")
      error = nil

      ApplicationRecord.transaction(requires_new: true) do
        invite!(employee, actor: manager)
      rescue EmployeeLinks::Invite::EarlierLoginRefused => refused
        error = refused
        raise ActiveRecord::Rollback
      end
      expect(routing_audits("invite_refused_earlier_login")).to be_empty

      error.record_audit!
      error.record_audit!
      expect(routing_audits("invite_refused_earlier_login").count).to eq(1)
    end

    it "refuses a manager's invite when every earlier login was deactivated by an admin" do
      login = earlier_login!(role: :client)
      login.update_columns(active: false, deactivation_reason: "deactivated", deactivated_at: 1.hour.ago)
      employee.update!(email: "new.address@example.net")

      expect { invite!(employee, actor: manager) }
        .to raise_error(EmployeeLinks::Invite::EarlierLoginRefused, EmployeeLinks::Invite::EARLIER_LOGIN_CLOSED_CLIENT)
      expect(routing_audits("invite_refused_earlier_login").sole.metadata).to include("reason" => "earlier_login_deactivated")
    end

    it "lets staff start a new sign-up when the only earlier login is a deactivated client or staff login" do
      login = earlier_login!(role: :client)
      login.update_columns(active: false, deactivation_reason: "deactivated", deactivated_at: 1.hour.ago)
      employee.update!(email: "new.address@example.net")

      invite = invite!(employee, actor: staff)

      expect(invite).to have_attributes(path: "sign_up")
      expect(invite.link.claim_user_id).to be_nil
      expect(routing_audits("invite_new_sign_up_by_staff").sole).to have_attributes(user_id: staff.id)
    end

    it "keeps an admin-deactivated employee-only login's rule for staff: reactivate it under Users first" do
      login = earlier_login!(role: :portal_employee)
      login.update_columns(deactivation_reason: "deactivated")
      employee.update!(email: "new.address@example.net")

      expect { invite!(employee, actor: staff) }
        .to raise_error(EmployeeLinks::Error, EmployeeLinks::Invite::EARLIER_LOGIN_CLOSED)
    end

    it "keeps the first invite and an invite after an unfinished sign-up on the new sign-up path, with no routing audit" do
      expect(invite!(employee, actor: manager)).to have_attributes(path: "sign_up")

      other = create(:employee, company: company, email: "kai@example.net", date_of_birth: Date.new(1992, 2, 3))
      pending = create(:user, role: :portal_employee, company: company, email: "kai.unfinished@example.net", invitation_status: "pending")
      as_staff_in(company) { EmployeeAccountLink.create!(employee: other, company: company, user: pending, status: "revoked") }
      expect(invite!(other, actor: manager)).to have_attributes(path: "sign_up")

      expect(AuditLog.where("action LIKE 'employee_links#invite_%_login'")).to be_empty
    end
  end

  describe "the notice when the email changes" do
    def notices
      EmployeeEmailChangeNotice.where(employee: employee).order(:id)
    end

    it "tells the previous email on file even when the person's access already ended" do
      earlier_login!(role: :portal_employee)

      employee.update!(email: "new.address@example.net")

      expect(notices.pluck(:recipient_email)).to eq([ "drew@example.net" ])
      expect(AuditLog.where(action: "employee_links#contact_email_changed").sole.metadata)
        .to include("from_email" => "drew@example.net", "notified" => [ "previous_email" ])
    end

    it "also tells the login's own email when it differs from the previous email on file" do
      earlier_login!(role: :client, email: "drew.login@example.net")

      employee.update!(email: "new.address@example.net")

      expect(notices.pluck(:recipient_email)).to eq(%w[drew@example.net drew.login@example.net])
      expect(notices.pluck(:change_id).uniq.size).to eq(2)
      expect(AuditLog.where(action: "employee_links#contact_email_changed").sole.metadata["notified"])
        .to eq(%w[previous_email login_email])
    end

    it "never sends a notice to the new address, and sends each address once" do
      earlier_login!(role: :client, email: "drew.login@example.net")

      employee.update!(email: "Drew.Login@example.net")

      expect(notices.pluck(:recipient_email)).to eq([ "drew@example.net" ])
    end

    it "tells the earlier login on the record this one replaced (a W-2/1099 change)" do
      earlier = create(:employee, :contractor, company: company, first_name: "Drew", last_name: "Lopez", email: "drew@example.net",
        date_of_birth: Date.new(1991, 3, 4), status: "terminated")
      login = create(:user, role: :client, company: company, email: "drew.login@example.net", name: "Drew Lopez",
        clerk_id: "user_replaced_record", invitation_status: "accepted")
      as_staff_in(company) do
        EmployeeAccountLink.create!(employee: earlier, company: company, user: login, status: "revoked", activated_at: 1.year.ago)
      end
      employee.update_columns(previous_employee_id: earlier.id)

      employee.update!(email: "new.address@example.net")

      expect(notices.pluck(:recipient_email)).to eq(%w[drew@example.net drew.login@example.net])
      expect(invite!(employee.reload, actor: staff, delivery: "code").link.claim_user_id).to eq(login.id)
    end

    it "tells an open invite's previous address, as before" do
      invite!(employee, actor: staff)

      employee.update!(email: "new.address@example.net")

      expect(notices.pluck(:recipient_email)).to eq([ "drew@example.net" ])
    end

    it "sends nothing for a person who never had employee app access" do
      employee.update!(email: "new.address@example.net")

      expect(notices).to be_empty
      expect(AuditLog.where(action: "employee_links#contact_email_changed")).to be_empty
    end
  end
end
