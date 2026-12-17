# frozen_string_literal: true

require_relative "external_workforce_conversion_helpers"

# A demo company's retained AIRE evidence for the p5.01 (#897) specs: one
# worker mapped to a Payroll employee, a time entry with two source revisions,
# a finalized batch with its entry and payment event, and an original pay
# statement, imported, matched, converted into statement and obligation
# evidence and verified.
module WorkforceEvidenceHelpers
  include ExternalWorkforceConversionHelpers

  def retained_workforce_evidence!(company:, owner:, employee:, pay_period:, key: "aire-retained-2026-12-07")
    uuid = SecureRandom.uuid
    entry = aire_time_entry(501, user_id: 11, work_date: "2026-11-03")
    records = [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: uuid)),
      bundle_record("time_entry", entry),
      bundle_record("time_entry_revision", aire_revision(901, source_time_entry_id: 501, source_version: 1, snapshot: entry)),
      bundle_record("time_entry_revision", aire_revision(902, source_time_entry_id: 501, source_version: 2, snapshot: entry)),
      bundle_record("payroll_calendar_period", aire_calendar_period(1, external_pay_period_id: pay_period.id, payroll_batch_id: 101)),
      bundle_record("payroll_batch", aire_payroll_batch(101, public_id: "batch_ret_nov1")),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11, source_user_uuid: uuid)),
      bundle_record("payroll_entry_processing_event", aire_entry_processing_event(302, payroll_batch_id: 101, source_time_entry_id: 501,
        source_user_uuid: uuid, external_pay_period_id: pay_period.id)),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-ret-001"))
    ]
    enable_phone_clock_for!(company, owner) if company.demo?
    snapshot = import_history!(company, owner, records, key: key)
    match_worker!(company, owner, 11, employee)
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::StatementObligationConverter.new.convert!(company: company, snapshot_id: snapshot.id,
        authorize: ->(_locked) { owner })
      ExternalWorkforceHistory::SnapshotVerifier.new.verify!(company: company, snapshot_id: snapshot.id, authorize: ->(_locked) { owner })
      snapshot.reload
    end
  end

  def with_archive_flag(value = "true")
    saved = ENV[Timekeeping::Retirement::WorkforceEvidenceGate::FLAG]
    ENV[Timekeeping::Retirement::WorkforceEvidenceGate::FLAG] = value
    yield
  ensure
    ENV[Timekeeping::Retirement::WorkforceEvidenceGate::FLAG] = saved
  end
end
