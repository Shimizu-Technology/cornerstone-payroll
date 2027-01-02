# frozen_string_literal: true

module RemittanceSettlements
  class RecordRemittanceService
    Result = Data.define(:settlement, :review_message)
    class Error < StandardError; end
    # A payroll this receipt pays is on a payment hold: nothing was recorded.
    class PayRunOnHold < Error
      attr_reader :code, :pay_period_id

      def initialize(hold)
        @code = hold.code
        @pay_period_id = hold.pay_period_id
        super(hold.message)
      end
    end

    class DuplicateReceipt < Error
      attr_reader :settlement_id, :recorded_on, :can_apply_reviewed_duplicate

      def initialize(settlement, can_apply_reviewed_duplicate:)
        @settlement_id = settlement.id
        @recorded_on = PayrollBusinessClock.date_for(settlement.created_at)
        @can_apply_reviewed_duplicate = can_apply_reviewed_duplicate
        super("This looks like a receipt already recorded on #{@recorded_on}.")
      end
    end

    MIN_DATE = Date.new(1900, 1, 1)
    MAX_AMOUNT = BigDecimal("999999999999.99")
    MAX_PAYMENT_AMOUNT = BigDecimal("99999999.99")

    def initialize(company:, actor:, evidence:, reservation_ids: [], replace: false, supersedes_id: nil, instrument_check_id: nil,
      confirm_duplicate_id: nil, apply_reviewed_duplicate: false)
      @company = company
      @actor = actor
      @evidence = evidence
      @reservation_ids = Array(reservation_ids).map { |id| parse_id(id) }.uniq
      @replace = replace == true
      @supersedes_id = parse_id(supersedes_id) if supersedes_id.present?
      @instrument_check_id = parse_id(instrument_check_id) if instrument_check_id.present?
      @confirm_duplicate_id = parse_id(confirm_duplicate_id) if confirm_duplicate_id.present?
      @apply_reviewed_duplicate = apply_reviewed_duplicate == true
    end

    def call
      Current.prevent_view_as_side_effects!
      Company.transaction(requires_new: true) do
        # The check write lock (organization, then company) before any
        # reservation: recording can void and pay standalone checks, and an
        # organization transfer takes the organization before the company.
        CheckWriteLock.lock!(company_id: company.id)
        ModuleSwitch.with_open!(company, RemittanceSettlement::SWITCH_KEY) do |activation|
          attributes = build_attributes
          existing = settlements.find_by(idempotency_key: attributes[:idempotency_key])
          if existing
            unless existing.request_fingerprint == attributes[:request_fingerprint]
              raise Error, "This request key was already used for different remittance evidence"
            end

            next Result.new(existing, recorded_review(existing))
          end

          record!(activation, attributes)
        end
      end
    rescue NonEmployeeCheck::PayRunOnHold => error
      raise PayRunOnHold.new(error)
    rescue NonEmployeeCheck::PaymentStateError => error
      raise Error, error.message
    end

    private

    attr_reader :company, :actor, :evidence

    def record!(activation, attributes)
      previous = settlements.current.lock.find(@supersedes_id) if @supersedes_id
      raise Error, "Use the same recipient when correcting evidence" if previous && previous.authority != attributes[:authority]

      applied_revision = previous&.applications&.active&.exists?
      duplicate = matching_receipt(attributes, except: previous)
      hold = hold_duplicate?(duplicate, previous, attributes, applied_revision:)

      entry_scope = active_entries(attributes[:authority], @line_amounts.keys.map(&:first))
      payments, replaceable_ids = lock_reservations(entry_scope, attributes)
      PayPeriod.where(company_id: company.id, id: @line_amounts.keys.map(&:first)).order(:id).lock.load
      unless hold
        payments.each do |payment|
          next unless replaceable_ids.include?(payment.id) && payment.auto_generated_type == "fit_deposit"

          PayrollLiabilityFitPaymentConnector.connect!(non_employee_check: payment, pay_period: payment.pay_period,
            actor:, recording_remittance: true)
        end
      end
      entries = entry_scope.order(:id).lock("FOR UPDATE OF payroll_liability_entries").includes(:payroll_liability_posting)
        .select { |entry| @line_amounts.key?(line_for(entry)) }
      if (@line_amounts.keys - entries.map { |entry| line_for(entry) }).any?
        raise Error, "Every proof line must name a current payroll and category for this recipient"
      end
      return record_duplicate!(activation, attributes, duplicate, previous, payments) if hold

      if applied_revision
        return revise_applied_evidence!(previous, attributes, activation)
      end
      instrument = identify_instrument(payments, attributes)
      paper_instrument = identify_paper_instrument(payments, attributes)
      if (paid = payments.find { |check| check.paid_at.present? })
        return attach_legacy_proof!(paid, instrument, entries, attributes, activation, previous)
      end

      selected = payments.select { |check| @reservation_ids.include?(check.id) }
      unless @reservation_ids.all? { |id| replaceable_ids.include?(id) }
        raise Error, "Only reservations for the receipt’s payrolls and categories can be replaced"
      end

      settlement = settlements.new(attributes.merge(module_switch: activation, instrument_check: paper_instrument || instrument))
      exact = instrument && selected.all? { |check| check == instrument } && exact_match?(instrument, entries, settlement)
      reservations = payments.select { |check| replaceable_ids.include?(check.id) }
      issued = paper_instrument || reservations.find { |check| issued_paper?(check) } unless exact
      if issued
        settlement.assign_attributes(issued_reservation_id: issued.id, review_message: issued_review(issued, paper_instrument == issued))
      end
      settlement.save!
      previous&.update!(superseded_by: settlement)

      voided_ids = []
      if exact
        mark_paid!(instrument, settlement)
      elsif !issued
        apply!(settlement, entries, reservations, selected, voided_ids)
      end
      review = recorded_review(settlement)
      audit!(settlement, exact: !!exact, voided_ids:, review:, duplicate_of_id: duplicate&.id, duplicate_reviewed: @apply_reviewed_duplicate)
      Result.new(settlement, review)
    end

    def build_attributes
      @line_amounts = {}
      lines = Array(evidence[:intended_allocation]).map do |line|
        period_id = parse_id(line.fetch(:pay_period_id))
        category = line.fetch(:category)
        key = [ period_id, category ]
        raise Error, "Use one proof line per payroll and category" if @line_amounts.key?(key)
        raise Error, "Select a valid payroll and category" unless period_id.positive? && category.in?(PayrollLiabilityEntry::CATEGORIES)

        value = money(line[:amount])
        @line_amounts[key] = value
        { pay_period_id: period_id, category:, amount: value.to_s("F") }
      end
      amount = money(evidence[:amount])
      raise Error, "Enter the receipt breakdown within the payment amount" if lines.empty? || @line_amounts.values.sum > amount

      date = Date.iso8601(evidence[:settled_on].to_s)
      unless date.between?(MIN_DATE, PayrollBusinessClock.today)
        raise Error, "Payment date must be between January 1, 1900 and today"
      end

      attrs = evidence.slice(:authority, :payer, :payer_name, :method, :reference, :evidence_kind,
        :idempotency_key, :verification_source, :note).transform_values { |value| value.to_s.strip.presence }
      attrs[:method] = attrs[:method]&.downcase
      raise Error, "Request key is required" if attrs[:idempotency_key].blank?

      if (attrs[:method] == "check" && attrs[:payer] != "cornerstone") ||
          (attrs[:method] == "client_paper_check" && attrs[:payer] == "cornerstone")
        raise Error, "Choose a check method that matches the payer"
      end
      if attrs[:method].in?(RemittanceSettlement::ELECTRONIC_METHODS) && attrs[:reference].blank?
        raise Error, "Confirmation number is required for electronic payments"
      end
      if attrs[:evidence_kind] == "electronic_confirmation" && !attrs[:method].in?(RemittanceSettlement::ELECTRONIC_METHODS)
        raise Error, "Electronic confirmation requires an electronic payment method"
      end
      if attrs[:evidence_kind] == "independently_verified"
        attrs.merge!(verified_by: actor, verified_on: PayrollBusinessClock.today)
      end
      attrs.merge!(amount:, settled_on: date, intended_allocation: lines.sort_by { |line| line.values_at(:pay_period_id, :category) })
      fields = attrs.except(:idempotency_key, :verified_by, :verified_on)
      fields[:apply_reviewed_duplicate] = true if @apply_reviewed_duplicate
      fingerprint = Digest::SHA256.hexdigest([
        actor.id, @instrument_check_id, @supersedes_id, @replace, @reservation_ids.sort, fields.sort.to_h
      ].to_json)
      attrs.merge(recorded_by: actor, request_fingerprint: fingerprint,
        date_attested_by: attrs[:evidence_kind] == "reference_only" ? nil : actor)
    rescue KeyError, Date::Error
      raise Error, "Enter a valid payment date and receipt breakdown"
    end

    def parse_id(raw)
      id = Integer(raw.to_s, 10, exception: false)
      raise Error, "Select a valid Payroll payment or period" unless id&.positive?

      id
    end

    def money(raw)
      value = BigDecimal(raw.to_s, exception: false)
      unless value&.finite? && value.positive? && value <= MAX_AMOUNT && value == value.round(2)
        raise Error, "Enter a positive amount with up to two decimal places"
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
        .where("LOWER(btrim(regexp_replace(payable_to, '\\s+', ' ', 'g'))) = ?", payable_to.squish.downcase)
      legacy = if @instrument_check_id
        scope.where(id: @instrument_check_id).where.not(paid_at: nil)
      elsif attributes.values_at(:payer, :method) == [ "cornerstone", "check" ] && attributes[:reference].present?
        CheckNumberIdentity.matching(scope.where(id: CheckCatchUp.current.select(:non_employee_check_id)), :check_number, attributes[:reference])
      end
      scope = scope.where(paid_at: nil)
      reservations = scope.where(id: allocated_ids)
      fit_period_ids = @line_amounts.keys.filter_map { |period_id, category| period_id if category == FitCheckStatus::FIT_CATEGORY }
      if attributes[:authority] == PayrollLiabilityPostingService::GUAM_DRT && fit_period_ids.any?
        reservations = reservations.or(scope.where(pay_period_id: fit_period_ids, auto_generated_type: "fit_deposit"))
      end
      replaceable_ids = reservations.pluck(:id).to_set
      referenced = scope.where(id: @instrument_check_id)
      if attributes[:payer] == "cornerstone" && attributes[:method] == "check"
        referenced = referenced.or(CheckNumberIdentity.matching(scope.where(payment_method: "check"), :check_number, attributes[:reference]))
      end
      candidates = reservations.or(referenced)
      candidates = candidates.or(legacy) if legacy
      [ candidates.order(:id).lock.to_a, replaceable_ids ]
    end

    def identify_paper_instrument(payments, attributes)
      paper_checks = payments.select { |check| check.payment_method == "check" }
      return paper_checks.find { |check| check.id == @instrument_check_id } if @instrument_check_id
      return unless attributes.values_at(:payer, :method) == [ "cornerstone", "check" ]

      paper_checks.find { |check| CheckNumberIdentity.same?(check.check_number, attributes[:reference]) }
    end

    def identify_instrument(payments, attributes)
      if @instrument_check_id && payments.none? { |check| check.id.to_s == @instrument_check_id.to_s }
        raise Error, "The specified Payroll instrument is unavailable for this recipient"
      end

      matches = payments.select do |check|
        next false unless attributes[:payer] == "cornerstone" && attributes[:method] == check.payment_method
        next false if @instrument_check_id && check.id.to_s != @instrument_check_id.to_s

        if check.payment_method == "check"
          if check.check_number.blank?
            check.caught_up? && check.id == @instrument_check_id && attributes[:evidence_kind] == "independently_verified" &&
              attributes[:verification_source].present?
          else
            CheckNumberIdentity.same?(check.check_number, attributes[:reference]) &&
              (check.caught_up? || check.printed? || (check.prepared? && CheckPackagePreparation.current_for?(check)))
          end
        elsif check.payment_method.in?(RemittanceSettlement::ELECTRONIC_METHODS)
          if check.confirmation_number.present?
            check.confirmation_number == attributes[:reference]
          else
            check.id.to_s == @instrument_check_id.to_s && attributes[:evidence_kind] == "independently_verified" &&
              attributes[:verification_source].present?
          end
        end
      end
      if matches.empty? && attributes.values_at(:payer, :method) == [ "cornerstone", "check" ] &&
          payments.none? { |check| CheckNumberIdentity.same?(check.check_number, attributes[:reference]) } &&
          CheckNumberIdentity.matching(NonEmployeeCheck.where(company_id: company.id, payment_method: "check"), :check_number, attributes[:reference]).exists?
        raise Error, "This reference names a Payroll check. Review the check record before recording its evidence."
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

    def apply!(settlement, entries, reservations, selected, voided_ids)
      if (reservations - selected).any? || (selected.any? && !@replace)
        raise Error, replacement_message(settlement, reservations)
      end
      if selected.any? { |check| check.check_reconciliation_events.exists? }
        raise Error, "Only unpaid liability reservations without reconciliation evidence can be replaced"
      end

      selected.each do |check|
        check.void!(reason: "Replaced by recorded settlement ##{settlement.id}")
        voided_ids << check.id
      end

      plan = PayrollLiabilityCheckAllocationService.plan_lines(entries, @line_amounts, company_id: company.id)
      if plan.any?
        payment = create_payment!(settlement, plan.values.sum)
        PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: payment, entry_ids: entries.map(&:id),
          line_amounts: @line_amounts, recording_remittance: true)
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

    def attach_legacy_proof!(payment, instrument, entries, attributes, activation, previous)
      if previous || payment.remittance_settlement_applications.exists? || @replace || @reservation_ids.any?
        raise Error, "Only one confirmation can be attached to an existing paid instrument"
      end
      settlement = settlements.new(attributes.merge(module_switch: activation, instrument_check: instrument))
      unless instrument == payment && exact_match?(payment, entries, settlement)
        raise Error, "The receipt must verify the original paid instrument and its exact allocations"
      end

      settlement.save!
      settlement.applications.create!(company:, non_employee_check: payment, amount: payment.amount)
      audit!(settlement, exact: true, voided_ids: [], review: settlement.review_message)
      Result.new(settlement, settlement.review_message)
    end

    def revise_applied_evidence!(previous, attributes, activation)
      immutable = %w[amount payer method settled_on]
      immutable << "reference" if previous.method.in?(RemittanceSettlement::ELECTRONIC_METHODS)
      old_lines = previous.intended_allocation.index_by { |line| [ line.fetch("pay_period_id"), line.fetch("category") ] }
        .transform_values { |line| BigDecimal(line.fetch("amount")) }
      unless previous.attributes.slice(*immutable) == attributes.stringify_keys.slice(*immutable) && old_lines == @line_amounts
        raise Error, "Void the payment record for bookkeeping reallocation before changing its payer, method, date, confirmation number or breakdown"
      end
      if previous.instrument_check&.payment_method == "check" && previous.reference != attributes[:reference] &&
          !(previous.instrument_check.check_number.present? && CheckNumberIdentity.same?(previous.reference, attributes[:reference]))
        raise Error, "The reference must identify the original Payroll check"
      end

      if @instrument_check_id && @instrument_check_id != previous.instrument_check_id
        raise Error, "Void the payment record for bookkeeping reallocation before changing the instrument"
      end
      settlement = settlements.create!(attributes.merge(module_switch: activation, instrument_check_id: previous.instrument_check_id,
        recorded_by: previous.recorded_by))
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
        raise Error, "This allocation exceeds the payment record limit. Review the receipt breakdown."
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
      payment.mark_paid!(actor:, payment_date: settlement.settled_on, confirmation_number: confirmation, recording_remittance: true)
      settlement.applications.create!(company:, non_employee_check: payment, amount: payment.amount)
    end

    def audit!(settlement, exact:, voided_ids:, review:, duplicate_of_id: nil, duplicate_reviewed: false)
      AuditLog.record!(user: actor, company_id: company.id, organization_id: company.organization_id,
        action: "remittance_settlements#recorded", record_type: "RemittanceSettlement", record_id: settlement.id,
        event_category: "activity", metadata: { settlement_id: settlement.id, payer: settlement.payer,
          evidence_kind: settlement.evidence_kind, idempotency_key: settlement.idempotency_key,
          exact_match: exact, voided_reservation_ids: voided_ids, review_message: review,
          duplicate_of_id:, duplicate_reviewed: (duplicate_reviewed if duplicate_of_id) }.compact)
    end

    def issued_paper?(check)
      check.payment_method == "check" && (check.prepared_at.present? || check.printed? ||
        check.recorded_delivery_evidence? || check.check_reconciliation_events.exists?)
    end

    def issued_review(check, same_instrument)
      return "Payroll check #{check.check_number || check.id} was credited differently by the recipient. Ask them to correct it." if same_instrument

      "Possible duplicate payment: check ##{check.check_number} is issued and this proof is for another payment. " \
        "Confirm the issued check was destroyed or never sent before voiding it, then correct the recorded evidence."
    end

    def matching_receipt(attributes, except:)
      receipt = normalized_recipient_and_reference(attributes)
      settlements.current.where(**attributes.slice(:amount, :settled_on, :method)).where.not(id: except&.id)
        .order(:id).select(:id, :created_at, :authority, :reference, :method).detect do |candidate|
          normalized_recipient_and_reference(candidate) == receipt
        end
    end

    def normalized_recipient_and_reference(attributes)
      authority, reference = %i[authority reference].map { |field| attributes[field].to_s.unicode_normalize(:nfkc).squish.downcase }
      reference = CheckNumberIdentity.normalize(reference) if attributes[:method] == "check"
      [ authority, reference ]
    end

    def hold_duplicate?(duplicate, previous, attributes, applied_revision:)
      unless duplicate
        raise Error, "The matching receipt is no longer current. Review the evidence and save again." if @confirm_duplicate_id || @apply_reviewed_duplicate

        return false
      end

      if applied_revision
        raise Error, "This evidence matches another receipt. Void the applied payment for bookkeeping reallocation before resolving the duplicate."
      end

      can_apply = previous.present? && normalized_recipient_and_reference(previous) == normalized_recipient_and_reference(attributes) &&
        previous.attributes.symbolize_keys.slice(:amount, :settled_on, :method) == attributes.slice(:amount, :settled_on, :method)
      unless @confirm_duplicate_id == duplicate.id
        raise DuplicateReceipt.new(duplicate, can_apply_reviewed_duplicate: can_apply)
      end
      if @apply_reviewed_duplicate && !can_apply
        raise Error, "Record the separate payment as unapplied before reviewing it for application."
      end

      !@apply_reviewed_duplicate
    end

    def record_duplicate!(activation, attributes, duplicate, previous, payments)
      named = payments.find { |check| check.id == @instrument_check_id } || identify_paper_instrument(payments, attributes)
      if @instrument_check_id && !named
        raise Error, "The specified Payroll instrument is unavailable for this recipient"
      end

      review = "Possible duplicate of settlement ##{duplicate.id}. Open Correct evidence to review it for application, or withdraw this proof."
      settlement = settlements.create!(attributes.merge(module_switch: activation, instrument_check: named, review_message: review))
      previous&.update!(superseded_by: settlement)
      audit!(settlement, exact: false, voided_ids: [], review:, duplicate_of_id: duplicate.id)
      Result.new(settlement, review)
    end

    def recorded_review(settlement)
      settlement.review_message || ("Possible overpayment or credit. Review with the recipient." if settlement.unapplied_amount.positive?)
    end

    def outside_check?(settlement)
      settlement.payer == "cornerstone" && settlement.method == "check" && settlement.instrument_check_id.nil?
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
