# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "openssl"
require "timeout"
require "digest"

module TimeTracking
  class Client
    OPEN_TIMEOUT_SECONDS = 5
    READ_TIMEOUT_SECONDS = 15
    TOTAL_RESPONSE_TIMEOUT_SECONDS = 60
    WRITE_TIMEOUT_SECONDS = 15
    MAX_RESPONSE_BYTES = 1.megabyte
    MAX_REMOTE_ERROR_BYTES = 300
    MAX_COCKPIT_EMPLOYEES_PER_PAGE = 100
    MAX_COCKPIT_ENTRIES_PER_PAGE = 250
    AIRE_ACCOUNT_LINK_HOSTS = %w[
      aire-services-guam.netlify.app
      app.aireservicesguam.com
    ].freeze

    def self.for_payroll_actor(source, actor:)
      raise Error, "Sign in as payroll staff before reviewing source hours" unless actor

      delegation = source.delegation_for(actor)
      # A transport or rate-limit failure is not evidence that the account is
      # disconnected. Surface it so callers can retry without a false setup
      # warning or an unauthenticated follow-up request.
      connected = new(source).payroll_account_link(external_actor_id: actor.id)
        .dig("account_link", "connected") == true
      if connected
        new(source, actor: actor)
      elsif delegation.present?
        new(source, delegation: delegation)
      else
        raise Error, "Connect your payroll-capable time tracking account in payroll before reviewing source hours"
      end
    end

    def payroll_command_binding
      if @actor
        { "kind" => "account_link", "actor_id" => @actor.id }
      elsif @delegation
        { "kind" => "delegation", "actor_id" => @delegation.user_id,
          "delegation_id" => @delegation.id, "credential_fingerprint" => Digest::SHA256.hexdigest(@delegation.token) }
      else
        raise Error, "The saved payroll command requires an authenticated actor"
      end
    end

    def self.for_saved_payroll_actor(source, actor:, binding:)
      raise Error, "Retry as the original payroll operator" unless binding.is_a?(Hash) && binding["actor_id"] == actor.id
      if binding["kind"] == "account_link"
        connected = new(source).payroll_account_link(external_actor_id: actor.id).dig("account_link", "connected") == true
        raise Error, "Reconnect the original payroll operator account before retrying the saved match" unless connected

        new(source, actor: actor)
      elsif binding["kind"] == "delegation"
        delegation = source.delegation_for(actor)
        unless delegation && delegation.id == binding["delegation_id"] &&
            Digest::SHA256.hexdigest(delegation.token) == binding["credential_fingerprint"]
          raise Error, "The original saved payroll delegation changed; review it before retrying"
        end

        new(source, delegation: delegation)
      else
        raise Error, "The original saved payroll actor binding is unavailable"
      end
    end

    def initialize(source, delegation: nil, actor: nil, destination_policy: DestinationPolicy.new, http_factory: nil, monotonic_clock: nil, timeout_runner: nil)
      raise Error, Company::DEMO_UNAVAILABLE_MESSAGE if source.company&.demo?
      raise Error, "External time tracking is unavailable in a practice copy" if source.company&.test_workspace?

      @source = source
      @delegation = delegation
      @actor = actor
      @destination_policy = destination_policy
      @http_factory = http_factory || ->(host, port) { Net::HTTP.new(host, port, nil) }
      @monotonic_clock = monotonic_clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @timeout_runner = timeout_runner || ->(seconds, &block) { Timeout.timeout(seconds, Net::OpenTimeout, &block) }
    end

    def time_summary(start_date:, end_date:)
      request_json(time_summary_uri(start_date: start_date, end_date: end_date), validate_source: true)
    end

    def payroll_batches(start_date:, end_date:)
      require_capability!(:finalized_batch_v2)
      payload = request_json(payroll_batches_uri(start_date: start_date, end_date: end_date), validate_source: false)
      raise Error, "#{@source.name} returned an invalid payroll batch list" unless payload["payroll_batches"].is_a?(Array)

      payload
    end

    def payroll_batch(batch_id:)
      require_capability!(:finalized_batch_v2)
      request_json(payroll_batch_uri(batch_id), validate_source: true)
    end

    # deadline_seconds: one budget for the whole call, connecting included,
    # for a caller holding row locks across it (a lock reopen holds its pay
    # period). Without it, the usual open and response timeouts apply.
    def publish_payroll_calendar_period(external_pay_period_id:, payload:, idempotency_key:, deadline_seconds: nil)
      require_capability!(:payroll_calendar_v2)
      request_json(
        payroll_calendar_period_uri(external_pay_period_id),
        validate_source: false,
        method: :put,
        body: payload,
        headers: { "Idempotency-Key" => idempotency_key },
        deadline_seconds: deadline_seconds,
        # Admins see why AIRE refused a calendar (a lock time that arrived too
        # late, say). Other failure bodies stay out of stored errors.
        surface_remote_error: ->(status) { AirePayrollCalendarPublication::REJECTED_RESPONSE_STATUSES.include?(status) }
      )
    end

    def payroll_calendar_period(external_pay_period_id:)
      require_capability!(:payroll_calendar_v2)
      request_json(payroll_calendar_period_uri(external_pay_period_id), validate_source: false)
    end

    def create_payroll_account_link_session(external_actor_id:, external_actor_email:, return_url:)
      StagingOutboundPolicy.frontend_origin!(return_url)
      require_capability!(:account_linking)
      uri = payroll_account_link_sessions_uri
      require_secure_payroll_transport!(uri)
      payload = request_json(
        uri,
        validate_source: false,
        method: :post,
        body: {
          external_actor_id: normalize_external_actor_id(external_actor_id),
          external_actor_email: external_actor_email,
          return_url: return_url
        }
      )
      validate_account_link_authorization_url!(payload)
      payload
    end

    def payroll_account_link(external_actor_id:)
      require_capability!(:account_linking)
      uri = payroll_account_link_uri(external_actor_id)
      require_secure_payroll_transport!(uri)
      request_json(
        uri,
        validate_source: false,
        surface_remote_error: true
      )
    end

    def disconnect_payroll_account_link(external_actor_id:)
      require_capability!(:account_linking)
      uri = payroll_account_link_uri(external_actor_id)
      require_secure_payroll_transport!(uri)
      request_json(
        uri,
        validate_source: false,
        method: :delete,
        surface_remote_error: true
      )
    end

    def payroll_cockpit_late_hours(external_pay_period_id:)
      require_capability!(:payroll_cockpit)
      uri = source_uri("/api/v1/payroll/cockpit/periods/#{normalize_external_pay_period_id(external_pay_period_id)}/late_hours")
      require_secure_payroll_transport!(uri)
      request_json(uri, validate_source: false, headers: payroll_actor_headers, surface_remote_error: true)
    end

    def create_payroll_late_hours(external_pay_period_id:, **payload)
      require_capability!(:payroll_cockpit)
      uri = source_uri("/api/v1/payroll/cockpit/periods/#{normalize_external_pay_period_id(external_pay_period_id)}/late_hours")
      delegated_request_json(uri, body: payload)
    end

    def recover_payroll_late_hours(external_pay_period_id:, source_command_id:, **payload)
      late_hours_resolution(external_pay_period_id, source_command_id, "recover", payload)
    end

    def cancel_payroll_late_hours(external_pay_period_id:, source_command_id:, **payload)
      late_hours_resolution(external_pay_period_id, source_command_id, "cancel", payload)
    end

    def late_hours_resolution(external_pay_period_id, source_command_id, action, payload)
      require_capability!(:payroll_cockpit)
      unless source_command_id.to_s.match?(/\A[0-9a-f-]{36}\z/i)
        raise Error, "Invalid late-hours source command"
      end
      uri = source_uri("/api/v1/payroll/cockpit/periods/#{normalize_external_pay_period_id(external_pay_period_id)}/late_hours/#{source_command_id}/#{action}")
      delegated_request_json(uri, body: payload)
    end
    private :late_hours_resolution

    def payroll_cockpit_period(external_pay_period_id:)
      require_capability!(:payroll_cockpit)
      request_json(payroll_cockpit_period_uri(external_pay_period_id), validate_source: false, surface_remote_error: true)
    end

    def payroll_cockpit_manual_review(start_date:, end_date:, external_pay_period_id: nil)
      require_capability!(:payroll_cockpit)
      query = { start_date: start_date, end_date: end_date }
      query[:external_pay_period_id] = external_pay_period_id if external_pay_period_id.present?
      uri = payroll_cockpit_uri("/manual_review", query)
      require_secure_payroll_transport!(uri)
      request_json(
        uri,
        validate_source: false,
        headers: (@actor.present? || @delegation.present?) ? payroll_actor_headers : {},
        surface_remote_error: true
      )
    end

    def payroll_cockpit_manual_allocations(external_pay_period_id:, page: 1)
      require_capability!(:manual_allocations)
      uri = payroll_cockpit_uri("/manual_allocations", external_pay_period_id: external_pay_period_id, page: page, per_page: 250)
      require_secure_payroll_transport!(uri)
      request_json(uri, validate_source: false, surface_remote_error: true)
    end

    def commit_payroll_manual_allocation(entry_id:, command_id:, expected_version:, source_user_uuid:,
                                         regular_hours:, overtime_hours:, external_pay_period_id:,
                                         external_payroll_item_id:, pay_date:, reason:)
      require_capability!(:manual_allocations)
      delegated_request_json(
        payroll_cockpit_uri("/manual_allocations"),
        body: {
          source_time_entry_id: normalized_cockpit_id(entry_id),
          command_id: command_id,
          expected_version: expected_version,
          source_user_uuid: source_user_uuid,
          regular_hours: regular_hours,
          overtime_hours: overtime_hours,
          external_pay_period_id: external_pay_period_id,
          external_payroll_item_id: external_payroll_item_id,
          pay_date: pay_date,
          reason: reason
        }
      )
    end

    def issue_payroll_manual_allocation(allocation_id:, command_id:, expected_version:,
                                        payment_method:, payment_reference:, payment_effective_on:, occurred_at:, reason:)
      require_capability!(:manual_allocations)
      delegated_request_json(
        payroll_cockpit_uri("/manual_allocations/#{normalized_cockpit_id(allocation_id)}/issue"),
        historical_manual_issue: true,
        body: {
          command_id: command_id,
          expected_version: expected_version,
          payment_method: payment_method,
          payment_reference: payment_reference,
          payment_effective_on: payment_effective_on,
          occurred_at: occurred_at,
          reason: reason
        }
      )
    end

    def cancel_payroll_manual_allocation_payment(allocation_id:, command_id:, expected_version:, occurred_at:, reason:,
                                                  cancellation_evidence_reference:, payment_method:, payment_reference:, payment_effective_on: nil)
      require_capability!(:manual_allocations)
      require_capability!(:payment_cancellation_v1)
      payload = delegated_request_json(
        payroll_cockpit_uri("/manual_allocations/#{normalized_cockpit_id(allocation_id)}/cancel_payment"),
        body: { command_id: command_id, expected_version: expected_version, occurred_at: occurred_at,
          reason: reason, cancellation_evidence_reference: cancellation_evidence_reference,
          payment_method: payment_method, payment_reference: payment_reference,
          payment_effective_on: payment_effective_on }.compact
      )
      validate_verified_cancellation_response!(payload)
      command = payload["command"]
      unless command.is_a?(Hash) && command["id"] == command_id
        raise Error, "#{@source.name} did not acknowledge the saved payment cancellation command"
      end
      payload
    end

    def void_payroll_manual_allocation(allocation_id:, command_id:, expected_version:, occurred_at:, reason:)
      require_capability!(:manual_allocations)
      delegated_request_json(
        payroll_cockpit_uri("/manual_allocations/#{normalized_cockpit_id(allocation_id)}/void"),
        body: { command_id: command_id, expected_version: expected_version, occurred_at: occurred_at, reason: reason }
      )
    end

    def payroll_cockpit_employees(page: 1, per_page: 100, active: nil)
      require_capability!(:employee_directory)
      query = bounded_pagination(page, per_page, maximum: MAX_COCKPIT_EMPLOYEES_PER_PAGE)
      query[:active] = active unless active.nil?
      request_json(payroll_cockpit_uri("/employees", query), validate_source: false, surface_remote_error: true)
    end

    def payroll_cockpit_employee(employee_id:)
      require_capability!(:employee_directory)
      normalized_id = employee_id.to_s
      raise Error, "Invalid source employee ID" unless normalized_id.match?(/\A[1-9]\d*\z/)

      request_json(
        payroll_cockpit_uri("/employees/#{normalized_id}"),
        validate_source: false,
        surface_remote_error: true
      )
    end

    def payroll_employee_periods(employee_id:, source_user_uuid:, start_date: nil, end_date: nil, per_page: 20, cursor: nil)
      require_capability!(:employee_period_evidence_v1)
      query = { source_user_uuid: source_user_uuid, start_date: start_date, end_date: end_date,
        per_page: per_page, cursor: cursor }.compact
      employee_period_request(employee_id, query)
    end

    def payroll_employee_period(employee_id:, period_id:, source_user_uuid:, start_date: nil, end_date: nil, detail_per_page: 100, detail_cursor: nil)
      require_capability!(:employee_period_evidence_v1)
      unless period_id.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
        raise Error, "Invalid employee work period ID"
      end
      query = { source_user_uuid: source_user_uuid, start_date: start_date, end_date: end_date,
        detail_per_page: detail_per_page, detail_cursor: detail_cursor }.compact
      employee_period_request(employee_id, query, period_id: period_id)
    end

    def payroll_cockpit_history_entries(through_work_date:, page: 1, per_page: nil, read_timeout: nil)
      per_page = history_option(per_page || ENV.fetch("AIRE_HISTORY_PAGE_SIZE", "50"), maximum: 250, name: "page size")
      read_timeout = history_option(read_timeout || ENV.fetch("AIRE_HISTORY_READ_TIMEOUT_SECONDS", "60"), maximum: 120, name: "read timeout")
      require_capability!(:payroll_cockpit)
      uri = payroll_cockpit_uri("/history_entries", through_work_date: through_work_date, page: page, per_page: per_page)
      require_secure_payroll_transport!(uri)
      request_json(uri, validate_source: false, headers: payroll_actor_headers, surface_remote_error: true,
        read_timeout: read_timeout, total_response_timeout: read_timeout)
    end

    def payroll_payment_attestations(source_user_uuid: nil, page: 1, start_date: nil, end_date: nil)
      require_capability!(:payment_attestations)
      query = { source_user_uuid: source_user_uuid, page: page, per_page: 250 }.compact
      if start_date.present? || end_date.present?
        require_capability!(:payment_attestation_resolution_v1)
        raise Error, "Both work-period dates are required for payment evidence review" if start_date.blank? || end_date.blank?

        query.merge!(start_date: start_date, end_date: end_date)
      end
      if source_user_uuid.blank? && (start_date.blank? || end_date.blank?)
        raise Error, "A scoped employee or both work-period dates are required for payment evidence review"
      end
      uri = payroll_cockpit_uri("/payment_attestations", query)
      require_secure_payroll_transport!(uri)
      result = request_json(uri, validate_source: false, headers: payroll_actor_headers, surface_remote_error: true)
      if start_date.present? || end_date.present?
        identity = ConnectionIdentity.validate!(source: @source, payload: result)
        raise Error, "Verify this source installation before reviewing period payment evidence" if identity.legacy || !@source.remote_identity_pinned?
        validate_integration_response!(result)
      end
      result
    rescue ConnectionIdentity::Error => e
      raise Error, e.message
    end

    def create_payroll_payment_attestation(source_time_entry_id:, source_user_uuid:, command_id:, expected_version:, reason:)
      require_capability!(:payment_attestations)
      delegated_request_json(payroll_cockpit_uri("/payment_attestations"), body: {
        source_time_entry_id: normalized_cockpit_id(source_time_entry_id), source_user_uuid: source_user_uuid,
        command_id: command_id, expected_version: expected_version, reason: reason
      })
    end

    def retract_payroll_payment_attestation(attestation_id:, command_id:, expected_version:, reason:)
      require_capability!(:payment_attestations)
      delegated_request_json(payroll_cockpit_uri("/payment_attestations/#{normalized_cockpit_id(attestation_id)}/retract"),
        body: { command_id: command_id, expected_version: expected_version, reason: reason })
    end

    def resolve_payroll_payment_attestation(attestation_id:, verified_saved_capability: false, **payload)
      require_capability!(:payment_attestation_resolution_v1) unless verified_saved_capability
      delegated_request_json(payroll_cockpit_uri("/payment_attestations/#{normalized_cockpit_id(attestation_id)}/resolve"), body: payload, historical_manual_issue: verified_saved_capability)
    end

    def payroll_cockpit_time_entry(entry_id:)
      require_capability!(:payroll_cockpit)
      request_json(payroll_cockpit_uri("/time_entries/#{normalized_cockpit_id(entry_id)}"),
        validate_source: false, surface_remote_error: true)
    end

    def payroll_cockpit_time_entries(external_pay_period_id:, page: 1, per_page: 250, employee_id: nil, approval_status: nil)
      require_capability!(:payroll_cockpit)
      query = {
        external_pay_period_id: normalize_external_pay_period_id(external_pay_period_id)
      }.merge(bounded_pagination(page, per_page, maximum: MAX_COCKPIT_ENTRIES_PER_PAGE))
      query[:employee_id] = employee_id if employee_id.present?
      query[:approval_status] = approval_status if approval_status.present?
      request_json(payroll_cockpit_uri("/time_entries", query), validate_source: false, surface_remote_error: true)
    end

    def payroll_cockpit_exceptions(external_pay_period_id:, page: 1, per_page: 250, leave_page: 1, leave_per_page: 100)
      require_capability!(:payroll_cockpit)
      query = {
        external_pay_period_id: normalize_external_pay_period_id(external_pay_period_id)
      }.merge(bounded_pagination(page, per_page, maximum: MAX_COCKPIT_ENTRIES_PER_PAGE))
        .merge(
          bounded_pagination(leave_page, leave_per_page, maximum: MAX_COCKPIT_EMPLOYEES_PER_PAGE)
            .transform_keys { |key| "leave_#{key}".to_sym }
        )
      request_json(payroll_cockpit_uri("/exceptions", query), validate_source: false, surface_remote_error: true)
    end

    def payroll_cockpit_settlement_cases(external_pay_period_id:, page: 1, per_page: 250, status: nil)
      require_capability!(:payroll_cockpit)
      query = {
        external_pay_period_id: normalize_external_pay_period_id(external_pay_period_id)
      }.merge(bounded_pagination(page, per_page, maximum: MAX_COCKPIT_ENTRIES_PER_PAGE))
      query[:status] = status if status.present?
      request_json(payroll_cockpit_uri("/settlement_cases", query), validate_source: false, surface_remote_error: true)
    end

    def approve_payroll_time_entry(entry_id:, command_id:, expected_version:, decision:, reason:)
      require_capability!(:payroll_cockpit)
      delegated_request_json(
        payroll_cockpit_time_entry_approval_uri(entry_id),
        body: {
          command_id: command_id,
          expected_version: expected_version,
          decision: decision,
          reason: reason
        }
      )
    end

    def approve_payroll_overtime(entry_id:, command_id:, expected_version:, decision:, reason:)
      require_capability!(:payroll_cockpit)
      delegated_request_json(
        payroll_cockpit_time_entry_approval_uri(entry_id, overtime: true),
        body: {
          command_id: command_id,
          expected_version: expected_version,
          decision: decision,
          reason: reason
        }
      )
    end

    def correct_payroll_time_entry(entry_id:, command_id:, expected_version:, reason:, attributes:)
      require_capability!(:payroll_cockpit)
      delegated_request_json(
        payroll_cockpit_time_entry_correction_uri(entry_id),
        body: attributes.to_h.merge(
          command_id: command_id,
          expected_version: expected_version,
          reason: reason
        )
      )
    end

    def route_payroll_settlement_case(case_id:, command_id:, expected_version:, reason:, destination_kind:,
                                      target_external_pay_period_id: nil, action_due_on: nil)
      require_capability!(:payroll_cockpit)
      delegated_request_json(
        payroll_cockpit_settlement_case_uri(case_id, action: "route"),
        body: {
          command_id: command_id,
          expected_version: expected_version,
          reason: reason,
          destination_kind: destination_kind,
          target_external_pay_period_id: target_external_pay_period_id,
          action_due_on: action_due_on
        }.compact
      )
    end

    def finalize_payroll_cockpit_period(external_pay_period_id:, command_id:, expected_version:, reason:)
      require_capability!(:payroll_cockpit)
      delegated_request_json(
        payroll_cockpit_finalize_uri(external_pay_period_id),
        body: {
          command_id: command_id,
          expected_version: expected_version,
          reason: reason
        }
      )
    end

    def record_payroll_batch_processing_event(batch_id:, event_id:, status:, occurred_at:, external_pay_period_id:, metadata: {})
      require_capability!(:exact_line_receipts_v2)
      require_capability!(:payment_cancellation_v1) if status == "payment_cancelled"
      request_json(
        payroll_batch_processing_events_uri(batch_id),
        validate_source: false,
        method: :post,
        body: {
          event_id: event_id,
          status: status,
          occurred_at: occurred_at,
          external_system: "cornerstone_payroll",
          external_pay_period_id: external_pay_period_id,
          metadata: metadata
        }
      )
    end

    def record_payroll_entry_processing_event(batch_id:, event_id:, status:, occurred_at:, external_pay_period_id:, external_payroll_item_id:, source_time_entry_id:, source_user_uuid: nil, contract_version: nil, source_line_key: nil, source_kind: nil, total_hours: nil, regular_hours: nil, overtime_hours: nil, payment_method: nil, payment_reference: nil, payment_effective_on: nil, metadata: {})
      require_capability!(:exact_line_receipts_v2)
      require_capability!(:payment_cancellation_v1) if status == "payment_cancelled"
      payload = request_json(
        payroll_batch_processing_events_uri(batch_id),
        validate_source: false,
        method: :post,
        body: {
          event_id: event_id,
          status: status,
          occurred_at: occurred_at,
          external_system: "cornerstone_payroll",
          external_pay_period_id: external_pay_period_id,
          external_payroll_item_id: external_payroll_item_id,
          source_time_entry_id: source_time_entry_id,
          source_user_uuid: source_user_uuid,
          contract_version: contract_version,
          source_line_key: source_line_key,
          source_kind: source_kind,
          total_hours: total_hours,
          regular_hours: regular_hours,
          overtime_hours: overtime_hours,
          payment_method: payment_method,
          payment_reference: payment_reference,
          payment_effective_on: payment_effective_on,
          metadata: metadata
        }.compact
      )
      if status == "payment_cancelled"
        validate_verified_cancellation_response!(payload)
        validate_exact_cancellation_receipt!(payload, expected: {
          event_id: event_id, status: status, occurred_at: occurred_at,
          external_system: "cornerstone_payroll", external_pay_period_id: external_pay_period_id,
          external_payroll_item_id: external_payroll_item_id, source_time_entry_id: source_time_entry_id,
          source_user_uuid: source_user_uuid, contract_version: contract_version,
          source_line_key: source_line_key, source_kind: source_kind,
          total_hours: total_hours, regular_hours: regular_hours, overtime_hours: overtime_hours,
          payment_method: payment_method, payment_reference: payment_reference,
          payment_effective_on: payment_effective_on, metadata: metadata
        })
      end
      payload
    end

    def record_financial_correction_event(batch_id:, payload:, link_request:, binding_id: nil)
      require_capability!(:payroll_obligation_correction_v1)
      raise Error, "Verify the connected Source identity before connecting corrected hours" unless @source.active? && @source.remote_identity_pinned?
      response = request_json(payroll_batch_obligation_events_uri(batch_id), validate_source: false, method: :post, body: payload)
      validate_financial_correction_receipt!(response, expected: payload, link_request: link_request, binding_id: binding_id)
      response
    end

    def validate_financial_correction_receipt!(response, expected:, link_request: expected, binding_id: nil, historical: false)
      require_capability!(:payroll_obligation_correction_v1)
      raise Error, "Verify the active Source identity before using corrected payroll ownership" unless @source.active? && @source.remote_identity_pinned?
      identity = ConnectionIdentity.validate!(source: @source, payload: response)
      raise Error, "Source omitted its verified correction descriptor" if identity.legacy || !identity.capabilities.include?("payroll_obligation_correction_v1")
      validate_integration_response!(response) unless historical
      event = response["entry_processing"]
      valid = event.is_a?(Hash)
      scalar = %w[event_id status external_system external_pay_period_id external_payroll_item_id contract_version
        source_time_entry_id source_user_uuid source_line_key source_kind]
      valid &&= scalar.all? { |key| event[key] == expected[key] }
      valid &&= %w[total_hours regular_hours overtime_hours].all? { |key| exact_decimal?(event[key], expected[key]) }
      valid &&= Time.iso8601(event["occurred_at"].to_s) == Time.iso8601(expected.fetch("occurred_at"))
      metadata = expected.fetch("metadata", {})
      raise Error, "Source correction metadata must be an object" unless metadata.is_a?(Hash)
      metadata = metadata.deep_dup
      metadata["payment_effective_on"] = expected["payment_effective_on"] if expected.key?("payment_effective_on")
      if expected["status"] == "payment_cancelled"
        metadata["original_payment_effective_on_known"] = expected["payment_effective_on"].present?
        metadata["original_payment_effective_on"] = expected["payment_effective_on"].presence
      end
      valid &&= event["metadata"].is_a?(Hash) && event["metadata"] == metadata
      valid &&= %w[payment_method payment_reference payment_effective_on].all? { |key| event[key].presence == expected[key].presence }
      binding = response["obligation_correction"]
      valid &&= binding.is_a?(Hash) && binding["binding_id"].to_s.match?(/\A[1-9]\d*\z/) &&
        binding["request_digest"] == CanonicalPayload.checksum(link_request) &&
        binding["command"] == link_request.fetch("obligation_correction")
      valid &&= binding["binding_id"].to_s == binding_id.to_s if binding_id
      raise Error, "Source did not acknowledge the exact corrected payroll ownership" unless valid
      true
    rescue ConnectionIdentity::Error, ArgumentError, TypeError, KeyError => e
      raise Error, "Source correction receipt needs review: #{e.message}"
    end

    def record_accounting_correction_event(**attributes)
      payload = record_payroll_entry_processing_event(**attributes)
      identity = ConnectionIdentity.validate!(source: @source, payload: payload)
      raise Error, "#{@source.name} omitted its verified accounting receipt descriptor" if identity.legacy
      validate_integration_response!(payload)
      expected = attributes.except(:batch_id).merge(external_system: "cornerstone_payroll")
      receipt = payload["entry_processing"]
      scalar_keys = %i[event_id status external_system external_pay_period_id external_payroll_item_id
        source_time_entry_id source_user_uuid contract_version source_line_key source_kind]
      valid = receipt.is_a?(Hash) && scalar_keys.all? { |key| receipt[key.to_s] == expected[key] }
      valid &&= %i[total_hours regular_hours overtime_hours].all? { |key| exact_decimal?(receipt[key.to_s], expected[key]) }
      valid &&= receipt["metadata"] == expected[:metadata].deep_stringify_keys
      valid &&= %w[payment_method payment_reference payment_effective_on].all? { |key| receipt[key].blank? }
      valid &&= Time.iso8601(receipt["occurred_at"].to_s) == Time.iso8601(expected[:occurred_at])
      raise Error, "#{@source.name} did not acknowledge the exact accounting correction" unless valid
      payload
    rescue ConnectionIdentity::Error, ArgumentError, TypeError
      raise Error, "#{@source.name} returned an invalid accounting correction receipt"
    end

    class Error < StandardError
      attr_reader :response_status

      def initialize(message, response_status: nil)
        @response_status = response_status
        super(message)
      end
    end

    private

    def request_json(uri, validate_source:, method: :get, body: nil, headers: {}, surface_remote_error: false,
                     historical_manual_issue: false, read_timeout: READ_TIMEOUT_SECONDS,
                     total_response_timeout: TOTAL_RESPONSE_TIMEOUT_SECONDS, deadline_seconds: nil)
      ConnectedPayrollMode.require_enabled!
      StagingOutboundPolicy.integration!(uri.to_s)
      request = case method
      when :get then Net::HTTP::Get.new(uri)
      when :post then Net::HTTP::Post.new(uri)
      when :put then Net::HTTP::Put.new(uri)
      when :delete then Net::HTTP::Delete.new(uri)
      else raise ArgumentError, "Unsupported HTTP method"
      end
      request["Accept"] = "application/json"
      request["Accept-Encoding"] = "identity"
      request["X-Shared-Secret"] = @source.shared_secret.to_s
      request["X-Payroll-Shared-Secret"] = @source.shared_secret.to_s
      request["X-Payroll-Source-Instance-Id"] = @source.expected_source_instance_id if @source.remote_identity_pinned?
      headers.each { |key, value| request[key] = value }
      if body
        request["Content-Type"] = "application/json"
        request.body = JSON.generate(body)
      end

      started = @monotonic_clock.call
      call_deadline = deadline_seconds && started + deadline_seconds
      connection_deadline = [ started + OPEN_TIMEOUT_SECONDS, call_deadline ].compact.min
      pinned_ips = resolve_public_addresses(uri, connection_deadline)
      response, body = perform_request(uri, request, pinned_ips, connection_deadline,
        read_timeout: read_timeout, total_response_timeout: total_response_timeout, call_deadline: call_deadline)

      unless response.is_a?(Net::HTTPSuccess)
        surface = surface_remote_error.respond_to?(:call) ? surface_remote_error.call(response.code.to_i) : surface_remote_error
        message = surface ? remote_error_message(response, body) : nil
        raise Error.new(message || "#{@source.name} returned HTTP #{response.code}", response_status: response.code.to_i)
      end
      content_type = response["Content-Type"].to_s.downcase
      raise Error, "#{@source.name} returned a non-JSON response" unless content_type.start_with?("application/json")

      payload = JSON.parse(body)
      raise Error, "#{@source.name} returned an invalid payload" unless payload.is_a?(Hash)

      # Deployed AIRE acknowledgements predate response descriptors. Keep that
      # adapter compatible, while validating any descriptor it returns. Other
      # complete producers must bind every successful response to the pin.
      if validate_source
        validate_source_identity!(payload)
      elsif @source.source_type != "aire_services" || payload["integration"].present? || payload.dig("export", "integration").present?
        validate_integration_response!(payload, historical: historical_manual_issue)
      end
      payload
    rescue JSON::ParserError
      raise Error, "#{@source.name} returned invalid JSON"
    rescue DestinationPolicy::Error => e
      raise Error, "#{@source.name} destination rejected: #{e.message}"
    rescue Timeout::Error, SystemCallError, SocketError, IOError, Net::OpenTimeout, Net::ReadTimeout,
           OpenSSL::SSL::SSLError
      raise Error, "Could not securely reach #{@source.name}"
    end

    def history_option(value, maximum:, name:)
      unless value.to_s.match?(/\A[1-9]\d*\z/) && value.to_i <= maximum
        raise Error, "History #{name} must be an integer from 1 to #{maximum}"
      end

      value.to_i
    end

    def time_summary_uri(start_date:, end_date:)
      uri = source_uri("/api/v1/payroll/time_summary")
      uri.query = URI.encode_www_form(start_date: start_date, end_date: end_date)
      uri
    end

    def payroll_batches_uri(start_date:, end_date:)
      uri = source_uri("/api/v1/payroll/batches")
      uri.query = URI.encode_www_form(start_date: start_date, end_date: end_date)
      uri
    end

    def payroll_batch_uri(batch_id)
      normalized_id = batch_id.to_s
      unless normalized_id.match?(/\A[A-Za-z0-9._-]+\z/) && normalized_id.match?(/[A-Za-z0-9_-]/)
        raise Error, "Invalid payroll batch ID"
      end

      source_uri("/api/v1/payroll/batches/#{normalized_id}")
    end

    def payroll_batch_processing_events_uri(batch_id)
      uri = payroll_batch_uri(batch_id)
      uri.path = "#{uri.path}/processing_events"
      uri
    end

    def payroll_batch_obligation_events_uri(batch_id)
      uri = payroll_batch_uri(batch_id)
      uri.path = "#{uri.path}/obligation_events"
      uri
    end

    def payroll_calendar_period_uri(external_pay_period_id)
      source_uri("/api/v1/payroll/calendar_periods/#{normalize_external_pay_period_id(external_pay_period_id)}")
    end

    def payroll_cockpit_period_uri(external_pay_period_id)
      source_uri("/api/v1/payroll/cockpit/periods/#{normalize_external_pay_period_id(external_pay_period_id)}")
    end

    def payroll_account_link_sessions_uri
      source_uri("/api/v1/payroll/account_link_sessions")
    end

    def payroll_account_link_uri(external_actor_id)
      source_uri("/api/v1/payroll/account_links/#{normalize_external_actor_id(external_actor_id)}")
    end

    def payroll_cockpit_finalize_uri(external_pay_period_id)
      uri = payroll_cockpit_period_uri(external_pay_period_id)
      uri.path = "#{uri.path}/finalize"
      uri
    end

    def payroll_cockpit_time_entry_approval_uri(entry_id, overtime: false)
      normalized_id = entry_id.to_s
      raise Error, "Invalid source time entry ID" unless normalized_id.match?(/\A[1-9]\d*\z/)

      action = overtime ? "overtime_approval" : "approval"
      source_uri("/api/v1/payroll/cockpit/time_entries/#{normalized_id}/#{action}")
    end

    def payroll_cockpit_time_entry_correction_uri(entry_id)
      normalized_id = entry_id.to_s
      raise Error, "Invalid source time entry ID" unless normalized_id.match?(/\A[1-9]\d*\z/)

      source_uri("/api/v1/payroll/cockpit/time_entries/#{normalized_id}/correction")
    end

    def payroll_cockpit_settlement_case_uri(case_id, action: nil)
      normalized_id = case_id.to_s.downcase
      unless normalized_id.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/)
        raise Error, "Invalid source settlement case ID"
      end

      suffix = action ? "/#{action}" : ""
      source_uri("/api/v1/payroll/cockpit/settlement_cases/#{normalized_id}#{suffix}")
    end

    def payroll_cockpit_uri(path, query = nil)
      uri = source_uri("/api/v1/payroll/cockpit#{path}")
      uri.query = URI.encode_www_form(query) if query.present?
      uri
    end

    def bounded_pagination(page, per_page, maximum:)
      {
        page: [ page.to_i, 1 ].max,
        per_page: per_page.to_i.clamp(1, maximum)
      }
    end

    def normalize_external_pay_period_id(value)
      normalized_id = value.to_s.downcase
      unless normalized_id.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/)
        raise Error, "Invalid payroll calendar period ID"
      end

      normalized_id
    end

    def employee_period_request(employee_id, query, period_id: nil)
      uuid = query.fetch(:source_user_uuid).to_s.downcase
      raise Error, "A stable employee identity is required" unless uuid.match?(TimeTrackingSource::UUID_PATTERN)

      suffix = "/employees/#{normalized_cockpit_id(employee_id, label: 'employee')}/periods"
      suffix += "/#{period_id}" if period_id
      uri = payroll_cockpit_uri(suffix, query.merge(source_user_uuid: uuid))
      require_secure_payroll_transport!(uri)
      payload = request_json(uri, validate_source: false, headers: payroll_actor_headers, surface_remote_error: true)
      ConnectionIdentity.validate!(source: @source, payload: payload)
      unless payload.dig("employee", "payroll_integration_id").to_s.downcase == uuid &&
        payload.dig("employee", "id").to_s == employee_id.to_s && payload["contract_version"] == "1.0"
        raise Error, "Employee period evidence does not match the requested identity or contract"
      end
      payload
    rescue ConnectionIdentity::Error => e
      raise Error, e.message
    end

    def normalized_cockpit_id(value, label: "record")
      normalized = value.to_s
      raise Error, "Invalid source #{label} ID" unless normalized.match?(/\A[1-9]\d*\z/)

      normalized
    end


    def normalize_external_actor_id(value)
      normalized_id = value.to_s
      raise Error, "Invalid Cornerstone account ID" unless normalized_id.match?(/\A[1-9]\d*\z/)

      normalized_id
    end

    def delegated_request_json(uri, body:, historical_manual_issue: false)
      headers = payroll_actor_headers
      require_secure_payroll_transport!(uri)

      request_json(
        uri,
        validate_source: false,
        method: :post,
        body: body,
        headers: headers,
        surface_remote_error: true,
        historical_manual_issue: historical_manual_issue
      )
    end

    def payroll_actor_headers
      if @actor.present?
        { (@source.connector.aire_policy? ? "X-Cornerstone-Actor-Id" : "X-Payroll-Actor-Id") => normalize_external_actor_id(@actor.id) }
      else
        token = @delegation&.token.to_s
        raise Error, "Connect your payroll-capable time tracking account before using payroll actions" if token.blank?

        { (@source.connector.aire_policy? ? "X-Aire-Delegation-Token" : "X-Payroll-Delegation-Token") => token }
      end
    end

    def require_capability!(capability)
      @source.connector.require!(capability)
    rescue ArgumentError => e
      raise Error, e.message
    end

    def require_secure_payroll_transport!(uri)
      return if uri.scheme == "https" || development_loopback?(uri) || @destination_policy.staging_private_destination?(uri)

      raise Error, "Payroll actions and account linking require HTTPS"
    end

    def validate_account_link_authorization_url!(payload)
      StagingOutboundPolicy.frontend_origin!(payload["authorization_url"])
      return if StagingOutboundPolicy.staging?
      uri = URI.parse(payload["authorization_url"].to_s)
      allowed_origins = @source.connector.authorization_origins
      allowed_hosts = allowed_origins.map { |origin| URI.parse(origin).host }
      if @source.connector.aire_policy?
        allowed_hosts += ENV.fetch("AIRE_ACCOUNT_LINK_ALLOWED_HOSTS", "").split(",") + [ URI.parse(@source.base_url.to_s).host ]
      end
      allowed_hosts = allowed_hosts.filter_map { |host| DestinationPolicy.normalize_host(host) }.uniq
      secure_url = uri.scheme == "https" && uri.port == 443 && uri.host.present? && uri.userinfo.blank?
      approved_host = allowed_hosts.include?(DestinationPolicy.normalize_host(uri.host))
      return if secure_url && approved_host
      return if development_loopback?(uri)

      raise Error, "#{@source.name} returned an unapproved account-link URL"
    rescue URI::InvalidURIError
      raise Error, "#{@source.name} returned an invalid account-link URL"
    end

    def development_loopback?(uri)
      return false if Rails.env.production?

      host = DestinationPolicy.normalize_host(uri.host)
      host == "localhost" || host.end_with?(".localhost")
    end

    def source_uri(suffix)
      uri = URI.parse(@source.base_url.to_s.strip)
      base_path = uri.path.to_s.chomp("/")
      uri.path = "#{base_path}#{suffix}"
      uri.query = nil
      uri.fragment = nil
      uri
    end

    def resolve_public_addresses(uri, connection_deadline)
      @timeout_runner.call(remaining_timeout!(connection_deadline)) do
        @destination_policy.resolve_public_addresses!(uri)
      end
    end

    def perform_request(uri, request, pinned_ips, connection_deadline, read_timeout:, total_response_timeout:, call_deadline: nil)
      last_connection_error = nil

      pinned_ips.each do |pinned_ip|
        remaining_open_timeout = remaining_timeout(connection_deadline)
        break unless remaining_open_timeout&.positive?

        http = build_http(uri, pinned_ip, open_timeout: remaining_open_timeout, read_timeout: read_timeout)
        begin
          http.start
        rescue SystemCallError, SocketError, Net::OpenTimeout, OpenSSL::SSL::SSLError => e
          last_connection_error = e
          next
        end

        begin
          # What is left of the call's own deadline, when it has one.
          response_timeout = call_deadline ? [ total_response_timeout, remaining_timeout(call_deadline) ].min : total_response_timeout
          raise Net::ReadTimeout unless response_timeout.positive?

          return read_response(http, request, total_response_timeout: response_timeout)
        ensure
          http.finish if http.started?
        end
      end

      raise last_connection_error || Error.new("#{@source.name} has no reachable inspected address")
    end

    def remaining_timeout(connection_deadline)
      connection_deadline - @monotonic_clock.call
    end

    def remaining_timeout!(connection_deadline)
      remaining = remaining_timeout(connection_deadline)
      raise Net::OpenTimeout unless remaining.positive?

      remaining
    end

    def build_http(uri, pinned_ip, open_timeout:, read_timeout:)
      # Pass nil as the proxy address so HTTP_PROXY cannot reroute a request
      # carrying the shared integration secret. `ipaddr` pins the connection
      # to the address that the destination policy inspected, while `address`
      # remains the hostname used for Host and TLS verification.
      http = @http_factory.call(uri.host, uri.port)
      http.ipaddr = pinned_ip
      http.use_ssl = uri.scheme == "https"
      if http.use_ssl?
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.verify_hostname = true
        http.min_version = OpenSSL::SSL::TLS1_2_VERSION
      end
      http.open_timeout = open_timeout
      http.read_timeout = read_timeout
      http.write_timeout = WRITE_TIMEOUT_SECONDS
      http.max_retries = 0
      http
    end

    def read_response(http, request, total_response_timeout:)
      response = nil
      body = +""
      # Per-read timeouts reset on each chunk; cap the whole request/body while
      # calendar callers hold the source lock. Timeout is translated to the same
      # retryable transport error, and perform_request always closes the socket.
      Timeout.timeout(total_response_timeout, Net::ReadTimeout) do
        http.request(request) do |streamed_response|
          response = streamed_response
          declared_size = streamed_response["Content-Length"].presence&.to_i
          raise Error, "#{@source.name} response exceeded #{MAX_RESPONSE_BYTES} bytes" if declared_size&.>(MAX_RESPONSE_BYTES)

          streamed_response.read_body do |chunk|
            body << chunk
            raise Error, "#{@source.name} response exceeded #{MAX_RESPONSE_BYTES} bytes" if body.bytesize > MAX_RESPONSE_BYTES
          end
        end
      end

      [ response, body ]
    end

    def remote_error_message(response, body)
      return unless response["Content-Type"].to_s.downcase.start_with?("application/json")

      payload = JSON.parse(body)
      return unless payload.is_a?(Hash)

      message = payload["error"]
      return unless message.is_a?(String) && message.present?

      normalized = message.encode("UTF-8", invalid: :replace, undef: :replace, replace: "").strip
      return if normalized.bytesize > MAX_REMOTE_ERROR_BYTES

      "#{@source.name}: #{normalized}"
    rescue JSON::ParserError
      nil
    end

    def validate_exact_cancellation_receipt!(payload, expected:)
      receipt = payload["entry_processing"]
      keys = %i[event_id status external_system external_pay_period_id external_payroll_item_id source_time_entry_id
        source_user_uuid contract_version source_line_key source_kind payment_method payment_reference payment_effective_on]
      valid = receipt.is_a?(Hash) && keys.all? { |key| receipt[key.to_s] == expected[key] }
      valid &&= %i[total_hours regular_hours overtime_hours].all? do |key|
        exact_decimal?(receipt[key.to_s], expected[key])
      end
      actual_metadata = receipt.is_a?(Hash) ? receipt["metadata"] : nil
      valid &&= actual_metadata.is_a?(Hash) && expected.fetch(:metadata).deep_stringify_keys.all? do |key, value|
        actual_metadata[key] == value
      end
      valid &&= receipt["occurred_at"].is_a?(String) &&
        Time.iso8601(receipt["occurred_at"]) == Time.iso8601(expected.fetch(:occurred_at))
      raise Error, "#{@source.name} did not acknowledge the exact cancelled payment receipt" unless valid
    rescue ArgumentError, TypeError
      raise Error, "#{@source.name} returned an invalid cancelled payment receipt"
    end

    def exact_decimal?(actual, expected)
      return false unless actual.is_a?(String) || actual.is_a?(Numeric)

      amount = BigDecimal(actual.to_s)
      wanted = BigDecimal(expected.to_s)
      amount.finite? && wanted.finite? && amount == wanted
    rescue ArgumentError, TypeError
      false
    end

    def validate_verified_cancellation_response!(payload)
      result = ConnectionIdentity.validate!(source: @source, payload: payload)
      raise Error, "#{@source.name} omitted its verified payment cancellation descriptor" if result.legacy

      validate_integration_response!(payload)
    rescue ConnectionIdentity::Error => e
      raise Error, e.message
    end

    def validate_integration_response!(payload, historical: false)
      result = ConnectionIdentity.validate!(source: @source, payload: payload)
      if @source.source_type != "aire_services" && result.legacy
        raise Error, "#{@source.name} omitted its verified integration descriptor"
      end
      # A response may narrow support only after a fresh operator connection
      # verification. Manual ISSUE replay is checked against its saved original
      # contract by ManualAllocationService; installation validation still applies.
      if !historical && @source.remote_identity_pinned? && !result.legacy &&
        (result.protocol != @source.source_protocol || result.protocol_version != @source.source_protocol_version ||
          result.capabilities != @source.source_capabilities.sort || result.policy_constraints != @source.source_policy_constraints)
        raise Error, "#{@source.name} integration contract changed; test the connection before continuing"
      end
    rescue ConnectionIdentity::Error => e
      raise Error, e.message
    end

    def validate_source_identity!(payload)
      validate_declared_source_type!(payload) if @source.connector.source_identifier.present?
      ConnectionIdentity.validate!(source: @source, payload: payload)
    rescue ConnectionIdentity::Error => e
      raise Error, e.message
    end

    def validate_declared_source_type!(payload)
      raise Error, "#{@source.name} response omitted source identity" if payload["source"].blank?

      returned_source = payload["source"].to_s
      return if returned_source == @source.connector.source_identifier

      raise Error, "#{@source.name} responded as #{returned_source.presence || 'an unknown source'}, expected #{@source.connector.source_identifier}"
    end
  end
end
