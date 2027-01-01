# frozen_string_literal: true

require "rails_helper"
require "timeout"

# p2.91: two people (or one person's double tap) saving at the same moment,
# on two real connections.
RSpec.describe "Tax joined saves at the same moment", :postgres_concurrency, type: :request do
  self.use_transactional_tests = false

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    @organization = create(:organization)
    @preparer = create(:user, organization: @organization, company: nil, role: :tax_only, clerk_id: "user_joined_race")
    tax_workspace_on!(@organization)
    tax_grant!(@preparer, @organization)
    as_tax_staff(@organization) do
      @stages = TaxWorkflowStage.seed_defaults!(@organization).index_by(&:platform_default_key)
      @client = TaxClient.create!(organization: @organization, first_name: "Rosa", last_name: "Race")
    end
    @headers = tax_sign_in(@preparer)
  end

  after do
    RlsDatabase.reset_isolated_runtime_cache!
    ApplicationRecord.transaction do
      connection = ApplicationRecord.connection
      connection.execute("SET LOCAL session_replication_role = replica")
      RlsTables::RLS_TAX_PROTECTED_TABLES.each do |table|
        connection.execute("DELETE FROM #{connection.quote_table_name(table)} WHERE organization_id = #{@organization.id}")
      end
      OrganizationModuleSwitch.where(organization_id: @organization.id).delete_all
      User.where(organization_id: @organization.id).delete_all
      FinanceBook.where(organization_id: @organization.id).delete_all
      Organization.where(id: @organization.id).delete_all
    end
  end

  # Each request on its own thread and connection, let go together.
  def at_once(requests)
    gate = Queue.new
    threads = requests.map do |path, params|
      Thread.new do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        gate.pop
        session.post(path, headers: @headers, params: params, as: :json)
        [ session.response.status, session.response.parsed_body ]
      ensure
        ActiveRecord::Base.connection_handler.clear_active_connections!
      end
    end
    requests.size.times { gate << true }
    threads.map { |thread| Timeout.timeout(20) { thread.value } }
  ensure
    # A request that is stuck lets go of its connection before the cleanup.
    threads&.each(&:kill)&.each(&:join)
  end

  def start(key: SecureRandom.hex(16), **params)
    [ "/api/v1/tax_practice/returns/start", { request_key: key, client: { first_name: "Mina", last_name: "Race" },
      tax_return: { tax_year: 2026 }, requests: [ { label: "W-2" } ] }.merge(params) ]
  end

  def counts
    as_tax_staff(@organization) { [ TaxClient.count, TaxReturn.count, TaxDocumentRequest.count ] }
  end

  it "makes one client and one return from a double tap" do
    request = start
    answers = at_once([ request, request ])
    expect(answers.map(&:first).sort).to eq([ 200, 201 ])
    expect(answers.map { |_status, body| body.dig("return", "id") }.uniq.size).to eq(1)
    expect(counts).to eq([ 2, 1, 1 ])
  end

  it "offers the client back to whoever comes second when two people add the same name" do
    answers = at_once([ start, start ])
    expect(answers.map(&:first).sort).to eq([ 201, 409 ])
    expect(answers.find { |status, _body| status == 409 }.last).to include("code" => "tax_client_exists")
    expect(counts).to eq([ 2, 1, 1 ])
  end

  it "records one payment and one move from a double tap" do
    letter = as_tax_staff(@organization) do
      TaxReturn.create!(organization: @organization, tax_client: @client, tax_year: 2026, return_type: "notice",
        base_fee_cents: 20_000, signature_status: "waived", stage: @stages.fetch("ready_for_pickup"))
    end
    request = [ "/api/v1/tax_practice/returns/#{letter.id}/payments", { close: true, payment: { amount_cents: 20_000,
      received_on: PayrollBusinessClock.today.iso8601, payment_method: "cash", request_key: SecureRandom.hex(16) } } ]
    answers = at_once([ request, request ])
    expect(answers.map(&:first).sort).to eq([ 200, 201 ])
    expect(answers.map { |_status, body| body["closed"] }).to eq([ true, true ])
    as_tax_staff(@organization) do
      expect(TaxReturnPayment.count).to eq(1)
      expect(letter.workflow_events.where(event_type: "status_changed").count).to eq(1)
    end
  end

  it "moves once when two people save the same signed form" do
    letter = as_tax_staff(@organization) do
      TaxReturn.create!(organization: @organization, tax_client: @client, tax_year: 2026, return_type: "notice",
        stage: @stages.fetch("ready_to_sign"))
    end
    request = [ "/api/v1/tax_practice/returns/#{letter.id}/transition",
      { tax_workflow_stage_id: @stages.fetch("filing").id, tax_return: { signature_status: "signed" } } ]
    expect(at_once([ request, request ]).map(&:first)).to eq([ 200, 200 ])
    as_tax_staff(@organization) { expect(letter.workflow_events.pluck(:event_type).sort).to eq(%w[signature_updated status_changed]) }
  end
end
