# frozen_string_literal: true

require "digest"

class CheckNumberRelease
  class Error < ArgumentError; end

  # Load each kind of evidence once for the run. Locked writers call this
  # again with the rows they just locked.
  class RunEvidence
    attr_reader :events, :files, :bank_activity, :duplicates, :time_sources

    def initialize(items, pay_period)
      ids = items.map(&:id)
      company_id = pay_period.company_id
      numbers = items.filter_map { |item| CheckNumberIdentity.normalize(item.check_number) }.uniq
      @events = CheckEvent.where(company_id:, payroll_item_id: ids).order(:id).to_a.group_by(&:payroll_item_id)
      @files = saved_files(pay_period, ids.to_set)
      @bank_activity = CheckReconciliationEvent.where(company_id:, payroll_item_id: ids).distinct.pluck(:payroll_item_id).to_set |
        CheckNonClearingProof.where(company_id:, payroll_item_id: ids).distinct.pluck(:payroll_item_id)
      @duplicates = NonEmployeeCheckSupersession.where(payroll_item_id: ids).distinct.pluck(:payroll_item_id).to_set
      @time_sources = [ TimeTrackingEntryAllocation, TimeTrackingManualAllocation, TimeTrackingFinancialCorrectionLink ]
        .flat_map { |model| model.where(payroll_item_id: ids).distinct.pluck(:payroll_item_id) }.to_set
      related_events = CheckEvent.where(company_id:, event_type: CheckEvent::PRINTED_OR_ISSUED)
      @paycheck_owners = CheckNumberIdentity.matching(related_events, :check_number, numbers)
        .distinct.pluck(:check_number, :payroll_item_id).group_by { |number, _| CheckNumberIdentity.normalize(number) }
      payments = NonEmployeeCheck.where(company_id:, payment_method: "check")
      exposed_payments = payments.where.not(printed_at: nil).or(payments.where.not(paid_at: nil))
      @payment_numbers = CheckNumberIdentity.identities(exposed_payments, :check_number, numbers) |
        historical_payment_numbers(company_id, numbers)
    end

    def used_by_another_check?(item)
      number = CheckNumberIdentity.normalize(item.check_number)
      @payment_numbers.include?(number) || @paycheck_owners.fetch(number, []).any? { |_, owner_id| owner_id != item.id }
    end

    private

    def historical_payment_numbers(company_id, numbers)
      logs = AuditLog.where(company_id:, record_type: "non_employee_checks",
        action: [ NonEmployeeCheckDetails::PRINTED_ACTION, "non_employee_checks#paid" ])
      value = Arel::Nodes::InfixOperation.new("->>", AuditLog.arel_table[:metadata], Arel::Nodes.build_quoted("check_number"))
      identity = CheckNumberIdentity.expression_for_value(value)
      logs.where(identity.in(numbers)).distinct.pluck(identity).to_set
    end

    def saved_files(pay_period, ids)
      files = Hash.new { |hash, key| hash[key] = [] }
      CheckPrintRun.where(company_id: pay_period.company_id, pay_period_id: pay_period.id).order(:id)
        .pluck(:id, :generated_at, :status, :manifest).each do |id, at, status, manifest|
          manifest.filter_map { |source| source["source_id"] if source["source_type"] == "payroll_item" }.uniq.each do |source_id|
            files[source_id] << { id:, at:, status: } if ids.include?(source_id)
          end
        end
      files
    end
  end

  def self.previews(items, pay_period:, run_void: false)
    return {} if items.empty?

    evidence = RunEvidence.new(items, pay_period)
    items.to_h { |item| [ item.id, new(item, pay_period:, run_void:, evidence:).preview ] }
  end

  def self.prepare_run!(pay_period, confirmations)
    return [] if confirmations.blank?

    unless confirmations.is_a?(Array) && confirmations.all?(Hash)
      raise Error, "Review each number before releasing it"
    end
    ids = confirmations.map { |entry| entry["payroll_item_id"].to_s }
    unless ids.uniq.size == ids.size && ids.all? { |id| id.match?(/\A[1-9]\d*\z/) }
      raise Error, "Choose each paycheck only once"
    end
    CheckWriteLock.lock!(company_id: pay_period.company_id, pay_period_ids: [ pay_period.id ])
    items = pay_period.payroll_items.reportable.where(id: ids).order(:id).lock.index_by { |item| item.id.to_s }
    raise Error, "One of these checks no longer belongs to this payroll" unless items.size == ids.size

    evidence = RunEvidence.new(items.values, pay_period)
    ids.zip(confirmations).map do |id, confirmation|
      new(items.fetch(id), pay_period:, run_void: true, evidence:).tap { |review| review.verify!(confirmation) }
    end
  end

  def self.release_existing!(item, confirmation)
    ActiveRecord::Base.uncached do
      ApplicationRecord.transaction do
        CheckWriteLock.lock!(company_id: item.company_id, pay_period_ids: [ item.pay_period_id ])
        actor = yield
        review = new(item.reload.lock!)
        review.verify!(confirmation)
        review.record!(actor)
      end
    end
  end

  def self.retired_payroll?(item)
    item.payroll_reversed_at.present? || item.pay_period.voided?
  end

  # #1648 records file views, saves and opened print windows. Connect its
  # paycheck-scoped reader here when available. The review and stale check
  # both use this one seam. Existing events already record legacy batch saves.
  def self.print_history_for(_item, events:)
    events.select { |event| event.event_type == "batch_downloaded" }.map do |event|
      { id: event.id, at: event.created_at, description: "Check file downloaded" }
    end
  end

  def initialize(item, pay_period: item.pay_period, run_void: false, evidence: nil)
    @item = item
    @pay_period = pay_period
    @run_void = run_void
    @evidence = evidence
  end

  def preview
    reason = blocker
    return { unavailable_reason: reason } if reason

    {
      token: Digest::SHA256.hexdigest(JSON.generate(review_snapshot)),
      saved_files: review_snapshot[:saved_files],
      print_history: review_snapshot[:print_history]
    }
  end

  def verify!(confirmation)
    review = preview
    if review[:unavailable_reason]
      raise Error, "#{review[:unavailable_reason]}. Close this window and open it again."
    end
    unless confirmation["confirmation"] == CheckNumberReleaseHistory::CONFIRMATION && confirmation["token"] == review[:token]
      raise Error, "The check or its file history changed. Close this window and open it again."
    end
    @verified = true
  end

  def record!(actor)
    snapshot = @review_snapshot
    raise Error, "Review this check before releasing its number" unless @verified

    CheckWriteLock.require_held!(company_id: item.company_id, pay_period_id: item.pay_period_id)
    item.reload
    number = snapshot.fetch(:number)
    void = item.check_events.voids.where(check_number: number).order(:id).last
    unless self.class.retired_payroll?(item) && item.check_number == number && void
      raise Error, "This paycheck must be voided before its number can be released"
    end
    item.update!(check_number: nil)
    item.check_events.create!(user: actor, event_type: "number_released", check_number: number,
      details: { void_event_id: void.id, confirmation: CheckNumberReleaseHistory::CONFIRMATION, reviewed: snapshot })
  end

  private

  attr_reader :item

  def evidence
    @evidence ||= RunEvidence.new([ item ], @pay_period)
  end

  def events
    evidence.events.fetch(item.id, [])
  end

  def blocker
    return "Void the payroll or reverse this paycheck before releasing its number" unless @run_void || item.payroll_reversed_at.present? || @pay_period.voided?
    return "This check has no number to release" if item.check_number.blank?
    return "This number belongs to a check that was reissued or replaced" if
      item.reprint_of_check_number.present? || item.replaced_check_number.present? ||
      events.any? { |event| CheckEvent::REPRINTED_OR_REPLACED.include?(event.event_type) }
    return "The check was marked printed or issued" if
      item.check_printed_at.present? || item.check_print_count.to_i.positive? ||
      events.any? { |event| CheckEvent::PRINTED_OR_ISSUED.include?(event.event_type) }
    return "Another check with this number was printed or issued" if evidence.used_by_another_check?(item)
    return "The check has a bank record or a stop payment" if evidence.bank_activity.include?(item.id)
    return "The check is linked to a duplicate record" if evidence.duplicates.include?(item.id)
    return "This paycheck uses hours from a connected timekeeping system" if evidence.time_sources.include?(item.id)
    return "A check file was already confirmed" if saved_files.any? { |file| file[:status] == "confirmed" }
    if (!@run_void || item.voided?) && events.none? { |event| event.event_type == "voided" && event.check_number == item.check_number }
      "There’s no record that this check number was voided"
    end
  end

  def saved_files
    evidence.files[item.id]
  end

  def review_snapshot
    @review_snapshot ||= {
      company_id: item.company_id, payroll_item_id: item.id, number: item.check_number,
      row_version: item.updated_at.iso8601(6), latest_event_id: events.last&.id,
      saved_files: saved_files, print_history: self.class.print_history_for(item, events:)
    }
  end
end
