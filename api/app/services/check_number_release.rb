# frozen_string_literal: true

require "digest"

class CheckNumberRelease
  class Error < ArgumentError; end

  class OtherCheckHistory
    def initialize(company_id, numbers)
      numbers = numbers.filter_map { |number| CheckNumberIdentity.normalize(number) }.uniq
      events = CheckEvent.where(company_id:, event_type: CheckEvent::PRINTED_OR_ISSUED)
      identity = CheckNumberIdentity.expression(events, :check_number)
      @paychecks = CheckNumberIdentity.matching(events, :check_number, numbers)
        .group(identity, :payroll_item_id).maximum(:created_at).group_by { |(number, _), _| number }

      payments = NonEmployeeCheck.where(company_id:, payment_method: "check")
      payments = payments.where.not(printed_at: nil).or(payments.where.not(paid_at: nil))
      @payments = CheckNumberIdentity.matching(payments, :check_number, numbers)
        .group(CheckNumberIdentity.expression(payments, :check_number)).maximum(Arel.sql("GREATEST(printed_at, paid_at)"))
        .merge(historical_payments(company_id, numbers)) { |_, current, recorded| [ current, recorded ].max }
    end

    def used_by_another_check?(number, payroll_item_id:, since: nil)
      identity = CheckNumberIdentity.normalize(number)
      return true if @payments[identity] && (!since || @payments[identity] >= since)

      @paychecks.fetch(identity, []).any? do |(_, owner_id), at|
        owner_id != payroll_item_id && (!since || at >= since)
      end
    end

    private

    def historical_payments(company_id, numbers)
      logs = AuditLog.where(company_id:, record_type: "non_employee_checks",
        action: [ NonEmployeeCheckDetails::PRINTED_ACTION, "non_employee_checks#paid" ])
      value = Arel::Nodes::InfixOperation.new("->>", AuditLog.arel_table[:metadata], Arel::Nodes.build_quoted("check_number"))
      identity = CheckNumberIdentity.expression_for_value(value)
      logs.where(identity.in(numbers)).group(identity).maximum(:created_at)
    end
  end

  # Load each kind of evidence once for the run. Locked writers call this
  # again with the rows they just locked.
  class RunEvidence
    attr_reader :events, :files, :file_activity, :bank_activity, :duplicates, :time_sources

    def initialize(items, pay_period)
      ids = items.map(&:id)
      company_id = pay_period.company_id
      @events = CheckEvent.where(company_id:, payroll_item_id: ids).includes(:user).order(:id).to_a.group_by(&:payroll_item_id)
      numbers = items.to_h { |item| [ item.id, item.check_number ] }
      @files = Hash.new { |hash, key| hash[key] = [] }
      package_items = load_saved_files(pay_period, numbers)
      @file_activity = load_file_activity(pay_period, numbers, package_items)
      @bank_activity = CheckReconciliationEvent.where(company_id:, payroll_item_id: ids).distinct.pluck(:payroll_item_id).to_set |
        CheckNonClearingProof.where(company_id:, payroll_item_id: ids).distinct.pluck(:payroll_item_id)
      @duplicates = NonEmployeeCheckSupersession.where(payroll_item_id: ids).distinct.pluck(:payroll_item_id).to_set
      @time_sources = [ TimeTrackingEntryAllocation, TimeTrackingManualAllocation, TimeTrackingFinancialCorrectionLink ]
        .flat_map { |model| model.where(payroll_item_id: ids).distinct.pluck(:payroll_item_id) }.to_set
      @other_checks = OtherCheckHistory.new(company_id, items.map(&:check_number))
    end

    def used_by_another_check?(item)
      @other_checks.used_by_another_check?(item.check_number, payroll_item_id: item.id)
    end

    private

    def load_saved_files(pay_period, numbers)
      CheckPrintRun.where(company_id: pay_period.company_id, pay_period_id: pay_period.id).order(:id)
        .pluck(:id, :generated_at, :status, :manifest).each_with_object({}) do |(id, at, status, manifest), packages|
          ids = manifest.filter_map do |source|
            source_id = source["source_id"]
            if source["source_type"] == "payroll_item" && numbers.key?(source_id) &&
                CheckNumberRelease.matches_number?(numbers[source_id], source["check_number"])
              source_id
            end
          end.uniq
          next if ids.empty?

          ids.each { |item_id| files[item_id] << { id:, at:, status: } }
          packages[id] = ids
        end
    end

    def load_file_activity(pay_period, numbers, package_items)
      history = PrintHistory.new(pay_period:)
      logs = history.check_release_files(payroll_item_ids: numbers.keys, package_ids: package_items.keys)
      logs.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |log, entries|
        ids = log.action == PrintHistory::PACKAGE_ACTION ? package_items.fetch(log.record_id) : [ log.metadata.fetch("payroll_item_id").to_i ]
        entry = history.entry(log).slice(:at, :who, :purpose).merge(id: "audit-#{log.id}")
        ids.each do |id|
          if CheckNumberRelease.matches_number?(numbers.fetch(id), log.metadata["check_number"])
            entries[id] << entry
          end
        end
      end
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
      item = items.fetch(id)
      new(item, pay_period:, run_void: true, evidence:).tap { |review| review.verify!(confirmation) }
    rescue Error => error
      check = item.check_number.present? ? "check ##{item.check_number}" : "the paycheck"
      raise Error, "Review #{check} for #{item.employee_full_name}. #{error.message}"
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

  def self.matches_number?(current, recorded)
    recorded.blank? || CheckNumberIdentity.same?(current, recorded)
  end

  # Share the same activity in the dialog and the token. Legacy batch
  # downloads are already logged per paycheck, so list them only once.
  def self.print_history_for(item, events:, file_activity:)
    batch_downloads = events.filter_map do |event|
      next unless event.event_type == "batch_downloaded" && matches_number?(item.check_number, event.check_number)

      { id: "event-#{event.id}", at: event.created_at, who: event.user&.name.presence || "System", purpose: "save" }
    end
    (file_activity + batch_downloads).sort_by { |entry| [ entry.fetch(:at), entry.fetch(:id) ] }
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
      row_version: item.updated_at.iso8601(6),
      latest_event_id: events.reverse_each.find { |event| event.event_type != "batch_downloaded" || self.class.matches_number?(item.check_number, event.check_number) }&.id,
      saved_files: saved_files, print_history: self.class.print_history_for(item, events:, file_activity: evidence.file_activity[item.id])
    }
  end
end
