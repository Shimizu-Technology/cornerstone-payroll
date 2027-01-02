# frozen_string_literal: true

module PayrollRunReceipts
  # Formats a frozen PayrollRunReceipt for staff or client audiences.
  # Staff receives all lifecycle actors and voided-after-commit banner metadata.
  # Clients receive review-package-matched approval evidence and committed_at
  # attributed to Cornerstone Payroll, omitting internal-only staff names
  # (calculated_by, staff_approved_by, committed_by).
  class Presenter
    APPROVAL_METHOD_LABELS = {
      "client_portal" => "Client portal",
      "email_attestation" => "Email attestation",
      "cornerstone_override" => "Cornerstone override",
      "not_required" => "Not required"
    }.freeze

    RUN_KIND_LABELS = {
      "regular" => "Regular payroll",
      "off_cycle" => "Off-cycle payroll",
      "corrective_paycheck" => "Corrective paycheck"
    }.freeze

    def self.call(receipt, audience: :staff)
      new(receipt, audience: audience).call
    end

    def initialize(receipt, audience: :staff)
      @receipt = receipt
      @audience = audience.to_sym
      raise ArgumentError, "Unknown audience: #{audience}" unless %i[staff client].include?(@audience)
    end

    def call
      snapshot = receipt.snapshot.is_a?(Hash) ? receipt.snapshot : {}
      pay_period = receipt.pay_period
      voided = staff? && pay_period.voided?
      voided_at_chst = voided ? guam_time(PayrollRunReceipt.format_chst(pay_period.voided_at)) : nil
      client_approved = snapshot.dig("lifecycle", "client_approved") || {}
      committed = snapshot.dig("lifecycle", "committed") || {}

      payload = {
        id: receipt.id,
        company_id: receipt.company_id,
        pay_period_id: receipt.pay_period_id,
        receipt_number: receipt.receipt_number,
        run_kind: receipt.run_kind,
        run_kind_label: RUN_KIND_LABELS.fetch(receipt.run_kind, receipt.run_kind.to_s.humanize),
        title: receipt.title,
        review_revision: receipt.review_revision,
        review_calculation_checksum: receipt.review_calculation_checksum,
        review_checksum_short: receipt.review_calculation_checksum&.first(12),
        issued_at: receipt.issued_at&.utc&.iso8601,
        issued_at_chst: guam_time(PayrollRunReceipt.format_chst(receipt.issued_at)),
        voided: voided,
        company: snapshot["company"] || { "id" => receipt.company_id, "name" => receipt.company.name, "demo" => receipt.company.demo? },
        pay_period: snapshot["pay_period"] || {
          "id" => pay_period.id,
          "start_date" => pay_period.start_date.iso8601,
          "end_date" => pay_period.end_date.iso8601,
          "pay_date" => pay_period.pay_date.iso8601,
          "cycle" => pay_period.cycle,
          "run_purpose" => pay_period.run_purpose,
          "corrects_pay_period_id" => pay_period.corrects_pay_period_id
        },
        totals: snapshot["totals"] || {},
        approval: {
          required: client_approved["required"] == true,
          approval_method: client_approved["approval_method"] || "not_required",
          approval_method_label: APPROVAL_METHOD_LABELS.fetch(client_approved["approval_method"] || "not_required", "Not required"),
          review_revision: receipt.review_revision,
          review_calculation_checksum: receipt.review_calculation_checksum,
          generated_by_name: client_approved["generated_by_name"],
          generated_at: client_approved["generated_at"],
          generated_at_chst: guam_time(client_approved["generated_at_chst"]),
          approved_by_name: client_approved["approved_by_name"],
          approval_recorded_by_name: client_approved["approval_recorded_by_name"],
          override_reason: client_approved["override_reason"],
          approval_notes: client_approved["approval_notes"],
          approval_evidence_reference: client_approved["approval_evidence_reference"],
          approved_at: client_approved["at"],
          approved_at_chst: guam_time(client_approved["at_chst"])
        }
      }

      if staff?
        calculated = snapshot.dig("lifecycle", "calculated") || {}
        staff_approved = snapshot.dig("lifecycle", "staff_approved") || {}
        payload[:voided_at] = voided ? pay_period.voided_at&.utc&.iso8601 : nil
        payload[:voided_at_chst] = voided_at_chst
        payload[:void_banner] = voided ? "VOIDED on #{voided_at_chst || 'unknown date'}" : nil
        payload[:lifecycle] = {
          calculated: {
            actor_id: calculated["actor_id"],
            actor_name: calculated["actor_name"],
            at: calculated["at"],
            at_chst: guam_time(calculated["at_chst"])
          },
          staff_approved: {
            actor_id: staff_approved["actor_id"],
            actor_name: staff_approved["actor_name"],
            at: staff_approved["at"],
            at_chst: guam_time(staff_approved["at_chst"])
          },
          client_approved: {
            approval_method: client_approved["approval_method"] || "not_required",
            generated_by_id: client_approved["generated_by_id"],
            generated_by_name: client_approved["generated_by_name"],
            approved_by_id: client_approved["approved_by_id"],
            approved_by_name: client_approved["approved_by_name"],
            approval_recorded_by_id: client_approved["approval_recorded_by_id"],
            approval_recorded_by_name: client_approved["approval_recorded_by_name"],
            override_reason: client_approved["override_reason"],
            approval_notes: client_approved["approval_notes"],
            approval_evidence_reference: client_approved["approval_evidence_reference"],
            at: client_approved["at"],
            at_chst: guam_time(client_approved["at_chst"])
          },
          committed: {
            actor_id: committed["actor_id"],
            actor_name: committed["actor_name"],
            at: committed["at"],
            at_chst: guam_time(committed["at_chst"])
          }
        }
      else
        payload[:lifecycle] = {
          client_approved: {
            approval_method: client_approved["approval_method"] || "not_required",
            generated_by_name: client_approved["generated_by_name"],
            approved_by_name: client_approved["approved_by_name"],
            approval_recorded_by_name: client_approved["approval_recorded_by_name"],
            override_reason: client_approved["override_reason"],
            approval_notes: client_approved["approval_notes"],
            approval_evidence_reference: client_approved["approval_evidence_reference"],
            at: client_approved["at"],
            at_chst: guam_time(client_approved["at_chst"])
          },
          committed: {
            actor_name: "Cornerstone Payroll",
            at: committed["at"],
            at_chst: guam_time(committed["at_chst"])
          }
        }
      end

      payload
    end

    private

    attr_reader :receipt, :audience

    def guam_time(text) = PayrollRunReceipt.guam_time_text(text)

    def staff?
      audience == :staff
    end
  end
end
