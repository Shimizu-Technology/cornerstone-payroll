# frozen_string_literal: true

# Records one handoff (date, method, attestation) for several paychecks in a
# pay period. "Record issued" attests that specific physical checks were
# released, so each check arrives with the number, net amount and instrument
# fingerprint (CheckIssueReview) the person reviewed. Under the check write
# lock every check row is locked in ascending id order, compared with what
# was reviewed, and recorded through PayrollItem#deliver_locked!, the same
# code one check uses. All or nothing: any refusal records none.
class CheckDeliveryBatch
  # Bounded by spec/requests/check_delivery_batch_budget_spec.rb: checks are
  # rendered before the company lock, then 8 queries per check under it.
  MAX_CHECKS = 100
  ROW_SHAPE_MESSAGE = "Each check needs its payroll item, check number, amount and review fingerprint"

  Result = Struct.new(:items, :recorded, keyword_init: true) do
    def already_delivered_count = items.size - recorded.size
  end

  # checks: [{ payroll_item_id:, check_number:, net_pay:, fingerprint: }]
  # on_recorded: called with each newly delivered item, inside the transaction.
  def initialize(pay_period:, user:, checks:, delivered_on:, delivery_method:, attestation:,
    evidence_reference: nil, note: nil, year_change_confirmed: false, ip_address: nil, on_recorded: nil)
    @pay_period = pay_period
    @user = user
    @checks = checks
    @delivered_on = delivered_on
    @delivery_method = delivery_method
    @attestation = attestation
    @evidence_reference = evidence_reference
    @note = note
    @year_change_confirmed = year_change_confirmed
    @ip_address = ip_address
    @on_recorded = on_recorded
  end

  def call
    raise ArgumentError, "Check actions are only available for committed pay periods" unless @pay_period.committed?

    reviewed = reviewed_checks
    effective_on = PayrollItem.delivery_issue_date!(delivered_on: @delivered_on, delivery_method: @delivery_method, attestation: @attestation)
    year_confirmed = PayrollItem.check_issue_date_for_period!(effective_on, @pay_period, year_change_confirmed: @year_change_confirmed)

    # Rendering each check is the slow part; do it before the locks. The
    # locked review re-renders any check whose inputs changed meanwhile.
    prerendered = CheckIssueReview.new(@pay_period.payroll_items.where(id: reviewed.keys).order(:id).to_a).render_all
    items = nil
    recorded = []
    ApplicationRecord.transaction do
      CheckWriteLock.lock!(company_id: @pay_period.company_id, pay_period_ids: [ @pay_period.id ])
      # One fenced native-time verification covers every check (p2.10).
      PayrollSourceFreshness.fence_release!(@pay_period) do
        # LiveLegacyWork's company lock (already satisfied) so each prior-period
        # check goes through LegacyContinuityGuard as one check does (p4.02).
        Timekeeping::Cutover::LiveLegacyWork.with_company_lock(@pay_period.company) do
          items = @pay_period.payroll_items.where(id: reviewed.keys).order(:id).lock.to_a
          raise ArgumentError, "Some of these checks are not part of this pay period. Refresh and try again." unless items.size == reviewed.size

          # Loads rendering inputs, instrument and delivery events and packages
          # once for the batch, reusing what was rendered before the locks.
          review = CheckIssueReview.new(items, prerendered: prerendered)
          # p5.04: every check's retirement proofs in one query, not one per check.
          Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.preloading_retirements(@pay_period.company, items.map(&:id)) do
            items.each do |item|
              next unless deliver(item, reviewed.fetch(item.id), effective_on, year_confirmed, review)

              recorded << item
              @on_recorded&.call(item)
            end
          end
        end
      end
    end
    Result.new(items: items, recorded: recorded)
  end

  private

  def deliver(item, reviewed, effective_on, year_confirmed, review)
    result = item.deliver_locked!(
      user: @user, effective_on: effective_on, year_confirmed: year_confirmed, delivery_method: @delivery_method,
      evidence_reference: @evidence_reference, note: @note, ip_address: @ip_address,
      expected_check_number: reviewed.fetch(:check_number), expected_net_pay: reviewed.fetch(:net_pay),
      expected_fingerprint: reviewed.fetch(:fingerprint), review: review
    )
    !result[:already_delivered]
  rescue PayrollItem::ReviewedCheckChanged
    raise
  rescue ArgumentError => e
    raise ArgumentError, "Check ##{item.check_number} for #{item.employee&.full_name || 'this employee'}: #{e.message}. Nothing was recorded."
  end

  def reviewed_checks
    rows = Array(@checks)
    raise ArgumentError, "Choose at least one check to record" if rows.empty?
    raise ArgumentError, "Record #{MAX_CHECKS} checks or fewer at a time" if rows.size > MAX_CHECKS

    rows.each_with_object({}) do |row, reviewed|
      row = row.to_unsafe_h if row.is_a?(ActionController::Parameters)
      raise ArgumentError, ROW_SHAPE_MESSAGE unless row.is_a?(Hash)

      row = row.with_indifferent_access
      id = Integer(row[:payroll_item_id].to_s, 10, exception: false)
      raise ArgumentError, ROW_SHAPE_MESSAGE if id.nil?

      number = row[:check_number].to_s.strip
      amount = PayrollItem.reviewed_amount(row[:net_pay])
      fingerprint = row[:fingerprint].is_a?(String) ? row[:fingerprint].strip : ""
      raise ArgumentError, PayrollItem::REVIEW_REQUIRED_MESSAGE if number.empty? || amount.nil? || fingerprint.empty?

      entry = { check_number: number, net_pay: amount, fingerprint: fingerprint }
      raise PayrollItem::ReviewedCheckChanged if reviewed.key?(id) && reviewed[id] != entry

      reviewed[id] = entry
    end
  end
end
