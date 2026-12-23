# frozen_string_literal: true

require "rails_helper"
require "webmock/rspec"

RSpec.describe TimeTracking::Client do
  let(:destination_policy) do
    TimeTracking::DestinationPolicy.new(
      environment: "test",
      resolver: ->(_host) { [ "8.8.8.8" ] }
    )
  end

  def client_for(source, delegation: nil, actor: nil, policy: destination_policy, http_factory: nil, monotonic_clock: nil, timeout_runner: nil)
    described_class.new(
      source,
      delegation: delegation,
      actor: actor,
      destination_policy: policy,
      http_factory: http_factory,
      monotonic_clock: monotonic_clock,
      timeout_runner: timeout_runner
    )
  end

  it "refuses practice sources before a job can make any network request" do
    live = create(:company)
    practice = create(:company, organization: live.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: live, migration_rehearsal_status: "ready")
    source = build(:time_tracking_source, company: practice)
    expect { client_for(source) }.to raise_error(described_class::Error, /practice copy/)
  end

  describe "AIRE payroll cockpit" do
    let(:source) do
      create(
        :time_tracking_source,
        source_type: "aire_services",
        base_url: "https://time.example.com/client-a",
        shared_secret: "secret"
      )
    end
    let(:external_id) { SecureRandom.uuid }

    it "treats a lost late-hours POST response as an ambiguous source error without replaying the claim" do
      actor = create(:user, company: source.company, organization: source.company.organization)
      request = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}/late_hours")
        .to_raise(EOFError.new("end of file reached after remote acceptance"))
      expect { client_for(source, actor: actor).create_payroll_late_hours(external_pay_period_id: external_id, command_id: SecureRandom.uuid) }
        .to raise_error(TimeTracking::Client::Error, /Could not securely reach/)
      expect(request).to have_been_requested.once
    end

    it "reads all employee holds for one verified period while requiring the exact installation descriptor" do
      actor = create(:user, company: source.company, organization: source.company.organization)
      instance_id = SecureRandom.uuid
      capabilities = TimeTracking::Connector::AIRE_CAPABILITIES + [ "payment_attestation_resolution_v1" ]
      source.update!(expected_source_instance_id: instance_id, source_protocol: "shimizu_time_payroll",
        source_protocol_version: "1.0", identity_verified_at: Time.current, source_capabilities: capabilities)
      payload = { integration: { protocol: "shimizu_time_payroll", protocol_version: "1.0", source_instance_id: instance_id,
        source_type: "aire_services", capabilities: capabilities }, payment_attestations: [], pagination: { total_pages: 1 } }
      url = "https://time.example.com/client-a/api/v1/payroll/cockpit/payment_attestations"
      request = stub_request(:get, url).with(query: { page: "1", per_page: "250", start_date: "2026-10-01", end_date: "2026-10-15" },
        headers: { "X-Payroll-Source-Instance-Id" => instance_id, "X-Cornerstone-Actor-Id" => actor.id.to_s })
        .to_return(status: 200, body: payload.to_json, headers: { "Content-Type" => "application/json" })
      client = client_for(source, actor: actor)
      expect(client.payroll_payment_attestations(start_date: "2026-10-01", end_date: "2026-10-15")["payment_attestations"]).to eq([])
      expect(request).to have_been_requested.once
      request.to_return(status: 200, body: payload.merge(integration: payload[:integration].merge(source_instance_id: SecureRandom.uuid)).to_json,
        headers: { "Content-Type" => "application/json" })
      expect { client.payroll_payment_attestations(start_date: "2026-10-01", end_date: "2026-10-15") }.to raise_error(TimeTracking::Client::Error, /installation identity changed/)
      request.to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })
      expect { client.payroll_payment_attestations(start_date: "2026-10-01", end_date: "2026-10-15") }.to raise_error(TimeTracking::Client::Error, /pinned installation identity|Verify this source installation/)
      expect { client.payroll_payment_attestations }.to raise_error(TimeTracking::Client::Error, /scoped employee or both work-period dates/)
    end

    it "requires the same pinned descriptor on every modern dated employee page" do
      instance_id = SecureRandom.uuid
      capabilities = TimeTracking::Connector::AIRE_CAPABILITIES + [ "payment_attestation_resolution_v1" ]
      source.update!(expected_source_instance_id: instance_id, source_protocol: "shimizu_time_payroll",
        source_protocol_version: "1.0", identity_verified_at: Time.current, source_capabilities: capabilities)
      uuid = SecureRandom.uuid
      integration = { protocol: "shimizu_time_payroll", protocol_version: "1.0", source_instance_id: instance_id,
        source_type: "aire_services", capabilities: capabilities }
      request = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/payment_attestations")
        .with(query: { source_user_uuid: uuid, page: "2", per_page: "250", start_date: "2026-10-01", end_date: "2026-10-15" })
        .to_return(status: 200, body: { integration: integration, payment_attestations: [], pagination: { total_pages: 2 } }.to_json,
          headers: { "Content-Type" => "application/json" })
      actor = create(:user, company: source.company, organization: source.company.organization)
      client = client_for(source, actor: actor)
      query = { source_user_uuid: uuid, page: 2, start_date: "2026-10-01", end_date: "2026-10-15" }
      expect(client.payroll_payment_attestations(**query)["payment_attestations"]).to eq([])
      [ {}, { integration: integration.merge(capabilities: capabilities - [ "payment_attestation_resolution_v1" ]) },
        { integration: integration.merge(source_instance_id: SecureRandom.uuid) },
        { integration: integration.merge(policy_constraints: { time_zones: [ "UTC" ] }) } ].each do |payload|
        request.to_return(status: 200, body: payload.to_json, headers: { "Content-Type" => "application/json" })
        expect { client.payroll_payment_attestations(**query) }.to raise_error(TimeTracking::Client::Error, /identity|contract changed/)
      end
    end

    it "binds both read and mutation requests to the pinned source installation" do
      instance_id = SecureRandom.uuid
      source.update!(expected_source_instance_id: instance_id, source_protocol: "aire_payroll", source_protocol_version: "2.0", identity_verified_at: Time.current)
      reader = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}")
        .with(headers: { "X-Payroll-Source-Instance-Id" => instance_id })
        .to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })
      actor = create(:user, company: source.company, organization: source.company.organization)
      writer = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/manual_allocations/51/issue")
        .with(headers: { "X-Payroll-Source-Instance-Id" => instance_id, "X-Cornerstone-Actor-Id" => actor.id.to_s })
        .to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })
      client_for(source).payroll_cockpit_period(external_pay_period_id: external_id)
      client_for(source, actor: actor).issue_payroll_manual_allocation(allocation_id: 51,
        command_id: SecureRandom.uuid, expected_version: 0, payment_method: "paper_check",
        payment_reference: "1001", payment_effective_on: "2026-09-01",
        occurred_at: "2026-09-01T00:00:00.123456Z", reason: "Documented historical handoff")
      expect(reader).to have_been_requested.once
      expect(writer).to have_been_requested.once
    end

    it "delegates hold reads/create/retract with the pinned installation and linked actor" do
      actor = create(:user, company: source.company, organization: source.company.organization)
      instance_id = SecureRandom.uuid
      source.update!(expected_source_instance_id: instance_id, source_protocol: "aire_payroll", source_protocol_version: "2.0", identity_verified_at: Time.current)
      headers = { "X-Payroll-Source-Instance-Id" => instance_id, "X-Cornerstone-Actor-Id" => actor.id.to_s, "X-Payroll-Shared-Secret" => "secret" }
      uuid = SecureRandom.uuid
      read = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/payment_attestations")
        .with(query: { source_user_uuid: uuid, page: "2", per_page: "250" }, headers: headers)
        .to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })
      writes = [ "payment_attestations", "payment_attestations/501/retract" ].map do |path|
        stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/#{path}").with(headers: headers)
          .to_return(status: 200, body: {}.to_json, headers: { "Content-Type" => "application/json" })
      end
      client = client_for(source, actor: actor)
      client.payroll_payment_attestations(source_user_uuid: uuid, page: 2)
      client.create_payroll_payment_attestation(source_time_entry_id: "41", source_user_uuid: uuid,
        command_id: SecureRandom.uuid, expected_version: 2, reason: "Owner report pending check evidence")
      client.retract_payroll_payment_attestation(attestation_id: "501", command_id: SecureRandom.uuid,
        expected_version: 0, reason: "Owner withdrew payment report with explanation")
      expect(read).to have_been_requested.once
      writes.each { |request| expect(request).to have_been_requested.once }
    end

    it "reads a manual payroll review by date range without requiring a published calendar ID" do
      review_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/manual_review")
        .with(
          query: { "start_date" => "2026-08-16", "end_date" => "2026-08-31" },
          headers: { "X-Payroll-Shared-Secret" => "secret" }
        )
        .to_return(
          status: 200,
          body: { summary: { total_hours: 42.5 }, employees: [] }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = client_for(source).payroll_cockpit_manual_review(
        start_date: "2026-08-16",
        end_date: "2026-08-31"
      )

      expect(result.dig("summary", "total_hours")).to eq(42.5)
      expect(review_stub).to have_been_requested.once
    end

    it "refuses to send the shared secret over insecure HTTP for a manual review" do
      source.update!(base_url: "http://time.example.com/client-a")
      request = stub_request(:get, %r{time\.example\.com/client-a/api/v1/payroll/cockpit/manual_review})

      expect do
        client_for(source).payroll_cockpit_manual_review(
          start_date: "2026-08-16",
          end_date: "2026-08-31"
        )
      end.to raise_error(TimeTracking::Client::Error, /require HTTPS/)
      expect(request).not_to have_been_requested
    end

    it "rejects the legacy private HTTP staging destination before resolving it" do
      policy = TimeTracking::DestinationPolicy.new(
        environment: "production",
        env: {
          "DEPLOYMENT_ENV" => "staging", "CONNECTED_PAYROLL_MODE" => "enabled",
          "ALLOW_PRIVATE_INTEGRATION_HTTP" => "true",
          "TIME_TRACKING_ALLOWED_HOSTS" => "aire-api"
        },
        resolver: ->(_host) { [ "172.24.0.8" ] }
      )
      client = client_for(source, policy: policy)
      private_uri = URI.parse("http://aire-api:3000/api/v1/payroll/cockpit/manual_review")

      expect { client.send(:require_secure_payroll_transport!, private_uri) }.not_to raise_error
      expect { policy.resolve_public_addresses!(private_uri) }.to raise_error(StagingOutboundPolicy::Blocked)
    end

    it "reads a period and literal time entries with bounded query parameters" do
      period_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}")
        .with(headers: { "X-Payroll-Shared-Secret" => "secret" })
        .to_return(status: 200, body: { payroll_period: { external_pay_period_id: external_id } }.to_json,
                   headers: { "Content-Type" => "application/json" })
      entries_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries")
        .with(
          query: hash_including(
            "external_pay_period_id" => external_id,
            "page" => "2",
            "per_page" => "25",
            "approval_status" => "pending"
          ),
          headers: { "X-Payroll-Shared-Secret" => "secret" }
        )
        .to_return(status: 200, body: { time_entries: [] }.to_json,
                   headers: { "Content-Type" => "application/json" })

      expect(client_for(source).payroll_cockpit_period(external_pay_period_id: external_id))
        .to include("payroll_period")
      expect(client_for(source).payroll_cockpit_time_entries(
        external_pay_period_id: external_id,
        page: 2,
        per_page: 25,
        approval_status: "pending"
      )).to eq("time_entries" => [])
      expect(period_stub).to have_been_requested.once
      expect(entries_stub).to have_been_requested.once
    end

    it "reads one AIRE employee identity for an explicit payroll link" do
      employee_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/employees/91")
        .with(headers: { "X-Payroll-Shared-Secret" => "secret" })
        .to_return(
          status: 200,
          body: { employee: { id: "91", payroll_integration_id: SecureRandom.uuid } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect(client_for(source).payroll_cockpit_employee(employee_id: 91)).to include("employee")
      expect(employee_stub).to have_been_requested.once
    end

    it "clamps cockpit pagination at the supported boundaries" do
      lower_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries")
        .with(query: hash_including("external_pay_period_id" => external_id, "page" => "1", "per_page" => "1"))
        .to_return(status: 200, body: { time_entries: [] }.to_json,
                   headers: { "Content-Type" => "application/json" })
      upper_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries")
        .with(query: hash_including("external_pay_period_id" => external_id, "page" => "3", "per_page" => "250"))
        .to_return(status: 200, body: { time_entries: [] }.to_json,
                   headers: { "Content-Type" => "application/json" })

      client_for(source).payroll_cockpit_time_entries(
        external_pay_period_id: external_id,
        page: 0,
        per_page: 0
      )
      client_for(source).payroll_cockpit_time_entries(
        external_pay_period_id: external_id,
        page: 3,
        per_page: 10_000
      )

      expect(lower_stub).to have_been_requested.once
      expect(upper_stub).to have_been_requested.once
    end

    it "sends delegated approval commands with both authentication layers" do
      delegation = create(
        :time_tracking_delegation,
        company: source.company,
        time_tracking_source: source,
        user: create(:user, company: source.company, organization: source.company.organization, role: "manager"),
        token: "operator-grant"
      )
      command_id = SecureRandom.uuid
      stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries/42/approval")
        .with(
          headers: {
            "X-Payroll-Shared-Secret" => "secret",
            "X-Aire-Delegation-Token" => "operator-grant"
          },
          body: hash_including(
            "command_id" => command_id,
            "expected_version" => 3,
            "decision" => "approve",
            "reason" => "Verified by payroll"
          )
        )
        .to_return(status: 200, body: { time_entry: { id: "42" } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      result = client_for(source, delegation: delegation).approve_payroll_time_entry(
        entry_id: 42,
        command_id: command_id,
        expected_version: 3,
        decision: "approve",
        reason: "Verified by payroll"
      )

      expect(result.dig("time_entry", "id")).to eq("42")
      expect(stub).to have_been_requested.once
    end

    it "uses a linked Cornerstone actor for payroll commands without a copied token" do
      actor = create(:user, company: source.company, organization: source.company.organization, role: "manager")
      command_id = SecureRandom.uuid
      stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries/42/approval")
        .with(
          headers: {
            "X-Payroll-Shared-Secret" => "secret",
            "X-Cornerstone-Actor-Id" => actor.id.to_s
          },
          body: hash_including("command_id" => command_id, "decision" => "approve")
        )
        .to_return(status: 200, body: { time_entry: { id: "42" } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      result = client_for(source, actor: actor).approve_payroll_time_entry(
        entry_id: 42,
        command_id: command_id,
        expected_version: 3,
        decision: "approve",
        reason: "Verified by payroll"
      )

      expect(result.dig("time_entry", "id")).to eq("42")
      expect(stub).to have_been_requested.once
    end

    it "creates, reads, and disconnects a durable AIRE account link" do
      create_stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/account_link_sessions")
        .with(
          headers: { "X-Payroll-Shared-Secret" => "secret" },
          body: {
            "external_actor_id" => "17",
            "external_actor_email" => "chels@example.com",
            "return_url" => "https://payroll.example.com/time-tracking-sources?source_id=4"
          }
        )
        .to_return(status: 201, body: { authorization_url: "https://aire-services-guam.netlify.app/admin/payroll-link?token=request" }.to_json,
                   headers: { "Content-Type" => "application/json" })
      status_stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/account_links/17")
        .to_return(status: 200, body: { account_link: { connected: true } }.to_json,
                   headers: { "Content-Type" => "application/json" })
      disconnect_stub = stub_request(:delete, "https://time.example.com/client-a/api/v1/payroll/account_links/17")
        .to_return(status: 200, body: { account_link: { connected: false } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      client = client_for(source)
      created = client.create_payroll_account_link_session(
        external_actor_id: 17,
        external_actor_email: "chels@example.com",
        return_url: "https://payroll.example.com/time-tracking-sources?source_id=4"
      )
      status = client.payroll_account_link(external_actor_id: 17)
      disconnected = client.disconnect_payroll_account_link(external_actor_id: 17)

      expect(created.fetch("authorization_url")).to eq("https://aire-services-guam.netlify.app/admin/payroll-link?token=request")
      expect(status.dig("account_link", "connected")).to be(true)
      expect(disconnected.dig("account_link", "connected")).to be(false)
      expect(create_stub).to have_been_requested.once
      expect(status_stub).to have_been_requested.once
      expect(disconnect_stub).to have_been_requested.once
    end

    it "rejects an account-link redirect to an unapproved host" do
      stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/account_link_sessions")
        .to_return(status: 201, body: { authorization_url: "https://lookalike.example/connect" }.to_json,
                   headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).create_payroll_account_link_session(
          external_actor_id: 17,
          external_actor_email: "chels@example.com",
          return_url: "https://payroll.example.com/time-tracking-sources?source_id=4"
        )
      end.to raise_error(TimeTracking::Client::Error, /unapproved account-link URL/)
    end

    it "refuses every account-link request over non-loopback HTTP" do
      source.update!(base_url: "http://time.example.com/client-a")
      client = client_for(source)

      expect do
        client.create_payroll_account_link_session(
          external_actor_id: 17,
          external_actor_email: "chels@example.com",
          return_url: "https://payroll.example.com/time-tracking-sources?source_id=4"
        )
      end.to raise_error(TimeTracking::Client::Error, /require HTTPS/)
      expect { client.payroll_account_link(external_actor_id: 17) }
        .to raise_error(TimeTracking::Client::Error, /require HTTPS/)
      expect { client.disconnect_payroll_account_link(external_actor_id: 17) }
        .to raise_error(TimeTracking::Client::Error, /require HTTPS/)
    end

    it "sends delegated overtime decisions to the dedicated AIRE command" do
      delegation = create(
        :time_tracking_delegation,
        company: source.company,
        time_tracking_source: source,
        user: create(:user, company: source.company, organization: source.company.organization, role: "manager"),
        token: "operator-grant"
      )
      command_id = SecureRandom.uuid
      stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries/42/overtime_approval")
        .with(
          headers: {
            "X-Payroll-Shared-Secret" => "secret",
            "X-Aire-Delegation-Token" => "operator-grant"
          },
          body: hash_including(
            "command_id" => command_id,
            "expected_version" => 3,
            "decision" => "deny",
            "reason" => "Overtime was not authorized"
          )
        )
        .to_return(status: 200, body: { time_entry: { id: "42", version: 4 } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      result = client_for(source, delegation: delegation).approve_payroll_overtime(
        entry_id: 42,
        command_id: command_id,
        expected_version: 3,
        decision: "deny",
        reason: "Overtime was not authorized"
      )

      expect(result.dig("time_entry", "version")).to eq(4)
      expect(stub).to have_been_requested.once
    end

    it "reads the held-time settlement queue with bounded filters" do
      stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/settlement_cases")
        .with(
          query: {
            "external_pay_period_id" => external_id,
            "page" => "1",
            "per_page" => "250",
            "status" => "open"
          },
          headers: { "X-Payroll-Shared-Secret" => "secret" }
        )
        .to_return(status: 200, body: { settlement_cases: [] }.to_json,
                   headers: { "Content-Type" => "application/json" })

      result = client_for(source).payroll_cockpit_settlement_cases(
        external_pay_period_id: external_id,
        page: 0,
        per_page: 10_000,
        status: "open"
      )

      expect(result).to eq("settlement_cases" => [])
      expect(stub).to have_been_requested.once
    end

    it "sends delegated time corrections and settlement routing with complete evidence" do
      delegation = create(
        :time_tracking_delegation,
        company: source.company,
        time_tracking_source: source,
        user: create(:user, company: source.company, organization: source.company.organization, role: "manager"),
        token: "operator-grant"
      )
      correction_command_id = SecureRandom.uuid
      route_command_id = SecureRandom.uuid
      settlement_case_id = SecureRandom.uuid
      correction_stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/time_entries/42/correction")
        .with(
          headers: {
            "X-Payroll-Shared-Secret" => "secret",
            "X-Aire-Delegation-Token" => "operator-grant"
          },
          body: {
            "command_id" => correction_command_id,
            "expected_version" => 3,
            "reason" => "Employee confirmed the missed punch",
            "work_date" => "2026-10-14",
            "start_time" => "08:00",
            "end_time" => "17:00",
            "time_category_id" => 7,
            "description" => "Regular shift",
            "breaks" => [ { "start_time" => "12:00", "end_time" => "13:00" } ]
          }
        )
        .to_return(status: 200, body: { time_entry: { id: "42", version: 4 } }.to_json,
                   headers: { "Content-Type" => "application/json" })
      route_stub = stub_request(:post, "https://time.example.com/client-a/api/v1/payroll/cockpit/settlement_cases/#{settlement_case_id}/route")
        .with(
          headers: {
            "X-Payroll-Shared-Secret" => "secret",
            "X-Aire-Delegation-Token" => "operator-grant"
          },
          body: {
            "command_id" => route_command_id,
            "expected_version" => 2,
            "reason" => "Move to the next regular payroll",
            "destination_kind" => "regular",
            "target_external_pay_period_id" => external_id
          }
        )
        .to_return(status: 200, body: { settlement_case: { id: settlement_case_id, version: 3 } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      client = client_for(source, delegation: delegation)
      correction = client.correct_payroll_time_entry(
        entry_id: 42,
        command_id: correction_command_id,
        expected_version: 3,
        reason: "Employee confirmed the missed punch",
        attributes: {
          work_date: "2026-10-14",
          start_time: "08:00",
          end_time: "17:00",
          time_category_id: 7,
          description: "Regular shift",
          breaks: [ { start_time: "12:00", end_time: "13:00" } ]
        }
      )
      routed = client.route_payroll_settlement_case(
        case_id: settlement_case_id,
        command_id: route_command_id,
        expected_version: 2,
        reason: "Move to the next regular payroll",
        destination_kind: "regular",
        target_external_pay_period_id: external_id
      )

      expect(correction.dig("time_entry", "version")).to eq(4)
      expect(routed.dig("settlement_case", "version")).to eq(3)
      expect(correction_stub).to have_been_requested.once
      expect(route_stub).to have_been_requested.once
    end

    it "refuses to send a delegation token over non-loopback HTTP" do
      source.update!(base_url: "http://time.example.com/client-a")
      delegation = create(
        :time_tracking_delegation,
        company: source.company,
        time_tracking_source: source,
        user: create(:user, company: source.company, organization: source.company.organization, role: "manager"),
        token: "operator-grant"
      )

      expect do
        client_for(source, delegation: delegation).approve_payroll_time_entry(
          entry_id: 42,
          command_id: SecureRandom.uuid,
          expected_version: 3,
          decision: "approve",
          reason: "Verified by payroll"
        )
      end.to raise_error(TimeTracking::Client::Error, /require HTTPS/)
    end

    it "permits loopback HTTP for local cockpit development" do
      source.update!(base_url: "http://localhost:4101")
      delegation = create(
        :time_tracking_delegation,
        company: source.company,
        time_tracking_source: source,
        user: create(:user, company: source.company, organization: source.company.organization, role: "manager"),
        token: "operator-grant"
      )
      stub = stub_request(:post, "http://localhost:4101/api/v1/payroll/cockpit/time_entries/42/approval")
        .to_return(status: 200, body: { command: { replayed: false } }.to_json,
                   headers: { "Content-Type" => "application/json" })

      response = client_for(source, delegation: delegation).approve_payroll_time_entry(
        entry_id: 42,
        command_id: SecureRandom.uuid,
        expected_version: 3,
        decision: "approve",
        reason: "Verified by payroll"
      )

      expect(response.dig("command", "replayed")).to be(false)
      expect(stub).to have_been_requested.once
    end

    it "refuses delegated commands when the current operator has no token" do
      expect do
        client_for(source).finalize_payroll_cockpit_period(
          external_pay_period_id: external_id,
          command_id: SecureRandom.uuid,
          expected_version: 1,
          reason: "Cutoff review complete"
        )
      end.to raise_error(TimeTracking::Client::Error, /Connect your payroll-capable time tracking account/)
    end

    it "surfaces only bounded JSON operator errors from cockpit endpoints" do
      stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}")
        .to_return(
          status: 409,
          body: { error: "The period changed in AIRE" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect do
        client_for(source).payroll_cockpit_period(external_pay_period_id: external_id)
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.response_status).to eq(409)
        expect(error.message).to eq("#{source.name}: The period changed in AIRE")
      }
    end

    it "does not surface non-object or non-JSON remote response bodies" do
      stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}")
        .to_return(status: 500, body: [ "internal-token" ].to_json,
                   headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).payroll_cockpit_period(external_pay_period_id: external_id)
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.message).to include("HTTP 500")
        expect(error.message).not_to include("internal-token")
      }
    end

    it "rejects unsafe period, employee, time entry, and settlement identifiers before a request" do
      request = stub_request(:any, %r{time\.example\.com})

      expect do
        client_for(source).payroll_cockpit_period(external_pay_period_id: "../period")
      end.to raise_error(TimeTracking::Client::Error, /Invalid payroll calendar period ID/)
      expect do
        client_for(source).payroll_cockpit_employee(employee_id: "../91")
      end.to raise_error(TimeTracking::Client::Error, /Invalid source employee ID/)
      expect do
        client_for(source, delegation: instance_double(TimeTrackingDelegation, token: "grant"))
          .approve_payroll_time_entry(
            entry_id: "../42",
            command_id: SecureRandom.uuid,
            expected_version: 1,
            decision: "approve",
            reason: "Verified"
          )
      end.to raise_error(TimeTracking::Client::Error, /Invalid source time entry ID/)
      expect do
        client_for(source, delegation: instance_double(TimeTrackingDelegation, token: "grant"))
          .route_payroll_settlement_case(
            case_id: "../case",
            command_id: SecureRandom.uuid,
            expected_version: 1,
            reason: "Invalid identifier",
            destination_kind: "not_payable"
          )
      end.to raise_error(TimeTracking::Client::Error, /Invalid source settlement case ID/)
      expect(request).not_to have_been_requested
    end

    it "suppresses oversized JSON and HTML error details" do
      period_url = "https://time.example.com/client-a/api/v1/payroll/cockpit/periods/#{external_id}"
      oversized_secret = "s" * (described_class::MAX_REMOTE_ERROR_BYTES + 1)
      stub_request(:get, period_url)
        .to_return(
          { status: 500, body: { error: oversized_secret }.to_json, headers: { "Content-Type" => "application/json" } },
          { status: 502, body: "<html>private upstream detail</html>", headers: { "Content-Type" => "text/html" } }
        )

      expect do
        client_for(source).payroll_cockpit_period(external_pay_period_id: external_id)
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.message).to eq("#{source.name} returned HTTP 500")
        expect(error.message).not_to include(oversized_secret)
      }
      expect do
        client_for(source).payroll_cockpit_period(external_pay_period_id: external_id)
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.message).to eq("#{source.name} returned HTTP 502")
        expect(error.message).not_to include("private upstream detail")
      }
    end
  end

  describe "bounded history reads" do
    let(:history_source) { create(:time_tracking_source, source_type: "aire_services", base_url: "https://time.example.com", shared_secret: "secret") }
    let(:delegation) { instance_double(TimeTrackingDelegation, token: "grant") }

    it "uses a 50-row default and configurable 60-second per-page budget without changing ordinary requests" do
      response = instance_double(Net::HTTPOK)
      allow(response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
      allow(response).to receive(:[]).with("Content-Type").and_return("application/json")
      allow(response).to receive(:[]).with("Content-Length").and_return(nil)
      allow(response).to receive(:read_body).and_yield({ time_entries: [] }.to_json)
      http = instance_double(Net::HTTP)
      configure_http_double(http, pinned_ip: "8.8.8.8", response: response)
      factory = ->(_host, _port) { http }
      client = client_for(history_source, delegation: delegation, http_factory: factory)
      expect(http).to receive(:request).with(have_attributes(path: "/api/v1/payroll/cockpit/history_entries?through_work_date=2026-09-15&page=1&per_page=50")).and_yield(response)
      expect(http).to receive(:read_timeout=).with(60)
      expect(client.payroll_cockpit_history_entries(through_work_date: "2026-09-15")).to eq("time_entries" => [])
      expect(http).to receive(:read_timeout=).with(90)
      client.payroll_cockpit_history_entries(through_work_date: "2026-09-15", per_page: 25, read_timeout: 90)
    end

    [ { per_page: 0 }, { per_page: 251 }, { per_page: "1.5" }, { read_timeout: 121 }, { read_timeout: "NaN" } ].each do |options|
      it "rejects unsafe history options #{options.inspect} before connecting" do
        expect do
          client_for(history_source, delegation: delegation).payroll_cockpit_history_entries(through_work_date: "2026-09-15", **options)
        end.to raise_error(TimeTracking::Client::Error, /History/)
      end
    end
  end

  def configure_http_double(http, pinned_ip:, start_error: nil, response: nil)
    allow(http).to receive(:ipaddr=).with(pinned_ip)
    allow(http).to receive(:use_ssl=).with(true)
    allow(http).to receive(:use_ssl?).and_return(true)
    allow(http).to receive(:verify_mode=)
    allow(http).to receive(:verify_hostname=)
    allow(http).to receive(:min_version=)
    allow(http).to receive(:open_timeout=)
    allow(http).to receive(:read_timeout=)
    allow(http).to receive(:write_timeout=)
    allow(http).to receive(:max_retries=)

    if start_error
      allow(http).to receive(:start).and_raise(start_error)
      allow(http).to receive(:request)
    else
      allow(http).to receive(:start).and_return(http)
      allow(http).to receive(:started?).and_return(true)
      allow(http).to receive(:finish)
      allow(http).to receive(:request).and_yield(response)
    end
  end

  describe "#publish_payroll_calendar_period" do
    it "uses the versioned AIRE calendar path, shared secret, PUT body, and idempotency key" do
      source = create(
        :time_tracking_source,
        source_type: "aire_services",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      external_id = SecureRandom.uuid
      publication_id = SecureRandom.uuid
      payload = { "schema_version" => "1.0", "publication_id" => publication_id }
      stub = stub_request(:put, "https://time.example.com/api/v1/payroll/calendar_periods/#{external_id}")
        .with(
          body: payload.to_json,
          headers: {
            "X-Shared-Secret" => "secret",
            "X-Payroll-Shared-Secret" => "secret",
            "Idempotency-Key" => publication_id
          }
        )
        .to_return(
          status: 201,
          body: { payroll_calendar_period: { external_pay_period_id: external_id } }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = client_for(source).publish_payroll_calendar_period(
        external_pay_period_id: external_id,
        payload: payload,
        idempotency_key: publication_id
      )

      expect(result.dig("payroll_calendar_period", "external_pay_period_id")).to eq(external_id)
      expect(stub).to have_been_requested.once
    end

    it "retains the response status without exposing a failed JSON body" do
      source = create(:time_tracking_source, source_type: "aire_services", base_url: "https://time.example.com")
      external_id = SecureRandom.uuid
      stub_request(:put, "https://time.example.com/api/v1/payroll/calendar_periods/#{external_id}")
        .to_return(
          status: 500,
          body: { error: "secret source details" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      expect do
        client_for(source).publish_payroll_calendar_period(
          external_pay_period_id: external_id,
          payload: {},
          idempotency_key: SecureRandom.uuid
        )
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.response_status).to eq(500)
        expect(error.message).to include("HTTP 500")
        expect(error.message).not_to include("secret source details")
      }
    end

    it "spends one deadline across connecting and the response when the caller holds row locks" do
      source = create(:time_tracking_source, source_type: "aire_services", base_url: "https://time.example.com")
      external_id = SecureRandom.uuid
      stub_request(:put, "https://time.example.com/api/v1/payroll/calendar_periods/#{external_id}")
        .to_return(status: 200, body: { payroll_calendar_period: { external_pay_period_id: external_id } }.to_json,
          headers: { "Content-Type" => "application/json" })
      ticks = [ 0.0, 0.5, 1.0, 4.0 ]
      clock = -> { ticks.length > 1 ? ticks.shift : ticks.first }
      client = client_for(source, monotonic_clock: clock)
      allow(client).to receive(:read_response).and_call_original

      client.publish_payroll_calendar_period(external_pay_period_id: external_id, payload: {}, idempotency_key: SecureRandom.uuid,
        deadline_seconds: 12)

      # Four seconds went to connecting, so the response gets the other eight, not a fresh budget.
      expect(client).to have_received(:read_response).with(anything, anything, total_response_timeout: be_within(0.001).of(8.0))
    end

    it "caps connecting at the call's deadline when it is shorter than the open timeout" do
      source = create(:time_tracking_source, source_type: "aire_services", base_url: "https://time.example.com")
      timeout_runner = instance_double(Proc)
      allow(timeout_runner).to receive(:call).and_raise(Net::OpenTimeout)

      expect do
        client_for(source, timeout_runner: timeout_runner).publish_payroll_calendar_period(
          external_pay_period_id: SecureRandom.uuid, payload: {}, idempotency_key: SecureRandom.uuid, deadline_seconds: 3)
      end.to raise_error(TimeTracking::Client::Error, /Could not securely reach/)
      expect(timeout_runner).to have_received(:call).with(be_within(0.1).of(3))
    end

    it "keeps AIRE's reason when it refuses a calendar publication" do
      source = create(:time_tracking_source, source_type: "aire_services", base_url: "https://time.example.com", name: "AIRE")
      external_id = SecureRandom.uuid
      stub_request(:put, "https://time.example.com/api/v1/payroll/calendar_periods/#{external_id}")
        .to_return(status: 422, body: { error: "cutoff_at must be in the future when published" }.to_json,
          headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).publish_payroll_calendar_period(external_pay_period_id: external_id, payload: {}, idempotency_key: SecureRandom.uuid)
      end.to raise_error(TimeTracking::Client::Error, "AIRE: cutoff_at must be in the future when published") { |error|
        expect(error.response_status).to eq(422)
      }
    end
  end

  describe "#time_summary" do
    it "builds the time summary URL when the configured source base URL has no path" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Root Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub = stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 200, body: { employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")

      expect(stub).to have_been_requested
    end

    it "preserves a path prefix in the configured source base URL" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Prefixed Source",
        source_type: "custom",
        base_url: "https://time.example.com/client-a",
        shared_secret: "secret"
      )
      stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/time_summary")
        .with(
          query: { start_date: "2026-05-01", end_date: "2026-05-15" },
          headers: { "X-Shared-Secret" => "secret", "X-Payroll-Shared-Secret" => "secret" }
        )
        .to_return(status: 200, body: { employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")

      expect(stub).to have_been_requested
    end

    it "rejects a known source when the endpoint responds as a different system" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 200, body: { source: "cornerstone_tax", employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /responded as cornerstone_tax, expected aire_services/)
    end

    it "rejects a known source when the endpoint omits source identity" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 200, body: { employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /omitted source identity/)
    end

    it "rejects a known source when the endpoint returns a null source identity" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 200, body: { source: nil, employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /omitted source identity/)
    end

    it "allows custom sources to return any compatible source identity" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Custom",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 200, body: { source: "cornerstone_tax", employees: [] }.to_json, headers: { "Content-Type" => "application/json" })

      payload = client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")

      expect(payload["source"]).to eq("cornerstone_tax")
    end

    it "rejects every DNS answer when any answer is non-public before sending the secret" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Mixed DNS",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      policy = TimeTracking::DestinationPolicy.new(
        environment: "test",
        resolver: ->(_host) { [ "8.8.8.8", "169.254.169.254" ] }
      )
      request = stub_request(:get, %r{time\.example\.com})

      expect do
        client_for(source, policy: policy).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /non-public address/)
      expect(request).not_to have_been_requested
    end

    it "rejects a declared response larger than the import limit" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Oversized Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(
          status: 200,
          body: "{}",
          headers: {
            "Content-Type" => "application/json",
            "Content-Length" => (described_class::MAX_RESPONSE_BYTES + 1).to_s
          }
        )

      expect do
        client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /response exceeded/)
    end

    it "does not include a rejected response body in an operator-facing error" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Failing Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub_request(:get, "https://time.example.com/api/v1/payroll/time_summary")
        .with(query: { start_date: "2026-05-01", end_date: "2026-05-15" })
        .to_return(status: 500, body: "internal-token=do-not-leak", headers: { "Content-Type" => "text/plain" })

      expect do
        client_for(source).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error) { |error|
        expect(error.message).to include("HTTP 500")
        expect(error.message).not_to include("internal-token")
      }
    end

    it "tries every inspected address until one establishes a connection" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Multi-address Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      policy = TimeTracking::DestinationPolicy.new(
        environment: "test",
        resolver: ->(_host) { [ "8.8.4.1", "8.8.4.2", "8.8.4.3", "8.8.4.4", "8.8.8.8" ] }
      )
      failed_http_clients = 4.times.map { instance_double(Net::HTTP) }
      successful_http = instance_double(Net::HTTP)
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response["Content-Type"] = "application/json"
      allow(response).to receive(:read_body).and_yield('{"employees":[]}')
      failed_http_clients.each_with_index do |http, index|
        configure_http_double(http, pinned_ip: "8.8.4.#{index + 1}", start_error: Errno::ECONNREFUSED.new)
      end
      configure_http_double(successful_http, pinned_ip: "8.8.8.8", response: response)
      http_factory = instance_double(Proc)
      allow(http_factory).to receive(:call).and_return(*failed_http_clients, successful_http)

      payload = client_for(source, policy: policy, http_factory: http_factory)
        .time_summary(start_date: "2026-05-01", end_date: "2026-05-15")

      expect(payload["employees"]).to eq([])
      failed_http_clients.each { |http| expect(http).not_to have_received(:request) }
      expect(successful_http).to have_received(:request).once
    end

    it "does not retry another address after a request begins" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Read Failure Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      policy = TimeTracking::DestinationPolicy.new(
        environment: "test",
        resolver: ->(_host) { [ "8.8.4.4", "8.8.8.8" ] }
      )
      first_http = instance_double(Net::HTTP)
      second_http = instance_double(Net::HTTP)
      configure_http_double(first_http, pinned_ip: "8.8.4.4", response: nil)
      allow(first_http).to receive(:request).and_raise(Net::ReadTimeout)
      http_factory = instance_double(Proc)
      allow(http_factory).to receive(:call).and_return(first_http, second_http)

      expect do
        client_for(source, policy: policy, http_factory: http_factory)
          .time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /Could not securely reach/)

      expect(http_factory).to have_received(:call).once
      expect(first_http).to have_received(:request).once
    end

    it "stops address fallback when the aggregate connection deadline expires" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Slow Multi-address Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      policy = TimeTracking::DestinationPolicy.new(
        environment: "test",
        resolver: ->(_host) { [ "8.8.4.4", "8.8.8.8" ] }
      )
      first_http = instance_double(Net::HTTP)
      second_http = instance_double(Net::HTTP)
      configure_http_double(first_http, pinned_ip: "8.8.4.4", start_error: Net::OpenTimeout.new)
      http_factory = instance_double(Proc)
      allow(http_factory).to receive(:call).and_return(first_http, second_http)
      monotonic_clock = instance_double(Proc)
      allow(monotonic_clock).to receive(:call).and_return(0.0, 0.0, 4.9, 5.0)

      expect do
        client_for(
          source,
          policy: policy,
          http_factory: http_factory,
          monotonic_clock: monotonic_clock
        ).time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /Could not securely reach/)

      expect(first_http).to have_received(:open_timeout=).with(be_within(0.001).of(0.1))
      expect(http_factory).to have_received(:call).once
    end

    it "includes DNS resolution in the aggregate connection deadline" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "Slow DNS Source",
        source_type: "custom",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      policy = instance_double(TimeTracking::DestinationPolicy)
      allow(policy).to receive(:resolve_public_addresses!)
      timeout_runner = instance_double(Proc)
      allow(timeout_runner).to receive(:call).and_raise(Net::OpenTimeout)

      expect do
        client_for(source, policy: policy, timeout_runner: timeout_runner)
          .time_summary(start_date: "2026-05-01", end_date: "2026-05-15")
      end.to raise_error(TimeTracking::Client::Error, /Could not securely reach/)

      expect(timeout_runner).to have_received(:call).with(be_within(0.1).of(described_class::OPEN_TIMEOUT_SECONDS))
      expect(policy).not_to have_received(:resolve_public_addresses!)
    end
  end

  describe "#record_payroll_batch_processing_event" do
    it "posts an authenticated idempotent processing acknowledgement" do
      source = TimeTrackingSource.create!(
        company: create(:company),
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://time.example.com",
        shared_secret: "secret"
      )
      stub = stub_request(:post, "https://time.example.com/api/v1/payroll/batches/AIRE-PAY-123/processing_events")
        .with(
          headers: { "X-Payroll-Shared-Secret" => "secret", "Content-Type" => "application/json" },
          body: hash_including("event_id" => "event-1", "status" => "imported", "external_system" => "cornerstone_payroll")
        )
        .to_return(status: 201, body: { processing: { status: "imported" } }.to_json, headers: { "Content-Type" => "application/json" })

      client_for(source).record_payroll_batch_processing_event(
        batch_id: "AIRE-PAY-123",
        event_id: "event-1",
        status: "imported",
        occurred_at: "2026-09-02T01:00:00Z",
        external_pay_period_id: "42"
      )

      expect(stub).to have_been_requested.once
    end
  end

  describe "finalized payroll batches" do
    let(:source) do
      TimeTrackingSource.create!(
        company: create(:company),
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://time.example.com/client-a",
        shared_secret: "secret"
      )
    end

    it "discovers exact-date batches with both supported shared-secret headers" do
      stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/batches")
        .with(
          query: { start_date: "2026-08-16", end_date: "2026-08-31" },
          headers: { "X-Shared-Secret" => "secret", "X-Payroll-Shared-Secret" => "secret" }
        )
        .to_return(status: 200, body: { payroll_batches: [] }.to_json, headers: { "Content-Type" => "application/json" })

      result = client_for(source).payroll_batches(start_date: "2026-08-16", end_date: "2026-08-31")

      expect(result).to eq("payroll_batches" => [])
      expect(stub).to have_been_requested.once
    end

    it "retrieves a stable batch ID and verifies source identity" do
      stub = stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/batches/AIRE-PAY-001")
        .to_return(
          status: 200,
          body: { source: "aire_services", batch_id: "AIRE-PAY-001" }.to_json,
          headers: { "Content-Type" => "application/json" }
        )

      result = client_for(source).payroll_batch(batch_id: "AIRE-PAY-001")

      expect(result["batch_id"]).to eq("AIRE-PAY-001")
      expect(stub).to have_been_requested.once
    end

    it "requires a finalized batch to match the pinned source installation" do
      instance_id = SecureRandom.uuid
      source.update!(
        expected_source_instance_id: instance_id,
        source_protocol: "shimizu_time_payroll",
        source_protocol_version: "1.0",
        source_capabilities: [ "finalized_batch_v2" ],
        identity_verified_at: Time.current
      )
      integration = {
        protocol: "shimizu_time_payroll",
        protocol_version: "1.0",
        source_instance_id: instance_id,
        capabilities: [ "finalized_batch_v2" ]
      }
      stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/batches/AIRE-PAY-001")
        .to_return(
          { status: 200, body: { source: "aire_services", export: { integration: integration } }.to_json,
            headers: { "Content-Type" => "application/json" } },
          { status: 200, body: { source: "aire_services", export: { integration: integration.merge(source_instance_id: SecureRandom.uuid) } }.to_json,
            headers: { "Content-Type" => "application/json" } },
          { status: 200, body: { source: "aire_services", export: {} }.to_json,
            headers: { "Content-Type" => "application/json" } }
        )

      expect(client_for(source).payroll_batch(batch_id: "AIRE-PAY-001").dig("export", "integration", "source_instance_id"))
        .to eq(instance_id)
      expect do
        client_for(source).payroll_batch(batch_id: "AIRE-PAY-001")
      end.to raise_error(TimeTracking::Client::Error, /installation identity changed/i)
      expect do
        client_for(source).payroll_batch(batch_id: "AIRE-PAY-001")
      end.to raise_error(TimeTracking::Client::Error, /omitted its pinned installation identity/i)
    end

    it "rejects unsafe batch identifiers before making a request" do
      request = stub_request(:get, %r{time\.example\.com})

      [ "../admin", ".", "..." ].each do |batch_id|
        expect do
          client_for(source).payroll_batch(batch_id: batch_id)
        end.to raise_error(TimeTracking::Client::Error, /Invalid payroll batch ID/)
      end
      expect(request).not_to have_been_requested
    end

    it "rejects a malformed batch list" do
      stub_request(:get, "https://time.example.com/client-a/api/v1/payroll/batches")
        .with(query: { start_date: "2026-08-16", end_date: "2026-08-31" })
        .to_return(status: 200, body: { payroll_batches: {} }.to_json, headers: { "Content-Type" => "application/json" })

      expect do
        client_for(source).payroll_batches(start_date: "2026-08-16", end_date: "2026-08-31")
      end.to raise_error(TimeTracking::Client::Error, /invalid payroll batch list/)
    end
  end
end
