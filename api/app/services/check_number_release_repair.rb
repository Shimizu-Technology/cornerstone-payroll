# frozen_string_literal: true

# Records the prior release after an operator has independently verified the
# paper checks. The manifest comes from the operator; the task moves no numbers.
class CheckNumberReleaseRepair
  class Error < StandardError; end

  def initialize(company_id:, actor_id:, pairs:, apply: false)
    @company_id = company_id
    @actor_id = actor_id
    @pairs = pairs
    @apply = apply
  end

  def call
    TenantScope.with_company(@company_id) { record }
  rescue KeyError, ArgumentError, ActiveRecord::RecordNotFound, ActiveRecord::RecordInvalid => error
    raise Error, "The repair manifest does not match the payroll records (#{error.class.name})"
  end

  private

  def record
    unless @pairs.is_a?(Array) && @pairs.size == 4 && @pairs.all?(Hash)
      raise Error, "Provide exactly four verified source and recipient pairs"
    end

    ActiveRecord::Base.uncached do
      CheckEvent.transaction do
        company = Company.find(@company_id)
        actor = company.organization.users.active.find(@actor_id)
        assert!(actor.staff_member?, "The person recording this must be payroll staff")
        tuples = @pairs.map { |pair| %w[source_id recipient_id].map { |key| Integer(pair.fetch(key).to_s, 10) } }
        ids = tuples.flatten
        assert!(ids.uniq.size == 8, "Provide eight distinct paycheck ids")
        scope = company.payroll_items.where(id: ids)
        CheckWriteLock.lock!(company_id: company.id, pay_period_ids: scope.distinct.pluck(:pay_period_id))
        items = scope.order(:id).lock.index_by(&:id)
        events = @pairs.zip(tuples).map do |pair, (source_id, recipient_id)|
          build_event(pair, items.fetch(source_id), items.fetch(recipient_id), actor)
        end
        existing = events.count(&:persisted?)
        assert!(existing.in?([ 0, 4 ]), "The repair was partly recorded; review the existing events")
        events.reject(&:persisted?).each do |event|
          if @apply
            event.save!
          elsif !event.valid?
            raise Error, event.errors.full_messages.to_sentence
          end
        end
        { status: existing == 4 ? :already_applied : (@apply ? :applied : :dry_run), pairs: events.zip(tuples).map { |event, (source_id, recipient_id)|
          { number: event.check_number, source_id:, recipient_id:, package_ids: event.details.dig("reviewed", "package_ids") } } }
      end
    end
  end

  def build_event(pair, source, recipient, actor)
    assert!(source.pay_period.voided? && source.voided? && source.check_number.blank? &&
      recipient.financial_correction_origin_item_id == source.id && !recipient.voided? &&
      recipient.pay_period.committed? && !recipient.pay_period.voided?, "The source and receiving paychecks do not match")
    void = source.check_events.voids.find(Integer(pair.fetch("void_event_id").to_s, 10))
    renumber = recipient.check_events.renumberings.find(Integer(pair.fetch("renumber_event_id").to_s, 10))
    audit = AuditLog.where(company_id: source.company_id, record_id: recipient.id)
      .find(Integer(pair.fetch("renumber_audit_id").to_s, 10))
    payroll_holders = CheckNumberIdentity.matching(PayrollItem.where(company_id: source.company_id),
      :check_number, [ void.check_number ])
    other_holders = CheckNumberIdentity.matching(NonEmployeeCheck.where(company_id: source.company_id),
      :check_number, [ void.check_number ])
    assert!(payroll_holders.pluck(:id) == [ recipient.id ] && !other_holders.exists?,
      "The recorded recipient must be the only holder of the number")
    packages = CheckNumberReleaseHistory.packages_for(source).order(:id).pluck(:id, :status)
    assert!(packages.none? { |_id, status| status == "confirmed" }, "The source has a confirmed check file")
    assert!(CheckNumberIdentity.same?(void.check_number, renumber.check_number) &&
      CheckNumberIdentity.same?(void.check_number, recipient.check_number) &&
      CheckNumberIdentity.same?(void.check_number, audit.metadata&.dig("after_values", "check_number")) &&
      audit.action == "checks#check_number_updated" && audit.record_type == "checks" &&
      audit.user_id == renumber.user_id && renumber.created_at >= void.created_at &&
      !source.check_events.where(event_type: %w[printed delivered reprinted replaced]).exists? &&
      source.check_printed_at.nil? && source.check_print_count.to_i.zero? &&
      source.replaced_check_number.blank? && source.reprint_of_check_number.blank? &&
      !source.duplicate_check_linked? && !source.check_reconciliation_events.exists? &&
      !CheckNonClearingProof.where(payroll_item_id: source.id).exists? &&
      !source.time_tracking_entry_allocations.exists? && !source.time_tracking_manual_allocations.exists?,
      "The recorded void and number move do not establish an eligible source paycheck")
    assert!(pair["confirmation"] == CheckNumberReleaseHistory::CONFIRMATION &&
      pair["approval_reference"].is_a?(String) && pair["approval_reference"].present?,
      "Each pair needs the confirmation and its earlier approval reference")

    details = {
      "void_event_id" => void.id, "confirmation" => pair["confirmation"],
      "reviewed" => { "approval_reference" => pair["approval_reference"],
        "recipient_id" => recipient.id, "renumber_event_id" => renumber.id, "renumber_audit_id" => audit.id,
        "package_ids" => packages.map(&:first) }
    }
    existing = CheckNumberReleaseHistory.releases.find_by(payroll_item: source, check_number: void.check_number)
    if existing
      assert!(existing.details == details, "The existing release does not match this repair")
      return existing
    end

    source.check_events.build(event_type: "number_released", user: actor, check_number: void.check_number, details:)
  end

  def assert!(condition, message)
    raise Error, message unless condition
  end
end
