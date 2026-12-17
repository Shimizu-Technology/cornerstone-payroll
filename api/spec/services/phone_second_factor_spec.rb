# frozen_string_literal: true

require "rails_helper"

# What a phone sign-in login's Clerk account must look like: a phone and a
# password, the phone reserved for the second step, and no other way in
# (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md).
RSpec.describe PhoneSecondFactor do
  let(:company) { create(:company) }
  let(:phone_login) do
    User.create!(role: :portal_employee, company: company, name: "Riley Santos", email: nil,
      sign_in_phone_e164: "+16715550123", clerk_id: "user_phone")
  end
  let(:email_login) { create(:user, role: :portal_employee, company: company, clerk_id: "user_email") }
  let(:clerk) { instance_double(ClerkInvitationService) }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }
  let(:payload) { { "sub" => "user_phone", "sid" => "sess_1", "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

  # Each call below stands for its own request.
  before { Current.reset }

  before { allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(true) }
  before { allow(EmployeeLinks).to receive(:phone_sign_in_on_for?).and_return(true) }

  def clerk_user(totp: false, password: true, phones: [ [ "+16715550123", true ] ])
    {
      "id" => "user_phone", "totp_enabled" => totp, "password_enabled" => password,
      "phone_numbers" => phones.map do |number, reserved|
        { "phone_number" => number, "reserved_for_second_factor" => reserved, "verification" => { "status" => "verified" } }
      end
    }
  end

  describe ".acceptable?" do
    def summary(**options)
      ClerkInvitationService.phone_summary(clerk_user(**options))
    end

    it "accepts a password with a text code to the sign-in phone, or with an authenticator app" do
      expect(described_class.acceptable?(phone_login, summary)).to be(true)
      expect(described_class.acceptable?(phone_login, summary(totp: true))).to be(true)
    end

    it "refuses a phone no longer kept for the second step, even with an authenticator app" do
      expect(described_class.acceptable?(phone_login, summary(totp: true, phones: [ [ "+16715550123", false ] ]))).to be(false)
    end

    it "refuses an account that gained an email, a social login or another sign-in phone after it was linked" do
      with_email = clerk_user.merge("email_addresses" => [ { "email_address" => "someone@example.net" } ])
      expect(described_class.acceptable?(phone_login, ClerkInvitationService.phone_summary(with_email))).to be(false)
      social = clerk_user.merge("external_accounts" => [ { "provider" => "oauth_google" } ])
      expect(described_class.acceptable?(phone_login, ClerkInvitationService.phone_summary(social))).to be(false)
      expect(described_class.acceptable?(phone_login, summary(phones: [ [ "+16715550123", true ], [ "+16715550777", false ] ]))).to be(false)
    end

    it "refuses no password, no second step, and any account while Clerk would take a text code first" do
      expect(described_class.acceptable?(phone_login, summary(password: false))).to be(false)
      expect(described_class.acceptable?(phone_login, summary(phones: [ [ "+16715550123", false ] ]))).to be(false)
      expect(described_class.acceptable?(phone_login, nil)).to be(false)
      allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(false)
      expect(described_class.acceptable?(phone_login, summary)).to be(false)
    end
  end

  describe ".verified?" do
    it "asks Clerk for the session's own user and remembers only a pass, per session" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user)

      2.times do
        Current.reset
        expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)
      end
      expect(clerk).to have_received(:fetch_user).once

      Current.reset
      described_class.verified?(phone_login, payload.merge("sid" => "sess_2"), clerk: clerk, cache: cache)
      expect(clerk).to have_received(:fetch_user).twice
    end

    it "checks Clerk's settings even for a session whose pass is cached" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)

      Current.reset
      allow(ClerkPhoneSignInGuard).to receive(:safe?).and_return(false)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(false)
    end

    it "checks the company's setting even for a session whose pass is cached, and sends it to sign in again" do
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)

      Current.reset
      allow(EmployeeLinks).to receive(:phone_sign_in_on_for?).with(phone_login).and_return(false)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(false)
      expect(MfaPolicy.denial_body(payload, user: phone_login)).to include(code: MfaPolicy::ERROR_CODE)
    end

    it "never remembers a refusal, so setting up the second step counts at once" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user(phones: [ [ "+16715550123", false ] ]), clerk_user)

      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(false)
      Current.reset
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)
    end

    it "asks Clerk only once in a request even when Clerk can't answer" do
      allow(clerk).to receive(:fetch_user).and_return(nil)
      3.times { expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(false) }
      expect(clerk).to have_received(:fetch_user).once
    end

    it "asks Clerk once per request, and not at all for a Clerk user the request already read" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user(password: false))
      2.times { described_class.verified?(phone_login, payload, clerk: clerk, cache: cache) }
      expect(clerk).to have_received(:fetch_user).once

      Current.reset
      described_class.remember(clerk_user)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)
      expect(clerk).to have_received(:fetch_user).once
    end

    it "refuses when Clerk can't answer, for a token of another Clerk user, and for a login that isn't a phone sign-in" do
      allow(clerk).to receive(:fetch_user).and_return(nil)
      expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(false)
      expect(described_class.verified?(phone_login, payload.merge("sub" => "user_other"), clerk: clerk, cache: cache)).to be(false)
      expect(described_class.verified?(email_login, payload, clerk: clerk, cache: cache)).to be(false)
      expect(described_class.verified?(phone_login, nil, clerk: clerk, cache: cache)).to be(false)
    end
  end

  describe "MfaPolicy" do
    it "judges every other login exactly as before, without asking Clerk" do
      allow(ClerkInvitationService).to receive(:new).and_raise("Clerk must not be asked")

      expect(MfaPolicy.verified_for?(email_login, payload)).to be(true)
      expect(MfaPolicy.verified_for?(email_login, payload.merge("fva" => [ 0, -1 ]))).to be(false)
      expect(MfaPolicy.denial_body(payload, user: email_login)).to eq(MfaPolicy.denial_body(payload))
    end

    it "needs both Clerk's second step and the phone rule for a phone login, and sends it to set one up" do
      allow(ClerkInvitationService).to receive(:new).and_return(clerk)
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user(password: false))

      expect(MfaPolicy.verified_for?(phone_login, payload.merge("fva" => [ 0, -1 ]))).to be(false)
      expect(MfaPolicy.verified_for?(phone_login, payload)).to be(false)
      expect(MfaPolicy.denial_body(payload, user: phone_login)).to include(code: MfaPolicy::ENROLLMENT_REQUIRED_CODE)
    end
  end
end
