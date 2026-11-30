# frozen_string_literal: true

module RemittanceSettlements
  class RecordRemittanceService
    Result = Data.define(:settlement, :review_message)
    MAX_AMOUNT = BigDecimal("999999999999.99")
    MAX_PAYMENT_AMOUNT = BigDecimal("99999999.99")

    def initialize(company:, actor:, evidence:, reservation_ids: [], replace: false, supersedes_id: nil, instrument_check_id: nil)
      @company = company
      @actor = actor
      @evidence = evidence
      @reservation_ids = Array(reservation_ids).map { |id| Integer(id.to_s, 10) }.uniq
      @replace = replace == true
      @supersedes_id = supersedes_id.presence
      @instrument_check_id = instrument_check_id.presence
    end

    def call
      Current.prevent_view_as_side_effects!
      Company.transaction do
        Company.lock.find(company.id)
        ModuleSwitch.with_open!(company, RemittanceSettlement::SWITCH_KEY) do |activation|
          existing = settlements.find_by(idempotency_key: evidence[:idempotency_key])
          next Result.new(existing, recorded_review(existing)) if existing

          record!(activation)
        end
      end
    end

    private

    attr_reader :company, :actor, :evidence

    def record!(activation)
      attributes = build_attributes
      previous = settlements.current.lock.find(@supersedes_id) if @supersedes_id
      raise ArgumentError, "Use the same recipient when correcting evidence" if previous && previous.authority != attributes[:authority]

      entry_scope = active_entries(attributes[:authority], @line_amounts.keys.map(&:first))
      payments = lock_reservations(entry_scope, attributes)
      PayPeriod.where(company_id: company.id, id: @line_amounts.keys.map(&:first)).order(:id).lock.load
      entries = entry_scope.order(:id).lock("FOR UPDATE OF payroll_liability_entries").includes(:payroll_liability_posting)
        .select { |entry| @line_amounts.key?(line_for(entry)) }
      if (@line_amounts.keys - entries.map { |entry| line_for(entry) }).any?
        raise ArgumentError, "Every proof line must name a current payroll and category for this recipient"
      end

      if previous&.applications&.active&.exists?
        return revise_applied_evidence!(previous, attributes, activation)
      end
      instrument = identify_instrument(payments, attributes)
      if (paid = payments.find { |check| check.paid_at.present? })
        return attach_legacy_proof!(paid, instrument, entries, attributes, activation, previous)
      end

      current_instrument = previous&.instrument_check
      if current_instrument && !current_instrument.voided? && instrument != current_instrument
        raise ArgumentError, "Corrected evidence must identify the original Payroll instrument while it is still live"
      end

      selected = payments.select { |check| @reservation_ids.include?(check.id) }
      unless selected.map(&:id).sort == @reservation_ids.sort
        raise ArgumentError, "A selected reservation is no longer available for this recipient"
      end
      settlement = settlements.new(attributes.merge(module_switch: activation, instrument_check: instrument))
      exact = instrument && selected.all? { |check| check == instrument } && exact_match?(instrument, entries, settlement)
      issued = payments.find { |check| issued_paper?(check) } unless exact
      if issued
        settlement.assign_attributes(issued_reservation_id: issued.id, review_message: issued_review(issued, instrument == issued))
      end
      settlement.save!
      previous&.update!(superseded_by: settlement)

      voided_ids = []
      if exact
        mark_paid!(instrument, settlement)
      elsif !issued
        apply!(settlement, entries, payments, selected, voided_ids)
      end
      review = recorded_review(settlement)
      audit!(settlement, exact: !!exact, voided_ids:, review:)
      Result.new(settlement, review)
    end

    def build_attributes
      @line_amounts = {}
      lines = Array(evidence[:intended_allocation]).map do |line|
        period_id = Integer(line.fetch(:pay_period_id).to_s, 10)
        category = line.fetch(:category)
        key = [ period_id, category ]
        raise ArgumentError, "Use one proof line per payroll and category" if @line_amounts.key?(key)
        raise ArgumentError, "Select a valid payroll and category" unless period_id.positive? && category.in?(PayrollLiabilityEntry::CATEGORIES)

        value = money(line[:amount])
        @line_amounts[key] = value
        { pay_period_id: period_id, category:, amount: value.to_s("F") }
      end
      amount = money(evidence[:amount])
      raise ArgumentError, "Enter the receipt breakdown within the payment amount" if lines.empty? || @line_amounts.values.sum > amount

      date = Date.iso8601(evidence[:settled_on].to_s)
      raise ArgumentError, "Payment date must be today or earlier" if date > PayrollBusinessClock.today

      attrs = evidence.slice(:authority, :payer, :payer_name, :method, :reference, :evidence_kind,
        :idempotency_key, :verification_source, :note).transform_values { |value| value.to_s.strip.presence }
      if (attrs[:method] == "check" && attrs[:payer] != "cornerstone") ||
          (attrs[:method] == "client_paper_check" && attrs[:payer] == "cornerstone")
        raise ArgumentError, "Choose a check method that matches the payer"
      end
      if attrs[:method].in?(RemittanceSettlement::ELECTRONIC_METHODS) && attrs[:reference].blank?
        raise ArgumentError, "Confirmation number is required for electronic payments"
      end
      if attrs[:evidence_kind] == "electronic_confirmation" && !attrs[:method].in?(RemittanceSettlement::ELECTRONIC_METHODS)
        raise ArgumentError, "Electronic confirmation requires an electronic payment method"
      end
      if attrs[:evidence_kind] == "independently_verified"
        attrs.merge!(verified_by: actor, verified_on: PayrollBusinessClock.today)
      end
      attrs.merge(amount:, settled_on: date, intended_allocation: lines, recorded_by: actor,
        date_attested_by: attrs[:evidence_kind] == "reference_only" ? nil : actor)
    rescue KeyError, Date::Error
      raise ArgumentError, "Enter a valid payment date and receipt breakdown"
    end

    def money(raw)
      value = BigDecimal(raw.to_s, exception: false)
      unless value&.finite? && value.positive? && value <= MAX_AMOUNT && value == value.round(2)
        raise ArgumentError, "Enter a positive amount with up to two decimal places"
      end

      value
    end

    def active_entries(authority, period_ids)
      reversed = PayrollLiabilityPosting.reversals.select(:source_posting_id)
      PayrollLiabilityEntry.where(company_id: company.id, authority:)
        .joins(:payroll_liability_posting)
        .merge(PayrollLiabilityPosting.source_postings.where(pay_period_id: period_ids).where.not(id: reversed))
    end

    def lock_reservations(entries, attributes)
      payable_to = recipient_name(attributes[:authority])
      entry_ids = entries.pluck(:id, :category, "payroll_liability_postings.pay_period_id")
        .filter_map { |id, category, period_id| id if @line_amounts.key?([ period_id, category ]) }
      allocated_ids = PayrollLiabilityCheckAllocation.where(company_id: company.id, payroll_liability_entry_id: entry_ids)
        .select(:non_employee_check_id)
      scope = NonEmployeeCheck.active.where(company_id: company.id)
        .where.not(check_type: "contractor")
        .where("LOWER(regexp_replace(btrim(payable_to), '\\s+', ' ', 'g')) = ?", payable_to.squish.downcase)
      legacy = scope.where(id: @instrument_check_id).where.not(paid_at: nil) if @instrument_check_id
      scope = scope.where(paid_at: nil)
      referenced = scope.where(id: @reservation_ids + [ @instrument_check_id ].compact)
      referenced = referenced.or(scope.where(payment_method: "check", check_number: attributes[:reference])) if attributes[:payer] == "cornerstone" && attributes[:method] == "check"
      candidates = scope.where(id: allocated_ids).or(referenced)
      fit_period_ids = @line_amounts.keys.filter_map { |period_id, category| period_id if category == "guam_income_tax_withheld" }
      if attributes[:authority] == PayrollLiabilityPostingService::GUAM_DRT && fit_period_ids.any?
        candidates = candidates.or(scope.where(pay_period_id: fit_period_ids, auto_generated_type: "fit_deposit"))
      end
      candidates = candidates.or(legacy) if legacy
      candidates.order(:id).lock.to_a
    end

    def identify_instrument(payments, attributes)
      if @instrument_check_id && payments.none? { |check| check.id.to_s == @instrument_check_id.to_s }
        raise ArgumentError, "The specified Payroll instrument is unavailable for this recipient"
      end

      matches = payments.select do |check|
        next false unless attributes[:payer] == "cornerstone" && attributes[:method] == check.payment_method
        next false if @instrument_check_id && check.id.to_s != @instrument_check_id.to_s

        if check.payment_method == "check"
          check.check_number.present? && check.check_number == attributes[:reference] &&
            (check.printed? || (check.prepared? && CheckPackagePreparation.current_for?(check)))
        elsif check.payment_method.in?(RemittanceSettlement::ELECTRONIC_METHODS)
          if check.confirmation_number.present?
            check.confirmation_number == attributes[:reference]
          else
            check.id.to_s == @instrument_check_id.to_s && attributes[:evidence_kind] == "independently_verified" &&
              attributes[:verification_source].present?
          end
        end
      end
      matches.first if matches.one?
    end

    def exact_match?(payment, entries, settlement)
      return false unless payment.amount == settlement.amount && @line_amounts.values.sum == settlement.amount

      allocated = payment.payroll_liability_check_allocations.group(:payroll_liability_entry_id).sum(:amount)
      plan = PayrollLiabilityCheckAllocationService.plan_lines(entries, @line_amounts,
        company_id: company.id, excluding_payment_id: payment.id)
      return false unless allocated == plan && plan.values.sum == settlement.amount

      # Requesting each line's full journal amount exposes every unreserved
      # entry, even when the actual proof gives a smaller line amount.
      line_totals = entries.group_by { |entry| line_for(entry) }
        .transform_values { |group| group.sum(&:amount) }
      plan == PayrollLiabilityCheckAllocationService.plan_lines(entries, line_totals,
        company_id: company.id, excluding_payment_id: payment.id)
    end

    def apply!(settlement, entries, payments, selected, voided_ids)
      reservations = payments.select { |check| liability_reservation?(check) }
      if (reservations - selected).any? || (selected.any? && !@replace)
        raise ArgumentError, replacement_message(settlement, reservations)
      end
      if selected.any? { |check| !liability_reservation?(check) || check.check_reconciliation_events.exists? }
        raise ArgumentError, "Only unpaid liability reservations without reconciliation evidence can be replaced"
      end

      selected.each do |check|
        check.void!(reason: "Replaced by recorded settlement ##{settlement.id}")
        voided_ids << check.id
      end

      plan = PayrollLiabilityCheckAllocationService.plan_lines(entries, @line_amounts, company_id: company.id)
      if plan.any?
        payment = create_payment!(settlement, plan.values.sum)
        PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: payment, entry_ids: entries.map(&:id),
          line_amounts: @line_amounts)
        mark_paid!(payment, settlement)
      end
    end

    def replacement_message(settlement, reservations)
      instrument = reservations.find { |check| check.id == settlement.instrument_check_id }
      mismatch = if instrument.nil?
        "The payer, method or reference does not verify the prepared payment."
      elsif instrument.amount != settlement.amount
        "The receipt amount differs from the prepared payment."
      else
        "The receipt does not cover the same payroll and category amounts as the prepared payment."
      end
      "#{mismatch} Review and confirm which reservations to replace."
    end

    def liability_reservation?(check)
      check.auto_generated_type == "fit_deposit" || check.liability_payment?
    end

    def attach_legacy_proof!(payment, instrument, entries, attributes, activation, previous)
      if previous || payment.remittance_settlement_applications.exists? || @replace || @reservation_ids.any?
        raise ArgumentError, "Only one confirmation can be attached to an existing paid instrument"
      end
      settlement = settlements.new(attributes.merge(module_switch: activation, instrument_check: instrument))
      unless instrument == payment && exact_match?(payment, entries, settlement)
        raise ArgumentError, "The receipt must verify the original paid instrument and its exact allocations"
      end

      settlement.save!
      settlement.applications.create!(company:, non_employee_check: payment, amount: payment.amount)
      audit!(settlement, exact: true, voided_ids: [], review: nil)
      Result.new(settlement, nil)
    end

    def revise_applied_evidence!(previous, attributes, activation)
      immutable = %w[amount payer method]
      old_lines = previous.intended_allocation.index_by { |line| [ line.fetch("pay_period_id"), line.fetch("category") ] }
        .transform_values { |line| BigDecimal(line.fetch("amount")) }
      unless previous.attributes.slice(*immutable) == attributes.stringify_keys.slice(*immutable) && old_lines == @line_amounts
        raise ArgumentError, "Void the payment record for bookkeeping reallocation before changing its payer, method, or breakdown"
      end
      if previous.instrument_check&.payment_method == "check" && previous.reference != attributes[:reference]
        raise ArgumentError, "The reference must identify the original Payroll check"
      end

      settlement = settlements.create!(attributes.merge(module_switch: activation, instrument_check_id: previous.instrument_check_id))
      previous.applications.active.order(:id).lock.each do |application|
        application.release!(reason: "bookkeeping_reallocation", actor:)
        settlement.applications.create!(company:, non_employee_check_id: application.non_employee_check_id, amount: application.amount)
      end
      previous.update!(superseded_by: settlement)
      review = recorded_review(settlement)
      audit!(settlement, exact: false, voided_ids: [], review:)
      Result.new(settlement, review)
    end

    def create_payment!(settlement, amount)
      if amount > MAX_PAYMENT_AMOUNT
        raise ArgumentError, "This allocation exceeds the payment record limit. Review the receipt breakdown."
      end

      periods = @line_amounts.keys.map(&:first).uniq
      NonEmployeeCheck.create!(company:, created_by: actor, amount:,
        pay_period_id: periods.one? ? periods.first : nil,
        payable_to: recipient_name(settlement.authority),
        payment_method: settlement.method.in?(%w[check client_paper_check]) ? "other" : settlement.method,
        check_type: payment_type,
        memo: outside_check?(settlement) ? "Cornerstone check written outside Payroll; not in the check register or bank reconciliation." : "Recorded remittance",
        reference_number: settlement.reference)
    end

    def payment_type
      categories = @line_amounts.keys.map(&:last).uniq
      return categories.first if categories.one? && categories.first.in?(%w[child_support garnishment])

      categories.all? { |category| category.start_with?("guam_income_tax", "social_security", "medicare", "additional_medicare") } ? "tax_deposit" : "other"
    end

    def mark_paid!(payment, settlement)
      confirmation = settlement.reference if settlement.method.in?(RemittanceSettlement::ELECTRONIC_METHODS)
      payment.mark_paid!(actor:, payment_date: settlement.settled_on, confirmation_number: confirmation)
      settlement.applications.create!(company:, non_employee_check: payment, amount: payment.amount)
    end

    def audit!(settlement, exact:, voided_ids:, review:)
      AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "remittance_settlements#recorded", record_type: "RemittanceSettlement", record_id: settlement.id,
        event_category: "activity", metadata: { settlement_id: settlement.id, payer: settlement.payer,
          evidence_kind: settlement.evidence_kind, idempotency_key: settlement.idempotency_key,
          exact_match: exact, voided_reservation_ids: voided_ids, review_message: review }.compact)
    end

    def issued_paper?(check)
      check.payment_method == "check" && (check.printed? || check.recorded_delivery_evidence? || check.check_reconciliation_events.exists?)
    end

    def issued_review(check, same_instrument)
      return "Check ##{check.check_number} was credited differently by the recipient. Ask them to correct it." if same_instrument

      "Possible duplicate payment: check ##{check.check_number} is issued and this proof is for another payment. "         "Confirm the issued check was destroyed or never sent before voiding it, then correct the recorded evidence."
    end

    def recorded_review(settlement)
      return unless settlement&.unapplied_amount&.positive?

      settlement.review_message || "Possible overpayment or credit. Review with the recipient."
    end

    def outside_check?(settlement)
      settlement.payer == "cornerstone" && settlement.method == "check"
    end

    def line_for(entry)
      [ entry.payroll_liability_posting.pay_period_id, entry.category ]
    end

    def recipient_name(authority)
      authority == PayrollLiabilityPostingService::GUAM_DRT ? "Treasurer of Guam" : authority.to_s
    end

    def settlements
      RemittanceSettlement.where(company_id: company.id)
    end
  end
end
