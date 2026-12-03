# frozen_string_literal: true

class PayrollBridgeOverlapRecorder
  class StaleReview < StandardError; end
  class TargetClaimed < StandardError; end
  class InvalidDecision < StandardError; end

  STALE_MESSAGE = "This paycheck or its review changed. Refresh the evidence before saving a decision."
  INVALID_MESSAGE = "This decision no longer matches the paycheck or opening balance. Refresh the paycheck details and try again."

  def initialize(company:, year:, input:)
    @company = company
    @year = year
    @input = input
  end

  def call
    # Bridge application, W-2 sign-off and stub posting already serialize
    # against the company. Keep the append and the stub recheck in that lock.
    @company.with_lock(requires_new: true) do
      actor = yield
      overlaps = PayrollBridgeOverlap.new(company_id: @company.id, year: @year).call
      overlap = overlaps.find { |entry| entry.payroll_item.id == item_id && entry.batch_id == batch_id }
      require_current_review!(overlap)
      target_id, reviewed_ids = validate_decision!(overlap)
      # Stubs posted under a decision that an edit later retired may still print it,
      # so a re-decision after retirement always rechecks them.
      retired = overlap.latest_decision.present? && overlap.latest_decision != overlap.active_decision
      previously_counted = overlap.counts_in_statement?(overlap.active_decision&.disposition)
      release_stale_claims!(overlaps, target_id) if target_id

      decision = PayrollBridgeOverlapDecision.create!(
        company: @company, employee_id: overlap.payroll_item.employee_id, payroll_item_id: item_id,
        historical_import_batch_id: batch_id, historical_ytd_bridge_id: overlap.bridge.id, bridge_revision: overlap.bridge.revision,
        tax_year: @year, disposition: @input[:disposition], historical_paycheck_id: target_id, reviewed_paycheck_ids: reviewed_ids,
        supersedes_id: overlap.latest_decision&.id, evidence_digest: overlap.decision_digest,
        evidence: overlap.evidence, reason: @input[:reason].to_s.strip, recorded_by: actor, recorded_by_name: actor.name
      )
      mark_stubs_due!(overlap) if retired || previously_counted != overlap.counts_in_statement?(decision.disposition)
      decision
    end
  rescue ActiveRecord::RecordNotUnique => e
    constraint = e.cause&.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
    case constraint
    when "idx_bridge_overlap_active_duplicate"
      raise TargetClaimed, "That imported paycheck is already linked to another Cornerstone paycheck."
    when "idx_bridge_overlap_active_native"
      raise TargetClaimed, "This Cornerstone paycheck is already linked to another imported paycheck."
    end

    raise StaleReview, STALE_MESSAGE
  rescue ActiveRecord::InvalidForeignKey
    raise InvalidDecision, INVALID_MESSAGE
  rescue ActiveRecord::StatementInvalid => e
    raise unless e.cause.is_a?(PG::CheckViolation)

    raise InvalidDecision, INVALID_MESSAGE
  end

  private

  def item_id = parse_id(@input[:payroll_item_id])
  def batch_id = parse_id(@input[:historical_import_batch_id])

  def parse_id(value)
    return value if value.is_a?(Integer)
    return unless value.is_a?(String) && value.match?(/\A[0-9]+\z/)

    Integer(value, 10, exception: false)
  end

  def require_current_review!(overlap)
    raw_head = @input[:supersedes_id]
    expected_head = parse_id(raw_head)
    raise StaleReview, STALE_MESSAGE if !raw_head.nil? && expected_head.nil?

    unless overlap && overlap.bridge.id == parse_id(@input[:historical_ytd_bridge_id]) &&
        overlap.bridge.revision == parse_id(@input[:bridge_revision]) &&
        overlap.decision_digest == @input[:evidence_digest] && overlap.latest_decision&.id == expected_head
      raise StaleReview, STALE_MESSAGE
    end
  end

  def validate_decision!(overlap)
    disposition = @input[:disposition]
    raise ArgumentError, "Choose a decision." unless PayrollBridgeOverlapDecision::DISPOSITIONS.include?(disposition)
    reason = @input[:reason].to_s.strip
    raise ArgumentError, "Enter a reason of 1 to 2,000 characters." unless reason.length.in?(1..2000)

    target_id = parse_id(@input[:historical_paycheck_id])
    if disposition == "duplicate" && !overlap.duplicate_candidate_ids.include?(target_id)
      raise ArgumentError, "Choose a paycheck from this employee's opening balance."
    elsif disposition != "duplicate" && !@input[:historical_paycheck_id].nil?
      raise ArgumentError, "An imported paycheck can only be selected for a duplicate decision."
    end

    reviewed_ids = Array(@input[:reviewed_paycheck_ids]).map { |id| parse_id(id) }
    expected_ids = disposition == "distinct" ? overlap.reviewed_paycheck_ids : []
    unless reviewed_ids == expected_ids
      raise ArgumentError, "Confirm which imported paychecks you reviewed before saving."
    end

    [ target_id, reviewed_ids ]
  end

  # Recheck the projection under the company lock before claiming a target.
  def release_stale_claims!(overlaps, target_id)
    heads = PayrollBridgeOverlapHead.where(company_id: @company.id).where.not(historical_paycheck_id: nil)
    claims = heads.where(historical_paycheck_id: target_id).or(heads.where(payroll_item_id: item_id))
    active_ids = overlaps.filter_map { |entry| entry.active_decision&.id }
    claims.where.not(decision_id: active_ids).delete_all
  end

  def mark_stubs_due!(overlap)
    item = overlap.payroll_item
    date = item.pay_period.pay_date
    periods = PayPeriod.reportable_committed.where(company_id: @company.id, pay_date: date..Date.new(@year, 12, 31))
      .where("pay_date > :date OR (pay_date = :date AND id >= :id)", date: date, id: item.pay_period_id)
    item_ids = PayrollItem.financially_reportable.where(company_id: @company.id, employee_id: item.employee_id,
      pay_period_id: periods.select(:id)).pluck(:id)
    PayrollYtdSnapshotRefresh.mark_stubs_due!(item_ids)
  end
end
