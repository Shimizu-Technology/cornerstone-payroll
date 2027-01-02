# frozen_string_literal: true

module CheckCatchUps
  class Selection
    PAYROLL_ON_HOLD = "payroll_on_hold"

    def initialize(company:, cutoff:)
      @company = company
      @cutoff = cutoff
      @fit = FitLinks.new(company)
    end

    def rows(ids: nil)
      cutoff_end = PayrollBusinessClock.zone.local(cutoff.year, cutoff.month, cutoff.day) + 1.day
      scope = NonEmployeeCheck.where(company_id: company.id)
      selected = scope.where(created_at: ...cutoff_end)
      selected = selected.where(id: ids) if ids
      # Later FIT checks can compete for the same balance, but must never
      # become selectable through an earlier preview.
      competitors = scope.where(check_type: "tax_deposit", paid_at: nil, payment_method: "check")
      checks = selected.or(competitors)
        .includes(:pay_period, :line_items, :non_employee_check_supersession, :payroll_liability_check_allocations,
          :check_reconciliation_events, :remittance_settlement_applications).order(:id).to_a
      @last_edits = NonEmployeeCheckEdit.where(company_id: company.id, non_employee_check_id: checks.map(&:id))
        .group(:non_employee_check_id).maximum(:id)
      @pending_ids = RemittanceSettlement.current.unapplied.where(company_id: company.id)
        .pluck(:instrument_check_id, :issued_reservation_id).flatten.compact.to_set
      payroll = PayrollItem.not_voided.where(company_id: company.id).where.not(pay_period_id: PayPeriod.voided.select(:id))
      matches = CheckNumberIdentity.matching(payroll, :check_number, checks.map(&:check_number))
        .includes(:pay_period, :employee).order(:id).group_by { |item| CheckNumberIdentity.normalize(item.check_number) }
      proposed = []
      selected_ids = ids&.to_set
      results = checks.filter_map do |check|
        collisions = matches.fetch(CheckNumberIdentity.normalize(check.check_number), [])
        result = row(check, collisions).as_json
        proposed << result if result["link"] == "new" && result["collision"] != "supersede_only"
        result if check.created_at < cutoff_end && (!selected_ids || selected_ids.include?(check.id))
      end
      proposed.group_by { |row| row["pay_period_id"] }.each_value do |claims|
        next if claims.one?

        claims.each { |row| row["exclusion"] = "ambiguous_fit_checks" }
      end
      results
    end

    # Include edits to voucher lines, readonly reservations and microsecond
    # timestamps. A second save in the same millisecond is still a new version.
    def self.digest(check, last_edit: check.edits.maximum(:id))
      Digest::SHA256.hexdigest([
        check.attributes.sort, check.updated_at.iso8601(6),
        check.line_items.sort_by(&:id).map { |line| line.attributes.sort },
        check.payroll_liability_check_allocations.sort_by(&:id).map { |a| a.attributes.sort },
        last_edit
      ].to_json)
    end

    def self.pending_proof?(check)
      RemittanceSettlement.current.unapplied.where(company_id: check.company_id).naming_payments(check.id).exists?
    end

    private

    attr_reader :company, :cutoff

    def row(check, collisions)
      original = check.payment_date || check.pay_period&.pay_date
      assumed = PayrollBusinessClock.date_for(check.created_at)
      result = {
        id: check.id, before: check.attributes, version: self.class.digest(check, last_edit: @last_edits[check.id]),
        original_date: check.payment_date, assumed_date: assumed,
        date_conflict: check.payment_date.present? && check.payment_date != assumed,
        original_year: original&.year, year_change: original.present? && original.year != assumed.year,
        tax_year_1099: (assumed.year if contractor?(check)),
        allocation_ids: check.payroll_liability_check_allocations.map(&:id).sort,
        collisions: collisions.map { |item| payroll_snapshot(item) }
      }
      reason = exclusion(check)
      return result.merge(exclusion: reason) if reason

      link = @fit.for(check)
      payroll_id = link[:pay_period_id] || check.pay_period_id
      return result.merge(exclusion: PAYROLL_ON_HOLD, pay_period_id: payroll_id) if !link[:exclusion] && on_hold?(payroll_id)

      result.merge!(link)
      if collisions.any?
        result[:collision] = collisions.any? { |item| item.net_pay == check.amount } ? "supersede_only" : "separate_instrument_required"
      end
      result
    end

    def exclusion(check)
      return "not_paper" unless check.payment_method == "check"
      return "paid" if check.paid_at
      return "voided" if check.voided? || check.voided_at
      return "superseded" if check.non_employee_check_supersession
      return "confirmation" if check.confirmation_number.present?
      return "reconciliation" if check.check_reconciliation_events.any?
      return "proof" if check.remittance_settlement_applications.any? || @pending_ids.include?(check.id)
      return "inconsistent_print_history" if !check.printed? && check.print_count.positive?

      "current_package" if CheckPackagePreparation.current_for?(check)
    end

    # Catching a check up records it as paid, so with the hold rule on it
    # waits like every other payment of a payroll on hold.
    def on_hold?(pay_period_id)
      return false unless pay_period_id && PayrollSourceFreshness.rule_on?

      @holds ||= {}
      @holds.fetch(pay_period_id) do
        @holds[pay_period_id] = PayrollSourceFreshness.release_hold(company.pay_periods.find(pay_period_id)).present?
      end
    end

    def payroll_snapshot(item)
      { id: item.id, pay_period_id: item.pay_period_id, end_date: item.pay_period.end_date,
        payee: item.employee.legal_name, check_number: item.check_number, net_pay: item.net_pay,
        version: Digest::SHA256.hexdigest([ item.attributes.sort, item.updated_at.iso8601(6), item.pay_period.updated_at.iso8601(6) ].to_json) }
    end

    def contractor?(check)
      return true if check.check_type == "contractor" || check.payee_employee_id

      @contractor_names ||= Employee.contractor.where(company_id: company.id).flat_map do |employee|
        [ employee.legal_name, employee.full_name, employee.business_name ].compact_blank.map { |name| name.squish.downcase }
      end.to_set
      @contractor_names.include?(check.payable_to.squish.downcase)
    end
  end
end
