# frozen_string_literal: true

require "rails_helper"

# The second step for a phone sign-in login: an authenticator app or text
# codes to another phone, never text codes to the sign-in phone itself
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

  def clerk_user(totp: false, phones: [ [ "+16715550123", false ] ])
    {
      "id" => "user_phone", "totp_enabled" => totp,
      "phone_numbers" => phones.map do |number, reserved|
        { "phone_number" => number, "reserved_for_second_factor" => reserved, "verification" => { "status" => "verified" } }
      end
    }
  end

  describe ".acceptable?" do
    def summary(**options)
      ClerkInvitationService.phone_summary(clerk_user(**options))
    end

    it "accepts an authenticator app, or text codes to another phone" do
      expect(described_class.acceptable?(phone_login, summary(totp: true))).to be(true)
      expect(described_class.acceptable?(phone_login, summary(phones: [ [ "+16715550123", false ], [ "+16715550777", true ] ]))).to be(true)
    end

    it "refuses no second step, and text codes to the sign-in phone even beside an authenticator" do
      expect(described_class.acceptable?(phone_login, summary)).to be(false)
      expect(described_class.acceptable?(phone_login, summary(totp: true, phones: [ [ "+16715550123", true ] ]))).to be(false)
      expect(described_class.acceptable?(phone_login, nil)).to be(false)
    end
  end

  describe ".verified?" do
    it "asks Clerk for the session's own user and remembers only a pass, per session" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user(totp: true))

      2.times do
        Current.reset
        expect(described_class.verified?(phone_login, payload, clerk: clerk, cache: cache)).to be(true)
      end
      expect(clerk).to have_received(:fetch_user).once

      Current.reset
      described_class.verified?(phone_login, payload.merge("sid" => "sess_2"), clerk: clerk, cache: cache)
      expect(clerk).to have_received(:fetch_user).twice
    end

    it "never remembers a refusal, so setting up an authenticator counts at once" do
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user, clerk_user(totp: true))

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
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user)
      2.times { described_class.verified?(phone_login, payload, clerk: clerk, cache: cache) }
      expect(clerk).to have_received(:fetch_user).once

      Current.reset
      described_class.remember(clerk_user(totp: true))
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
      allow(clerk).to receive(:fetch_user).with("user_phone").and_return(clerk_user(phones: [ [ "+16715550123", false ], [ "+16715550123", true ] ]))

      expect(MfaPolicy.verified_for?(phone_login, payload.merge("fva" => [ 0, -1 ]))).to be(false)
      expect(MfaPolicy.verified_for?(phone_login, payload)).to be(false)
      expect(MfaPolicy.denial_body(payload, user: phone_login)).to include(code: MfaPolicy::ENROLLMENT_REQUIRED_CODE)
    end
  end
end
