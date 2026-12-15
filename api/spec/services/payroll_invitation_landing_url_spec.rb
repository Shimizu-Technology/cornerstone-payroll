# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollInvitation, ".landing_url" do
  let(:user) { build_stubbed(:user, id: 42) }

  around do |example|
    original = ENV.fetch("FRONTEND_URL", nil)
    example.run
  ensure
    original.nil? ? ENV.delete("FRONTEND_URL") : ENV["FRONTEND_URL"] = original
  end

  it "names the invited login on the sign-in page" do
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    expect(described_class.landing_url(user)).to eq("https://payroll.example.test/login/invite/42")
  end

  it "ignores a trailing slash on the frontend URL" do
    ENV["FRONTEND_URL"] = "https://payroll.example.test/"
    expect(described_class.landing_url(user)).to eq("https://payroll.example.test/login/invite/42")
  end
end
