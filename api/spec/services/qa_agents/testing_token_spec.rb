# frozen_string_literal: true

require "rails_helper"
require "rake"

RSpec.describe QaAgents::TestingToken, :rls do
  let(:pattern) { "qa-owner+qa-%@example.test" }
  let(:organization) { create(:organization) }
  let(:demo) { create_live_demo_company(organization: organization) }
  let(:clerk) { instance_double(ClerkInvitationService) }
  let(:expires_at) { Time.zone.local(2027, 1, 2, 10) }
  let!(:agent) do
    create(:user, role: :manager, organization: organization, company: demo, email: "qa-owner+qa-manager@example.test").tap do |user|
      TenantScope.as_system(reason: "spec") { CompanyAssignment.create!(user: user, company: demo) }
    end
  end

  it "asks Clerk only after every matched login passes the guard, and records who and until when, never the token" do
    allow(clerk).to receive(:create_testing_token).and_return(success: true, token: "testing-token-secret", expires_at: expires_at)
    result = described_class.issue!(pattern, clerk: clerk)
    expect(result).to have_attributes(token: "testing-token-secret", expires_at: expires_at, error: nil)

    TenantScope.as_system(reason: "spec") do
      entry = AuditLog.find_by!(action: "qa_agents#testing_token_created")
      expect(entry).to have_attributes(actor_type: "operator", event_category: "security", organization_id: organization.id, company_id: nil)
      expect(entry.metadata).to include("expires_at" => expires_at.iso8601, "user_ids" => [ agent.id ])
      expect(entry.to_json).not_to include("testing-token-secret", "example.test")
    end
  end

  it "refuses, without calling Clerk, when a matched login isn't demo-only" do
    real = create(:company, organization: organization, payroll_environment: "live")
    TenantScope.as_system(reason: "spec") { CompanyAssignment.create!(user: agent, company: real) }
    expect(clerk).not_to receive(:create_testing_token)
    expect(described_class.issue!(pattern, clerk: clerk)).to have_attributes(token: nil, error: "The QA Agent check failed.")
  end

  it "refuses where a local production copy blocks outside calls" do
    allow(LocalDeployment).to receive(:local?).and_return(true)
    expect(clerk).not_to receive(:create_testing_token)
    expect(described_class.issue!(pattern, clerk: clerk)).to have_attributes(token: nil, error: described_class::LOCAL)
  end

  it "passes on Clerk's refusal and records nothing" do
    allow(clerk).to receive(:create_testing_token).and_return(success: false, error: "Clerk answered 401")
    expect(described_class.issue!(pattern, clerk: clerk)).to have_attributes(token: nil, error: "Clerk answered 401")
    TenantScope.as_system(reason: "spec") { expect(AuditLog.where(action: "qa_agents#testing_token_created")).to be_empty }
  end

  describe "the Clerk call" do
    def answer(klass, code, body)
      klass.new("1.1", code, "").tap { |response| allow(response).to receive(:body).and_return(body.to_json) }
    end

    let(:service) { ClerkInvitationService.new.tap { |clerk| allow(clerk).to receive(:configured?).and_return(true) } }

    it "reads the token and its expiry from Clerk's answer" do
      expect(service).to receive(:request_json).with("/testing_tokens", Net::HTTP::Post, {})
        .and_return(answer(Net::HTTPOK, "200", { object: "testing_token", token: "abc", expires_at: expires_at.to_i }))
      expect(service.create_testing_token).to eq(success: true, token: "abc", expires_at: expires_at)
    end

    it "says plainly when Clerk refuses or answers without one, repeating none of its answer" do
      allow(service).to receive(:request_json).and_return(answer(Net::HTTPUnauthorized, "401", { errors: [ { message: "secret detail" } ] }))
      expect(service.create_testing_token).to eq(success: false, error: "Clerk answered 401")
      allow(service).to receive(:request_json).and_return(answer(Net::HTTPOK, "200", { object: "testing_token" }))
      expect(service.create_testing_token).to eq(success: false, error: "Clerk's answer had no testing token")
    end
  end

  describe "the rake task" do
    before do
      Rails.application.load_tasks unless Rake::Task.task_defined?("qa_agents:testing_token")
      Rake::Task["qa_agents:testing_token"].reenable
    end

    it "prints the token on a line of its own, which startup messages on stdout can't be taken for" do
      allow(described_class).to receive(:issue!).with(pattern)
        .and_return(described_class::Result.new(guard: nil, token: "testing-token-secret", expires_at: expires_at, error: nil))
      expect { expect { Rake::Task["qa_agents:testing_token"].invoke(pattern) }.to output("TESTING_TOKEN=testing-token-secret\n").to_stdout }
        .to output("expires_at=#{expires_at.iso8601}\n").to_stderr
    end

    it "exits with an error, and no token, when the guard fails" do
      guard = QaAgents::Guard::Result.new(lines: [], reasons: [ "user=1 reaches a real company" ])
      allow(described_class).to receive(:issue!)
        .and_return(described_class::Result.new(guard: guard, token: nil, expires_at: nil, error: "The QA Agent check failed."))
      expect { expect { Rake::Task["qa_agents:testing_token"].invoke(pattern) }.to raise_error(SystemExit) { |exit| expect(exit.status).to eq(1) } }
        .to output(/FAIL  user=1 reaches a real company\nThe QA Agent check failed\./).to_stderr
    end
  end
end
