# frozen_string_literal: true

require "rails_helper"

RSpec.describe LoginReach do
  let(:company) { create(:company) }
  let(:other) { create(:company, organization: company.organization) }
  let(:login) { create(:user, role: :portal_employee, company: company, organization: company.organization, email: "pat@example.test") }

  def invite(email)
    employee = create(:employee, company: other)
    employee.update_columns(email: email)
    EmployeeAccountLink.create!(company: other, employee: employee, status: "invited")
  end

  it "counts an unclaimed invitation sent to the login's email" do
    invite(" Pat@Example.test ")
    expect(described_class.company_ids(login)).to eq([ other.id ])
  end

  # The database allows one only for a phone login.
  it "doesn't match a login with no email to people with none on file" do
    invite("")
    invite(nil)
    [ nil, " " ].each do |blank|
      login.email = blank
      expect(described_class.company_ids(login)).to eq([])
    end
  end

  it "asks for Tax invitations only by the emails that exist, and always for the logins' own links" do
    login.email = nil
    asked = []
    callback = ->(*, payload) { asked << payload[:type_casted_binds] if payload[:sql].start_with?("SELECT DISTINCT \"tax_client_account_links\"") }
    found = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      described_class.tax_link_user_ids([ login ], [ company.organization_id ])
    end
    expect(found).to eq({})
    expect(asked).to eq([ [ company.organization_id, "revoked", login.id, nil ] ])
  end
end
