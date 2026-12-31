# frozen_string_literal: true

require "digest"

class CheckNumberRelease
  class Error < ArgumentError; end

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

    ids.zip(confirmations).map do |id, confirmation|
      new(items.fetch(id), run_void: true).tap { |review| review.verify!(confirmation) }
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
  def self.print_history_for(item)
    item.check_events.where(event_type: "batch_downloaded").order(:id).map do |event|
      { id: event.id, at: event.created_at, description: "Check file downloaded" }
    end
  end

  def initialize(item, run_void: false)
    @item = item
    @run_void = run_void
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
    raise Error, review[:unavailable_reason] if review[:unavailable_reason]
    unless confirmation["confirmation"] == CheckNumberReleaseHistory::CONFIRMATION && confirmation["token"] == review[:token]
      raise Error, "The check or its file history changed. Review it again before releasing the number"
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

  def blocker
    return "Void the payroll or reverse this paycheck before releasing its number" unless @run_void || self.class.retired_payroll?(item)
    return "This check has no number to release" if item.check_number.blank?
    return "This number belongs to a check that was reissued or replaced" if
      item.reprint_of_check_number.present? || item.replaced_check_number.present? ||
      item.check_events.where(event_type: %w[reprinted replaced]).exists?
    return "The check was marked printed or issued" if
      item.check_printed_at.present? || item.check_print_count.to_i.positive? ||
      item.check_events.where(event_type: %w[printed delivered]).exists?
    return "The check has clearing or stop-payment evidence" if
      item.check_reconciliation_events.exists? || CheckNonClearingProof.where(payroll_item_id: item.id).exists?
    return "The check is linked to a duplicate record" if item.duplicate_check_linked?
    return "The check belongs to a linked time source" if
      item.time_tracking_entry_allocations.exists? || item.time_tracking_manual_allocations.exists? ||
      TimeTracking::FinancialCorrectionService.links_for(item).any?
    return "A check file was already confirmed" if saved_files.any? { |file| file[:status] == "confirmed" }
    if item.voided? && !item.check_events.voids.where(check_number: item.check_number).exists?
      "This check has no matching void record"
    end
  end

  def saved_files
    @saved_files ||= CheckNumberReleaseHistory.packages_for(item).order(:id).map do |file|
      { id: file.id, at: file.generated_at, status: file.status }
    end
  end

  def review_snapshot
    @review_snapshot ||= {
      company_id: item.company_id, payroll_item_id: item.id, number: item.check_number,
      row_version: item.updated_at, latest_event_id: item.check_events.maximum(:id),
      saved_files: saved_files, print_history: self.class.print_history_for(item)
    }
  end
end
