# frozen_string_literal: true

module Timekeeping
  module HandoffRehearsal
    # Safe admin API serializer for clock handoff readiness evaluations and
    # rehearsals (p3.17, #890). Exposes dates, counts, checksums, codes,
    # dispositions, deadlines, and paying-path proofs — never secrets or SSNs.
    module Presenter
      REHEARSAL_LIMIT = 20

      module_function

      def index(company:)
        rehearsals = TimekeepingHandoffRehearsal.where(company_id: company.id).newest_first.limit(REHEARSAL_LIMIT)
        fence = Timekeeping::PeriodOwnershipFence.fence_for(company)
        {
          contract_version: CONTRACT_VERSION,
          fence_state: fence&.state || "unconfigured",
          fence_generation: fence&.activation_generation || 0,
          native_effective_on: fence&.native_effective_on&.iso8601,
          rehearsals: rehearsals.map { |record| rehearsal_summary(record) }
        }
      end

      def show(rehearsal)
        rehearsal_summary(rehearsal).merge(
          items: rehearsal.items.map { |item| present_item(item) }
        )
      end

      def evaluation(eval_result)
        {
          contract_version: CONTRACT_VERSION,
          company_id: eval_result.company_id,
          native_effective_on: eval_result.native_effective_on.iso8601,
          fence_state: eval_result.fence_state,
          fence_generation: eval_result.fence_generation,
          outcome: eval_result.outcome,
          blocking_count: eval_result.blocking_count,
          blocking_codes: eval_result.blocking_codes,
          inventory_checksum: eval_result.inventory_checksum,
          clearance_digest: eval_result.clearance_digest,
          disburses_money: false,
          checks: eval_result.checks,
          invariants: eval_result.invariants,
          summary: eval_result.summary,
          items: eval_result.items.map { |item| present_item_hash(item) }
        }
      end

      def rehearsal_summary(record)
        {
          id: record.id,
          contract_version: CONTRACT_VERSION,
          mode: record.mode,
          rehearsal_only: record.rehearsal_only,
          disburses_money: record.disburses_money,
          native_effective_on: record.native_effective_on.iso8601,
          fence_id: record.fence_id,
          fence_generation: record.fence_generation,
          outcome: record.outcome,
          blocking_count: record.blocking_count,
          blocking_codes: record.blocking_codes,
          inventory_checksum: record.inventory_checksum,
          clearance_digest: record.clearance_digest,
          checks: record.check_results,
          summary: record.summary,
          actor_user_id: record.actor_user_id,
          request_id: record.request_id,
          reason: record.reason,
          created_at: record.created_at.iso8601
        }
      end

      def present_item(item)
        {
          id: item.id,
          check_code: item.check_code,
          item_key: item.item_key,
          source_record_type: item.source_record_type,
          source_record_id: item.source_record_id,
          status: item.status,
          blocking: item.blocking,
          blocking_code: item.blocking_code,
          disposition: item.disposition,
          owner_user_id: item.owner_user_id,
          owner_label: item.owner_label,
          deadline_on: item.deadline_on&.iso8601,
          paying_path: item.paying_path,
          paying_path_count: item.paying_path_count,
          evidence_checksum: item.evidence_checksum,
          details: item.details
        }
      end

      def present_item_hash(item)
        {
          check_code: item[:check_code],
          item_key: item[:item_key],
          source_record_type: item[:source_record_type],
          source_record_id: item[:source_record_id],
          status: item[:status],
          blocking: item[:blocking],
          blocking_code: item[:blocking_code],
          disposition: item[:disposition],
          owner_user_id: item[:owner_user_id],
          owner_label: item[:owner_label],
          deadline_on: item[:deadline_on]&.iso8601,
          paying_path: item[:paying_path],
          paying_path_count: item[:paying_path_count],
          evidence_checksum: item[:evidence_checksum],
          details: item[:details]
        }
      end
    end
  end
end
