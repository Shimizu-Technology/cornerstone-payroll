# frozen_string_literal: true

require "rails_helper"

# Phone sign-in logins (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): only an
# employee-app login may go without an email, and only with a US or Guam
# sign-in phone that no other login holds. The database holds the same rules.
RSpec.describe User, "phone sign-in" do
  let(:company) { create(:company) }

  def employee_login(**attributes)
    described_class.new({ role: :portal_employee, company: company, name: "Riley Santos", invitation_status: "pending" }.merge(attributes))
  end

  it "lets an employee-app login sign in with a phone and no email" do
    user = employee_login(email: nil, sign_in_phone_e164: "+16715550123")

    expect(user).to be_valid
    expect(user).to be_phone_sign_in
    user.save!
    expect(user.reload.email).to be_nil
  end

  it "still requires an email from every other login, and from an employee login without a phone" do
    expect(employee_login(email: nil)).not_to be_valid
    staff = described_class.new(role: :admin, company: company, name: "Staff", email: nil, sign_in_phone_e164: "+16715550123")
    expect(staff).not_to be_valid
    expect(staff.errors[:email]).to be_present
    expect(staff.errors[:sign_in_phone_e164]).to include("is only for employee app logins")
  end

  it "accepts only E.164 numbers, and each number once (regions are PhoneSignInRegions' call)" do
    %w[6715550123 +0715550123 +1 abc].each do |phone|
      expect(employee_login(email: nil, sign_in_phone_e164: phone)).not_to be_valid
    end
    employee_login(email: nil, sign_in_phone_e164: "+16715550123").save!
    expect(employee_login(email: nil, sign_in_phone_e164: "+16715550123")).not_to be_valid
  end

  it "never has both an email and a sign-in phone, so an admin can't add an email that would skip the phone rule" do
    login = employee_login(email: nil, sign_in_phone_e164: "+16715550123").tap(&:save!)
    login.email = "riley@example.net"

    expect(login).not_to be_valid
    expect(login.errors[:email]).to include("can't be added to a login that signs in with a phone number")
    expect { login.update_columns(email: "riley@example.net") }.to raise_error(ActiveRecord::StatementInvalid, /users_email_or_sign_in_phone/)
  end

  it "normalizes typed numbers to E.164 (+1 when no country code) and refuses anything else" do
    expect(described_class.normalize_sign_in_phone("(671) 555-0123")).to eq("+16715550123")
    expect(described_class.normalize_sign_in_phone("1 671 555 0123")).to eq("+16715550123")
    expect(described_class.normalize_sign_in_phone("+1 212 555 0123")).to eq("+12125550123")
    expect(described_class.normalize_sign_in_phone("+44 20 7946 0958")).to eq("+442079460958")
    [ nil, "", "555-0123", "abc" ].each do |raw|
      expect(described_class.normalize_sign_in_phone(raw)).to be_nil
    end
  end

  describe "database constraints" do
    let(:login) { employee_login(email: nil, sign_in_phone_e164: "+16715550123").tap(&:save!) }

    it "refuses a login with neither an email nor a sign-in phone" do
      expect { login.update_columns(sign_in_phone_e164: nil) }.to raise_error(ActiveRecord::StatementInvalid, /users_email_required_unless_phone_employee/)
    end

    it "refuses a sign-in phone on any other role" do
      expect { login.update_columns(role: described_class.roles.fetch("admin")) }.to raise_error(ActiveRecord::StatementInvalid, /users_/)
    end

    it "refuses a sign-in phone in another format" do
      expect { login.update_columns(sign_in_phone_e164: "6715550123") }.to raise_error(ActiveRecord::StatementInvalid, /users_sign_in_phone_e164_format/)
    end

    it "refuses the same sign-in phone twice" do
      login
      other = employee_login(email: nil, sign_in_phone_e164: "+16715550199").tap(&:save!)
      expect { other.update_columns(sign_in_phone_e164: "+16715550123") }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
