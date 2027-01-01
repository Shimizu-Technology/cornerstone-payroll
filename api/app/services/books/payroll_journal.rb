# frozen_string_literal: true

module Books
  # Read saved payroll independently of commit, check printing and posting.
  class PayrollJournal
    class Refusal < StandardError; end

    Choice = Data.define(:key, :question)
    Line = Data.define(:category, :label, :side, :amount_cents, :date, :source_ids, :choice)
    Journal = Data.define(:kind, :date, :source_id, :lines, :debit_cents, :credit_cents)
    LoanPayment = Data.define(:payroll_item_id, :loan_id, :amount, :deduction_type_id)
    Result = Data.define(:status, :pay_period_id, :journals, :choices, :reason)
    UNAVAILABLE = "Payroll was not found or is outside your access."
    STATUSES = %i[ready needs_choices refused].freeze

    def initialize(user:, company_id:)
      @user = user
      @company_id = company_id
    end

    # Yields the loaded payroll and its result inside the same read, for
    # checks that must see the same saved amounts.
    def call(pay_period_id:)
      read do |periods|
        period = periods.find_by(id: pay_period_id)
        next refused(nil, UNAVAILABLE) unless period

        result = evaluate([ period ]).first
        yield period, result if block_given?
        result
      end
    rescue Refusal => error
      refused(nil, error.message)
    end

    # Counts committed and retired runs. Batch the source reads and keep only
    # counts, questions and refusal reasons in memory across batches.
    def summary
      read do |periods|
        counts = STATUSES.index_with(0)
        reasons = Hash.new(0)
        questions = {}
        periods.where(status: %w[committed retired_history]).find_in_batches(batch_size: 25) do |batch|
          evaluate(batch).each do |result|
            counts[result.status] += 1
            reasons[result.reason] += 1 if result.reason
            result.choices.each do |choice|
              question = questions[choice.key] ||= { question: choice.question, run_count: 0 }
              question[:run_count] += 1
            end
          end
        end
        { counts: counts, refusal_reasons: reasons.to_h, open_choices: questions }
      end
    end

    private

    def read
      AgencyNotices::QueueQuery.with_consistent_read_snapshot do
        _actor, company_id = Access.find(user: @user, company_id: @company_id)
        raise Refusal, UNAVAILABLE unless company_id

        TenantScope.with_company(company_id) { yield PayPeriod.where(company_id: company_id) }
      end
    rescue TenantScope::ConflictingContextError
      raise Refusal, UNAVAILABLE
    end

    def evaluate(periods)
      company_id = periods.first.company_id
      ids = periods.map(&:id)
      ActiveRecord::Associations::Preloader.new(records: periods, associations: {
        payroll_items: [ :payroll_item_earnings, :payroll_item_field_entries, :check_events, { payroll_item_deductions: :deduction_type } ],
        payroll_liability_postings: :entries
      }).call

      item_ids = periods.flat_map { |period| period.payroll_items.map(&:id) }
      company_periods = PayPeriod.where(company_id: company_id)
      original_items = PayrollItem.where(company_id: company_id, pay_period_id: company_periods.select(:id),
        id: periods.flat_map { |period| period.payroll_items.filter_map(&:correction_for_payroll_item_id) })
        .includes(:pay_period, :check_events).index_by(&:id)
      dates_to_check = ids | original_items.values.map(&:pay_period_id)
      changed_dates = changed_pay_dates(company_id, dates_to_check)
      repaired_items = AuditLog.where(company_id: company_id, record_type: "PayrollItem",
        record_id: item_ids | original_items.keys, action: PaycheckLabelRepair::ACTION).pluck(:record_id).to_set
      imported = PriorProviderHistoryOnboarding.where(company_id: company_id).pluck(Arel.sql("evidence -> 'source_run_ids'"))
        .flatten.compact.map(&:to_i).to_set
      legacy_items = PayrollItemLegacyDisposition.where(company_id: company_id, payroll_item_id: item_ids).pluck(:payroll_item_id).to_set
      pending_items = TimeTrackingFinancialCorrectionLink.where(company_id: company_id, payroll_item_id: item_ids, accepted_at: nil)
        .pluck(:payroll_item_id).to_set
      pending_periods = TimeTrackingManualAllocation.pending_payment_resolution.where(company_id: company_id, pay_period_id: ids)
        .pluck(:pay_period_id).to_set
      loan_payments = LoanTransaction.payments.joins(:employee_loan).where(company_id: company_id, payroll_item_id: item_ids, source: "payroll")
        .order(:id).pluck(:payroll_item_id, :employee_loan_id, :amount, "employee_loans.deduction_type_id")
        .map { |row| LoanPayment.new(*row) }.group_by(&:payroll_item_id)

      PayrollLegacyEmployerComponents.with_postings_for(ids) do
        periods.map do |period|
          validate_period!(period, imported:, changed_dates:, legacy_items:, pending_items:, pending_periods:, original_items:, repaired_items:)
          journals = Events.new(period, loan_payments).journals
          choices = journals.flat_map { |journal| journal.lines.filter_map(&:choice) }.uniq
          Result.new(status: choices.empty? ? :ready : :needs_choices, pay_period_id: period.id,
            journals: journals, choices: choices, reason: nil)
        rescue Refusal => error
          refused(period.id, error.message)
        rescue PayrollComponentMirrors::AmbiguousHistoryError, PayrollInsuranceComponents::AmbiguousHistoryError
          refused(period.id, "Saved deduction or contribution detail is ambiguous.")
        end
      end
    end

    def changed_pay_dates(company_id, period_ids)
      logged_dates = AuditLog.where(company_id: company_id, record_type: "PayPeriod", record_id: period_ids,
        action: "correct_committed_pay_date").pluck(:record_id)
      postings = PayrollLiabilityPosting.where(company_id: company_id, pay_period_id: period_ids)
      restated_dates = postings.where(posting_type: "replacement").or(postings.where("metadata->'old_pay_date' IS NOT NULL"))
        .distinct.pluck(:pay_period_id)
      (logged_dates | restated_dates).to_set
    end

    def validate_period!(period, imported:, changed_dates:, legacy_items:, pending_items:, pending_periods:, original_items:, repaired_items:)
      items = period.payroll_items
      if period.retired_history? || imported.include?(period.id)
        raise Refusal, "This payroll is imported or already accounted for in historical records."
      end
      unless period.committed? && period.committed_at && period.pay_date && !period.parallel_run? && !period.training_baseline?
        raise Refusal, "Only finalized payroll can make an accounting entry."
      end
      if items.empty? || items.any? { |item| item.company_id != period.company_id || legacy_items.include?(item.id) }
        raise Refusal, "This payroll is missing its paycheck detail."
      end
      if changed_dates.include?(period.id)
        raise Refusal, "The pay date was changed after payroll was finalized."
      end
      if items.any? { |item| repaired_items.include?(item.id) || item.check_events.any? { |event| event.event_type == "replaced" } }
        raise Refusal, "A financial replacement or repair overwrote the original paycheck detail."
      end
      if period.rollback_review_required? || pending_periods.include?(period.id) || items.any? { |item| pending_items.include?(item.id) }
        raise Refusal, "Resolve the pending payroll correction first."
      end

      items.select(&:correction_entry?).each do |item|
        origin = original_items[item.correction_for_payroll_item_id]
        unless period.supplemental? && period.run_purpose == "correction" &&
            item.calculation_context_snapshot.dig("corrective_paycheck", "component_ledger_version") == 1 &&
            origin&.employee_id == item.employee_id && origin.pay_period_id == period.corrects_pay_period_id &&
            origin.pay_period.committed? && !origin.pay_period.voided? && !origin.payroll_reversed_at? &&
            !imported.include?(origin.pay_period_id) &&
            !repaired_items.include?(origin.id) && !origin.pay_period.rollback_review_required? &&
            origin.check_events.none? { |event| event.event_type == "replaced" }
          raise Refusal, "The corrective paycheck is missing a verified original and saved component detail."
        end
        if changed_dates.include?(origin.pay_period_id)
          raise Refusal, "The original payroll's pay date was changed after payroll was finalized."
        end
      end
    end

    def refused(period_id, reason)
      Result.new(status: :refused, pay_period_id: period_id, journals: [], choices: [], reason: reason)
    end
  end
end
