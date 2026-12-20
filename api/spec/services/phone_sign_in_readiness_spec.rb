# frozen_string_literal: true

require "rails_helper"

# The live check before a company can turn phone sign-in on: what it makes of
# each thing Clerk might do (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md §4).
RSpec.describe PhoneSignInReadiness do
  let(:clerk) do
    instance_double(ClerkInvitationService, configured?: true, reserve_phone_for_second_factor: { success: true },
      create_sign_in_ticket: "ticket", delete_user: { success: true },
      create_phone_user: { success: true, user_id: "user_canary", phone_number_id: "idn_canary" })
  end
  let(:refused) { [ 422, { "errors" => [ { "code" => "form_param_format_invalid" } ] } ] }
  let(:second_factors) { [ { "strategy" => "phone_code" } ] }
  # What Clerk answered on the development instance with the right settings (Dec 17, 2026).
  let(:answers) do
    {
      identifier: refused, reset: refused,
      ticket: [ 200, { "response" => { "id" => "sia_1", "status" => "needs_second_factor", "supported_second_factors" => second_factors } } ],
      half_open_reset: [ 400, { "errors" => [ { "code" => "strategy_for_user_invalid" } ] } ]
    }
  end
  let(:frontend) do
    Class.new do
      def initialize(answers) = @answers = answers

      def post(path, params)
        return @answers.fetch(:half_open_reset) if path.end_with?("/prepare_first_factor")
        return @answers.fetch(:ticket) if params[:strategy] == "ticket"

        @answers.fetch(params[:strategy] == "reset_password_phone_code" ? :reset : :identifier)
      end
    end.new(answers)
  end
  let(:settings) do
    { "sign_up" => { "mode" => "restricted" }, "attributes" => {
      "phone_number" => { "enabled" => true, "used_for_first_factor" => false, "first_factors" => [],
                          "used_for_second_factor" => true, "second_factors" => [ "phone_code" ] },
      "password" => { "enabled" => true }
    } }
  end

  before { allow(MfaPolicy).to receive(:enabled?).and_return(true) }

  def check
    described_class.check(clerk: clerk, issuer: "https://clerk.example.test", settings: ->(_) { settings }, frontend: frontend)
  end

  it "passes when a phone-only account signs in by password and text code, and deletes the account it made" do
    expect(check).to be_ready
    expect(clerk).to have_received(:create_phone_user).with(hash_including(phone_number: /\A\+120155501\d\d\z/))
    expect(clerk).to have_received(:delete_user).with("user_canary", email: nil)
  end

  it "refuses when Clerk won't make the only phone the second step, the fault the settings don't show" do
    allow(clerk).to receive(:reserve_phone_for_second_factor).and_return(success: false)

    expect(check.problem).to include("won't make the phone the second step")
    expect(clerk).to have_received(:delete_user)
  end

  it "refuses when a sign-in or a password reset could start from the phone, and deletes the account" do
    answers[:reset] = [ 200, { "response" => { "id" => "sia_2" } } ]
    expect(check.problem).to include("password reset by text")

    answers.merge!(reset: refused, identifier: [ 200, {} ])
    expect(check.problem).to include("sign-in from the phone number")

    answers.merge!(identifier: refused, half_open_reset: [ 200, {} ])
    expect(check.problem).to include("password reset by text")
    expect(clerk).to have_received(:delete_user).exactly(3).times
  end

  it "refuses when a ticket alone would finish the sign-in, or another second step is offered" do
    answers[:ticket] = [ 200, { "response" => { "id" => "sia_1", "status" => "complete" } } ]
    expect(check.problem).to include("didn't ask for the text code")

    second_factors << { "strategy" => "email_code" }
    answers[:ticket] = [ 200, { "response" => { "id" => "sia_1", "status" => "needs_second_factor", "supported_second_factors" => second_factors } } ]
    expect(check.problem).to include("didn't ask for the text code")
  end

  it "counts an unclear answer as a problem: too many requests isn't a refusal" do
    answers[:identifier] = [ 429, { "errors" => [ { "code" => "too_many_requests" } ] } ]
    expect(check.problem).to include("didn't clearly refuse")

    allow(frontend).to receive(:post).and_raise(Net::ReadTimeout)
    expect(check.problem).to include("couldn't be checked")
    expect(clerk).to have_received(:delete_user).twice
  end

  it "stops before making an account when the settings or REQUIRE_MFA aren't right" do
    settings["attributes"]["phone_number"]["used_for_first_factor"] = true
    expect(check.problem).to eq(described_class::SETTINGS)

    allow(MfaPolicy).to receive(:enabled?).and_return(false)
    expect(check.problem).to include("REQUIRE_MFA")
    expect(clerk).not_to have_received(:create_phone_user)
  end

  it "tries another test number when one is in use" do
    allow(clerk).to receive(:create_phone_user).and_return({ success: false, conflict: :phone_taken },
      { success: true, user_id: "user_canary", phone_number_id: "idn_canary" })
    expect(check).to be_ready

    allow(clerk).to receive(:create_phone_user).and_return(success: false, error_code: "form_data_missing")
    expect(check.problem).to include("form_data_missing")
  end

  describe "turning the company setting on" do
    let(:company) { create(:company) }
    let(:actor) { create(:user, role: :admin, company: company) }

    before do
      company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today - 60, version: 1, offering: "payroll_service",
        hours_source: "manual", employee_portal_enabled: true, options: {})
      start = PayrollBusinessClock.today + 7
      create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 17, status: "draft")
    end

    def save(value)
      latest = company.client_operating_profiles.history_order.first
      ClientOperatingProfiles::UpdateService.new(company: company, actor: actor, effective_on: (PayrollBusinessClock.today + 7).iso8601,
        changes: { "employee_portal.phone_sign_in" => value }, reason: "Phone sign-in", lock_version: latest.lock_version).call
    end

    it "saves nothing while the check finds a problem, and needs no check to turn it off" do
      allow(described_class).to receive(:check).and_return(described_class::Result.new(problem: "Clerk won't make the phone the second step."))
      expect { save(true) }.to raise_error(ClientOperatingProfiles::UpdateService::Invalid, /can't be turned on yet\. Clerk won't/)
      expect(company.client_operating_profiles.count).to eq(1)

      allow(described_class).to receive(:check).and_return(described_class::Result.new(problem: nil))
      expect(save(true).option_value("employee_portal.phone_sign_in")).to be(true)
      expect(save(false).option_value("employee_portal.phone_sign_in")).to be(false)
      expect(described_class).to have_received(:check).twice
    end
  end
end
