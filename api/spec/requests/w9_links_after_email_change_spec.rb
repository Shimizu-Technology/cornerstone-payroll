# frozen_string_literal: true

require "rails_helper"

# #1420, slice 1b. An email edit closes the contractor's open W-9 links through
# W9Routes, with reason "email_changed", whoever made it. Everything else the
# edit does is unchanged (employee_email_change_spec.rb).
RSpec.describe "W-9 links after an employee's email changes", type: :request do
  include EmployeeLinkHelpers
  include W9SpecHelpers

  let(:company) { create(:company, name: "Example Bakery") }
  let(:staff) { create(:user, role: :admin, company: company, clerk_id: "user_w9_email_staff") }
  let(:client) do
    create(:user, role: :client, company: company, clerk_id: "user_w9_email_client").tap do |user|
      CompanyAssignment.create!(user: user, company: company)
    end
  end
  let(:contractor) do
    create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Jordan", last_name: "Synthetic", email: "jordan.old@example.test", hire_date: Date.new(2026, 1, 5),
      ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
  end
  let(:live) do
    { otp_digest: "1" * 64, otp_expires_at: 5.minutes.from_now, otp_session_digest: "2" * 64, otp_verified_at: Time.current,
      exchange_session_digest: "3" * 64, exchange_session_expires_at: 5.minutes.from_now, w9_signing_preview: { "v" => 1 } }
  end

  before do
    enable_employee_app!(company)
    stub_w9_fingerprint_key!
    create_approved_w9_ceremony!
    in_company { enable_w9_digital!(company, staff) }
  end

  def in_company(&) = TenantScope.with_company(company.id, &)

  def invite!(employee = contractor, **digests)
    in_company do
      W9InviteService.create!(company: company, employee: employee, actor: staff,
        recipient_email: employee.email, email_binding_confirmed: true).invite.tap { |invite| invite.update!(live.merge(digests)) }
    end
  end

  def change_email(actor, email, employee: contractor)
    namespace = actor.client? ? "client" : "admin"
    patch "/api/v1/#{namespace}/employees/#{employee.id}", params: { employee: { email: email } }, as: :json,
      headers: bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s)
    expect(response).to have_http_status(:ok), response.body
  end

  # An edit outside a request, the way a job or console session makes one.
  def edit_as(user, email, employee: contractor)
    in_company do
      Current.set(user: user) do
        Employee.transaction do
          company.lock!
          employee.reload.lock!
          employee.update!(email: email)
        end
      end
    end
  end

  def closed_by_email_change
    in_company { EmployeeW9Invite.where(revoke_reason: "email_changed").order(:id).to_a }
  end

  def audits(action) = in_company { AuditLog.where(action: action, record_type: "Employee", record_id: contractor.id).order(:id).to_a }

  %i[staff client].each do |who|
    it "closes the open link when #{who} changes the email, and records who did it" do
      actor = public_send(who)
      invite = invite!

      change_email(actor, "jordan.new@example.test")

      expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed",
        revoked_by_id: actor.id, **W9Routes::CLEARED)
      closed = audits("employee_w9#routes_closed").sole
      expect(closed).to have_attributes(user_id: actor.id, actor_type: actor.client? ? "client_user" : "staff_user")
      expect(closed.metadata).to include("reason" => "email_changed", "invite_ids" => [ invite.id ])
      kept = audits("employee_w9#invites_revoked_after_email_change").sole
      expect(kept).to have_attributes(user_id: actor.id, event_category: "compliance")
      expect(kept.metadata).to eq("revoked_count" => 1)
    end
  end

  %i[staff client].each do |who|
    it "still records the #{who} update's own audit, with the email and the other field changed" do
      actor = public_send(who)
      invite!
      namespace = actor.client? ? "client" : "admin"
      patch "/api/v1/#{namespace}/employees/#{contractor.id}",
        params: { employee: { email: "jordan.new@example.test", job_title: "Lead Courier" } }, as: :json,
        headers: bearer(actor.clerk_id).merge("X-Company-Id" => company.id.to_s)
      expect(response).to have_http_status(:ok), response.body

      update = in_company do
        AuditLog.where(action: "#{actor.client? ? 'client_' : ''}employees#update", record_id: contractor.id).sole
      end
      expect(update.user_id).to eq(actor.id)
      expect(update.metadata["changed_fields"]).to include("email", "job_title")
      expect(update.metadata["before_values"]).to include("email" => "jordan.old@example.test")
      expect(update.metadata["after_values"]).to include("email" => "jordan.new@example.test", "job_title" => "Lead Courier")
      expect(audits("employee_w9#invites_revoked_after_email_change").size).to eq(1)
    end
  end

  it "leaves revoked_by empty when the worker changed their own email, and still names them" do
    invite = invite!
    login = create(:user, role: :portal_employee, company: company, organization: company.organization)

    edit_as(login, "jordan.new@example.test")

    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed", revoked_by_id: nil)
    expect(audits("employee_w9#routes_closed").sole).to have_attributes(user_id: login.id, actor_type: "employee")
    expect(audits("employee_w9#invites_revoked_after_email_change").sole).to have_attributes(user_id: login.id, actor_type: "employee")
  end

  it "leaves revoked_by empty when no one is signed in, and names the system path" do
    invite = invite!

    edit_as(nil, "jordan.new@example.test")

    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed", revoked_by_id: nil)
    expect(audits("employee_w9#routes_closed").sole).to have_attributes(user_id: nil, actor_type: "system_job")
  end

  it "closes the link when staff bulk-clear a shared placeholder email" do
    invite = invite!
    EmployeePlaceholderEmail.create!(organization: company.organization, email: "jordan.old@example.test", marked_by: staff)

    as_staff_in(company) do
      EmployeeContactHygiene::ClearSharedEmailService.new(company: company, email: "jordan.old@example.test", actor: staff).call!
    end

    expect(in_company { invite.reload }).to have_attributes(status: "revoked", revoke_reason: "email_changed", revoked_by_id: staff.id)
    expect(audits("employee_w9#invites_revoked_after_email_change").sole.metadata).to include("revoked_count" => 1)
  end

  it "clears a W-9 preview in the employee app with the link" do
    invite = invite!
    login = create(:user, role: :portal_employee, company: company, organization: company.organization)
    app_link = in_company do
      EmployeeAccountLink.create!(company: company, employee: contractor, user: login, status: "active", w9_signing_preview: { "v" => 1 })
    end

    change_email(staff, "jordan.new@example.test")

    expect(in_company { [ invite.reload.status, app_link.reload.w9_signing_preview ] }).to eq([ "revoked", nil ])
    expect(audits("employee_w9#routes_closed").sole.metadata).to include("cleared_app_previews" => 1)
  end

  it "closes only this contractor's open links, and leaves finished ones as they were" do
    invite = invite!
    other = create(:employee, company: company, employment_type: "contractor", contractor_type: "individual",
      first_name: "Avery", last_name: "Sample", email: "avery@example.test", ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN, w9_on_file: false)
    others = invite!(other, otp_session_digest: "6" * 64, exchange_session_digest: "7" * 64)
    earlier = in_company do
      EmployeeW9Invite.create!(invite.attributes.except("id", *live.keys.map(&:to_s)).merge("token_digest" => "e" * 64,
        "status" => "revoked", "revoke_reason" => "reissued", "revoked_at" => 1.day.ago))
    end
    before = in_company { earlier.reload.attributes }

    change_email(staff, "jordan.new@example.test")

    expect(closed_by_email_change).to eq([ invite ])
    expect(in_company { others.reload.status }).to eq("pending")
    expect(in_company { earlier.reload.attributes }).to eq(before)
  end

  it "changes nothing when only the address's case or spacing changes" do
    invite = invite!

    change_email(staff, " Jordan.Old@Example.Test ")

    expect(in_company { invite.reload }).to have_attributes(status: "pending", **live.except(:w9_signing_preview, :otp_expires_at, :exchange_session_expires_at, :otp_verified_at))
    expect(audits("employee_w9#routes_closed")).to be_empty
  end

  it "writes no W-9 audit for a contractor with nothing open, or for an employee who isn't a contractor" do
    worker = create(:employee, company: company, first_name: "Riley", last_name: "Sample", email: "riley@example.test")

    change_email(staff, "jordan.new@example.test")
    change_email(staff, "riley.new@example.test", employee: worker)

    expect(in_company { AuditLog.where("action LIKE 'employee_w9#%'").count }).to eq(0)
  end

  it "rolls the closing back with the edit when the edit fails" do
    invite = invite!
    failure = Class.new(StandardError)
    allow(EmployeeLinks::EmailChange).to receive(:call).and_wrap_original do |original, **arguments|
      original.call(**arguments)
      raise failure
    end

    expect { edit_as(staff, "jordan.new@example.test") }.to raise_error(failure)

    expect(in_company { [ invite.reload.status, contractor.reload.email ] }).to eq([ "pending", "jordan.old@example.test" ])
  end
end
