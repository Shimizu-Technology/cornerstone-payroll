# frozen_string_literal: true

class NonEmployeeCheck < ApplicationRecord
  class PaymentStateError < ArgumentError; end

  # The payroll this payment belongs to is on a payment hold, so it can't be
  # recorded as printed or paid yet (only with the hold rule on).
  class PayRunOnHold < PaymentStateError
    RECORD_LATER = "If you already sent this payment, record it once the hold is cleared."

    attr_reader :code, :pay_period_id

    def initialize(hold, pay_period_id)
      @code = hold.code if hold.respond_to?(:code)
      @pay_period_id = pay_period_id
      super("#{hold.message} #{RECORD_LATER}")
    end
  end

  CHECK_TYPES = %w[
    contractor tax_deposit grt estimated_tax w1_balance swica
    child_support garnishment vendor reimbursement other
  ].freeze
  PAYMENT_PERIOD_TYPES = %w[none pay_period month quarter year].freeze
  PAYMENT_METHODS = %w[check ach eftps wire card cash other].freeze

  # Stable identifiers for auto-generated checks. Survives user-driven renames
  # of `payable_to`. Used by the unique index that prevents duplicate
  # auto-generated checks per pay period.
  AUTO_GENERATED_TYPES = {
    fit_deposit: "fit_deposit"
  }.freeze

  belongs_to :pay_period, optional: true
  belongs_to :company
  # Legacy test-workspace demos still have a pre-migration DB trigger on this
  # table until the Track B Migrate phase drops it; new-shape demos can issue
  # plain-paper FIT and non-employee checks like live clients.
  validate { errors.add(:base, Company::DEMO_UNAVAILABLE_MESSAGE) if company&.legacy_demo? }
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :paid_by, class_name: "User", optional: true
  # The contractor record a one-off contractor check paid, set from the
  # year-end checklist, so the amount joins that contractor's single 1099.
  belongs_to :payee_employee, class_name: "Employee", optional: true, inverse_of: :linked_non_employee_checks
  # Use :delete_all (not :destroy) because NonEmployeeCheckEdit#readonly? is
  # true once persisted (audit records are immutable). :destroy would call
  # `destroy` on each edit which raises ActiveRecord::ReadOnlyRecord. The DB
  # also has ON DELETE CASCADE so the edits get cleaned up either way.
  has_many :edits, -> { order(created_at: :desc) },
           class_name: "NonEmployeeCheckEdit",
           dependent: :delete_all
  has_many :line_items,
           -> { ordered },
           class_name: "NonEmployeeCheckLineItem",
           dependent: :destroy,
           inverse_of: :non_employee_check
  has_many :payroll_liability_check_allocations,
           inverse_of: :non_employee_check,
           dependent: :restrict_with_error
  has_many :check_catch_ups, dependent: :restrict_with_error
  has_one :current_catch_up, -> { current }, class_name: "CheckCatchUp"
  has_one :non_employee_check_supersession, dependent: :restrict_with_error
  has_many :check_reconciliation_events, dependent: :restrict_with_error
  has_many :remittance_settlement_applications, dependent: :restrict_with_error

  accepts_nested_attributes_for :line_items, allow_destroy: true

  before_validation :normalize_payment_period_type
  before_validation :clear_inapplicable_tax_period_fields
  # A linked check's amount goes on its contractor's 1099. Changing who the
  # check is payable to breaks that tie, so the link is removed on every
  # save path and the check returns to the unresolved one-off payees.
  before_save :clear_payee_link_when_payee_renamed
  after_save :record_payee_link_cleared_by_rename

  validates :payable_to, presence: true
  validates :amount, presence: true, numericality: { greater_than: 0 }
  validates :check_type, presence: true, inclusion: { in: CHECK_TYPES }
  validates :payment_period_type, presence: true, inclusion: { in: PAYMENT_PERIOD_TYPES }
  validates :payment_method, presence: true, inclusion: { in: PAYMENT_METHODS }
  validates :tax_year,
            numericality: { only_integer: true, greater_than_or_equal_to: 2000, less_than_or_equal_to: 2100 },
            allow_nil: true
  validates :tax_quarter, numericality: { only_integer: true, in: 1..4 }, allow_nil: true
  validates :tax_month, numericality: { only_integer: true, in: 1..12 }, allow_nil: true
  validate :payment_period_fields_match_type
  validate :line_item_total_matches_amount
  validate :paid_by_matches_company
  validate :paid_state_is_complete
  validate :payee_employee_is_company_contractor, if: :will_save_change_to_payee_employee_id?
  # Mirrors the DB-level partial unique index `idx_ne_checks_on_company_check_num`
  # so that a duplicate `check_number` (now editable through the Edit modal)
  # surfaces as a clean 422 with a field error instead of bubbling
  # `ActiveRecord::RecordNotUnique` out of the controller as a 500.
  # `allow_nil`/`allow_blank` keep the validation aligned with the partial
  # index (which only enforces uniqueness when check_number IS NOT NULL).
  validates :check_number,
            uniqueness: { scope: :company_id, allow_nil: true },
            allow_blank: true

  scope :active, -> { where(voided: false).where.not(id: NonEmployeeCheckSupersession.select(:non_employee_check_id)) }
  scope :without_externally_paid_remittances, -> {
    where.not(id: RemittanceSettlementApplication.active.joins(:settlement)
      .where(remittance_settlements: { payer: %w[client other] }).select(:non_employee_check_id))
  }
  # An unpaid paper check with no number is a draft: it can't be printed or
  # handed over, so it stays out of transmittals. A paid one is history (paid
  # before numbers were required) and stays in, with a blank number, so the
  # log keeps its amount. Electronic payments never carry a check number and
  # stay in. Printing still needs a number either way (mark_printed!).
  scope :without_unnumbered_drafts, -> {
    where("non_employee_checks.payment_method <> 'check' " \
      "OR NULLIF(BTRIM(non_employee_checks.check_number), '') IS NOT NULL " \
      "OR non_employee_checks.paid_at IS NOT NULL")
  }
  scope :without_catch_ups, -> { where.not(id: CheckCatchUp.current.select(:non_employee_check_id)) }
  scope :printed, -> { where.not(printed_at: nil) }
  scope :unprinted, -> { where(printed_at: nil, voided: false) }
  scope :standalone, -> { where(pay_period_id: nil) }
  scope :by_type, ->(type) { where(check_type: type) }

  def caught_up?
    paid_at.present? && (issued_outside_app? || current_catch_up.present?)
  end

  def printed?
    printed_at.present?
  end

  # The Ruby form of without_unnumbered_drafts: unpaid, paper, no number.
  def unnumbered_draft?
    payment_method == "check" && check_number.blank? && paid_at.blank?
  end

  # A paper check paid without a number: history, listed with a blank
  # number. Nothing (a transmittal override included) gives it one.
  def paid_without_number?
    payment_method == "check" && check_number.blank? && paid_at.present?
  end

  def prepared?
    printed? || (prepared_at.present? && prepared_source_updated_at == updated_at)
  end

  def mark_package_prepared!
    return if prepared_at.present? && prepared_source_updated_at == updated_at

    self.class.transaction do
      lock_check_write!
      lock!
      raise PaymentStateError, "Historical checks cannot be prepared" if caught_up?

      update_columns(prepared_at: Time.current, prepared_source_updated_at: updated_at)
    end
  end

  # The check write protocol for this check's company and pay period, before
  # its row lock.
  def lock_check_write!
    CheckWriteLock.lock!(company_id: company_id, pay_period_ids: [ pay_period_id ])
  end

  def voided?
    voided
  end

  # Runs the block once every one of these payrolls may release payment, as
  # paychecks and direct deposits do, or raises PayRunOnHold before anything
  # is written. Only with the hold rule on; off, this is just the block. Call
  # it inside a transaction that holds the check write lock, and before any
  # check row lock: the check also locks clock rows. Nested calls for a
  # payroll already checked reuse the answer.
  def self.with_pay_runs_released(pay_period_ids, &block)
    return block.call unless PayrollSourceFreshness.rule_on?

    first, *rest = pay_period_ids.compact.uniq.sort
    return block.call unless first

    pay_period = uncached { PayPeriod.find(first) }
    checked = false
    begin
      PayrollSourceFreshness.fence_release!(pay_period) do
        checked = true
        with_pay_runs_released(rest, &block)
      end
    rescue PayrollSourceFreshness::Error => e
      raise if checked

      raise PayRunOnHold.new(e, first)
    end
  end

  # Marks these checks printed under the check write lock and in ascending id
  # order, so bulk printing can't deadlock with a check delivery or a
  # renumber. With the hold rule on, one check of a payroll on hold refuses
  # them all. reviewed: id => ReviewedCheckState::Entry for every check, each
  # checked again under its row lock. Returns how many.
  # actor: the staff member printing, recorded on each check (as Mark
  # Printed does), so "who printed" is known for batch and print-run prints.
  def self.mark_all_printed!(checks, reviewed: {}, actor: nil)
    checks = checks.sort_by(&:id)
    return 0 if checks.empty?

    transaction do
      checks.map(&:company_id).uniq.sort.each do |company_id|
        CheckWriteLock.lock!(company_id: company_id,
          pay_period_ids: checks.select { |check| check.company_id == company_id }.map(&:pay_period_id))
      end
      with_pay_runs_released(checks.reject(&:voided?).map(&:pay_period_id)) do
        checks.each { |check| check.mark_printed!(reviewed: reviewed[check.id], actor:, batch: true) }
      end
      checks.size
    end
  end

  # reviewed: the ReviewedCheckState::Entry the person saw when they chose
  # Mark Printed. Checked first, under the lock and past the query cache, so
  # a renumber, a cleared number or an edit that lands first is refused (409)
  # instead of certifying a number they never reviewed. Internal callers that
  # print what they just loaded pass nothing.
  #
  # actor: the staff member who printed it. Given, an audit row records who
  # printed which check, inside the same transaction (the expanded payment
  # shows it); without one (internal callers) nothing is recorded.
  def mark_printed!(reviewed: nil, actor: nil, batch: false)
    self.class.transaction do
      ActiveRecord::Base.uncached do
        lock_check_write!
        self.class.with_pay_runs_released(held_pay_run_ids) do
          with_lock do
            ReviewedCheckState.verify_row!(self, reviewed) if reviewed
            raise ArgumentError, "Historical checks cannot be printed" if caught_up?
            raise ArgumentError, "Cannot print a voided check" if voided?
            raise ArgumentError, "This software check is superseded by a payroll check" if non_employee_check_supersession
            raise ArgumentError, "Only check payments can be printed" unless payment_method == "check"
            raise ArgumentError, "Confirm a check number before printing this check" if check_number.blank?

            update!(
              printed_at: printed_at || Time.current,
              print_count: print_count + 1
            )
            record_printed!(actor:, batch:) if actor
          end
        end
      end
    end
  end

  # The saved version a page reviews this check at: updated_at to the
  # microsecond, as stored, then a short fingerprint of what can change
  # without a save: its package preparation (written with update_columns)
  # and the date its face shows (a pay-date correction on its pay run moves
  # it). Any of them changing changes the version. Opaque to the page.
  def review_version
    return unless updated_at

    "#{updated_at.utc.iso8601(6)}~#{review_fingerprint}"
  end

  # Whether version is this row's current saved version. Both sides are
  # compared in one form: the time part as an exact instant, the
  # fingerprint as given.
  def review_version?(version)
    return false unless version.is_a?(String) && updated_at

    time, fingerprint = version.strip.split("~", 2)
    Time.iso8601(time.to_s).to_r == updated_at.to_r && fingerprint == review_fingerprint
  rescue ArgumentError
    false
  end

  # reviewed: the ReviewedCheckState::Entry the person saw when they chose
  # Confirm Paid. Checked first, under the lock and past the query cache, so
  # a renumber or edit that lands first is refused (409) before anything is
  # recorded. Internal callers (remittance recording) pass nothing.
  def mark_paid!(actor:, payment_date:, confirmation_number: nil, recording_remittance: false, reviewed: nil)
    Company.transaction do
      lock_check_write!
      ActiveRecord::Base.uncached do
        self.class.with_pay_runs_released(held_pay_run_ids(recording_paid: true)) do
          with_lock do
            ReviewedCheckState.verify_row!(self, reviewed) if reviewed
            raise PaymentStateError, "Cannot mark a voided payment as paid" if voided?
            raise PaymentStateError, "This software check is superseded by a payroll check" if non_employee_check_supersession
            next false if paid_at.present?
            if !recording_remittance && RemittanceSettlement.current.unapplied.where(company_id:).naming_payments(id).exists?
              raise PaymentStateError, "Resolve or withdraw the recorded remittance proof for this payment in the Liability Center before marking it paid"
            end
            if payment_method == "check" && !printed? && (!prepared? || !CheckPackagePreparation.current_for?(self))
              raise PaymentStateError, "Generate a current check package before marking it paid"
            end
            if payment_method.in?(%w[ach eftps wire card]) && confirmation_number.to_s.strip.blank?
              raise PaymentStateError, "Confirmation number is required for electronic payments"
            end

            update!(
              payment_date: Date.iso8601(payment_date.to_s),
              confirmation_number: confirmation_number.to_s.strip.presence || self.confirmation_number,
              paid_at: Time.current,
              paid_by: actor
            )
            true
          end
        end
      end
    end
  rescue Date::Error
    raise PaymentStateError, "Payment date is invalid"
  end

  def void!(reason:, confirmed_destroyed_or_unsent: false)
    raise PaymentStateError, "Void reason is required" if reason.blank?

    self.class.transaction do
      lock_check_write!
      with_lock do
        raise PaymentStateError, "Already voided" if voided?
        raise PaymentStateError, "This software check is superseded by a payroll check" if non_employee_check_supersession
        if (settlement_id = remittance_settlement_applications.active.pick(:settlement_id))
          raise PaymentStateError, "This payment is linked to recorded settlement ##{settlement_id}. Use Void payment record."
        end
        if issued_reservation_with_unresolved_proof?
          if RemittanceSettlement.current.unapplied.exists?(company_id:, instrument_check_id: id)
            raise PaymentStateError, "Resolve the remittance proof for this instrument before voiding it"
          end
          unless confirmed_destroyed_or_unsent && !recorded_delivery_evidence? && !check_reconciliation_events.exists?
            raise PaymentStateError, "Confirm the issued check was destroyed or never sent before voiding it"
          end
        end
        raise PaymentStateError, "Reverse the clearing evidence before voiding this check" if CheckReconciliationStatus.for(self) == "cleared"

        update!(
          voided: true,
          voided_at: Time.current,
          void_reason: reason
        )
      end
    end
  end

  def check_status
    return "superseded" if non_employee_check_supersession
    return "voided" if voided?
    return "paid" if paid_at.present?
    return "printed" if printed?
    return "prepared" if prepared?
    return "unprinted" if check_number.present?
    "pending"
  end


  def record_printed!(actor:, batch:)
    AuditLog.record!(
      user: actor,
      company_id:,
      action: NonEmployeeCheckDetails::PRINTED_ACTION,
      record_type: "non_employee_checks",
      record_id: id,
      subject_name: payable_to,
      metadata: { check_number:, print_count:, printed_at: printed_at&.iso8601, batch: }
    )
  end
  private :record_printed!

  def issued_reservation_with_unresolved_proof?
    paid_at.nil? && payment_method == "check" && RemittanceSettlement.current.unapplied.where(company_id:).naming_payments(id).exists?
  end

  def duplicate_remittance_reservation_voidable?
    !voided? && issued_reservation_with_unresolved_proof? &&
      !RemittanceSettlement.current.unapplied.exists?(company_id:, instrument_check_id: id) &&
      !recorded_delivery_evidence? && !check_reconciliation_events.exists?
  end

  # Delivery events belong to employee checks. A matching number in the same
  # company is still evidence to review before releasing a paper instrument.
  def recorded_delivery_evidence?
    check_number.present? && CheckEvent.deliveries.where(company_id:, check_number:).exists?
  end

  def liability_payment?
    payroll_liability_check_allocations.exists?
  end

  # Includes a pay run's own federal income tax check from before its taxes
  # were on Taxes owed, which reserves nothing.
  def payroll_tax_payment?
    auto_generated_type == AUTO_GENERATED_TYPES[:fit_deposit] || liability_payment?
  end

  def standalone?
    pay_period_id.nil?
  end

  def effective_payment_date
    payment_date || pay_period&.pay_date || (created_at && PayrollBusinessClock.date_for(created_at)) || PayrollBusinessClock.today
  end

  # What review_version fingerprints besides updated_at.
  def review_fingerprint
    Digest::SHA256.hexdigest([
      prepared_at&.utc&.iso8601(6), prepared_source_updated_at&.utc&.iso8601(6), effective_payment_date.iso8601
    ].join("|"))[0, 16]
  end

  def voucher_line_items
    loaded = line_items.to_a.reject(&:marked_for_destruction?)
    return loaded if loaded.any?

    [
      NonEmployeeCheckLineItem.new(
        non_employee_check: self,
        description: memo.presence || description.presence || check_type.to_s.titleize,
        reference_number: reference_number,
        service_period: voucher_period_label,
        amount: amount,
        position: 0
      )
    ]
  end

  private

  # The payroll to check for a hold before this payment is recorded, read
  # again under the check write lock: none for a voided payment, or for one
  # already paid, whose own answer says what is wrong.
  def held_pay_run_ids(recording_paid: false)
    return [] unless PayrollSourceFreshness.rule_on?

    voided, paid_at, pay_period_id = self.class.uncached { self.class.where(id: id).pick(:voided, :paid_at, :pay_period_id) }
    voided || (recording_paid && paid_at) ? [] : [ pay_period_id ]
  end

  def normalize_payment_period_type
    self.payment_period_type = if pay_period_id.present?
      "pay_period"
    else
      payment_period_type.presence || "none"
    end
  end

  def clear_inapplicable_tax_period_fields
    case payment_period_type
    when "month"
      self.tax_quarter = nil
    when "quarter"
      self.tax_month = nil
    when "year"
      self.tax_month = nil
      self.tax_quarter = nil
    else
      self.tax_year = nil
      self.tax_month = nil
      self.tax_quarter = nil
    end
  end

  def payment_period_fields_match_type
    if pay_period_id.present? && payment_period_type != "pay_period"
      errors.add(:payment_period_type, "must be pay_period when tied to a pay period")
    end

    case payment_period_type
    when "month"
      errors.add(:tax_year, "is required for monthly payments") if tax_year.blank?
      errors.add(:tax_month, "is required for monthly payments") if tax_month.blank?
    when "quarter"
      errors.add(:tax_year, "is required for quarterly payments") if tax_year.blank?
      errors.add(:tax_quarter, "is required for quarterly payments") if tax_quarter.blank?
    when "year"
      errors.add(:tax_year, "is required for yearly payments") if tax_year.blank?
    end
  end

  def line_item_total_matches_amount
    active_line_items = line_items.reject(&:marked_for_destruction?)
    return if active_line_items.empty?
    return if amount.blank?

    total = active_line_items.sum { |item| item.amount.to_d }
    return if total == amount.to_d

    errors.add(:line_items, "must total the check amount")
  end

  def voucher_period_label
    case payment_period_type
    when "month"
      return nil if tax_year.blank? || tax_month.blank?
      "#{Date::MONTHNAMES[tax_month]} #{tax_year}"
    when "quarter"
      return nil if tax_year.blank? || tax_quarter.blank?
      "Q#{tax_quarter} #{tax_year}"
    when "year"
      tax_year&.to_s
    when "pay_period"
      return nil unless pay_period
      DateRangeLabel.join(pay_period.start_date.strftime("%m/%d/%Y"), pay_period.end_date.strftime("%m/%d/%Y"))
    end
  end

  def clear_payee_link_when_payee_renamed
    @payee_link_cleared_from = nil
    return unless persisted? && will_save_change_to_payable_to? && payee_employee_id_in_database.present?

    @payee_link_cleared_from = payee_employee_id_in_database
    self.payee_employee_id = nil
  end

  # Written in the same transaction as the rename: an edit-history row on
  # the check and an audit entry, like an undo from the year-end checklist.
  def record_payee_link_cleared_by_rename
    previous = @payee_link_cleared_from
    return unless previous

    @payee_link_cleared_from = nil
    contractor = Employee.find_by(id: previous)
    previous_payable_to, = saved_change_to_payable_to
    reason = "Payee changed from #{previous_payable_to} to #{payable_to}, so the check is no longer linked to " \
             "#{contractor&.full_name || 'its contractor'} for the 1099-NEC"
    edits.create!(
      edited_by: Current.user,
      before: { "payee_employee_id" => previous },
      after: { "payee_employee_id" => nil },
      changed_fields: [ "payee_employee_id" ],
      reason: reason
    )
    AuditLog.record!(
      user: Current.user, actor: Current.actor || AuditActor.system_job(self.class.name),
      organization_id: company.organization_id, company_id: company_id,
      action: "year_end_one_off_payees#unlinked", record_type: "non_employee_checks", record_id: id,
      subject_name: "#{company.name} #{effective_payment_date.year} 1099: unlinked 1 one-off check (payee renamed)",
      metadata: {
        tax_year: effective_payment_date.year,
        reason: "payee_renamed",
        checks: [ {
          id: id, check_number: check_number, payable_to: payable_to, previous_payable_to: previous_payable_to,
          amount: amount.to_d.round(2).to_s("F"), previous_employee_id: previous, previous_employee_name: contractor&.full_name
        } ]
      }
    )
  end

  def payee_employee_is_company_contractor
    return if payee_employee_id.nil?

    errors.add(:payee_employee, "must be a contractor of this client") unless check_type == "contractor" && payee_employee&.company_id == company_id && payee_employee.contractor?
  end

  def paid_by_matches_company
    return if paid_by.blank? || company.blank? || paid_by.organization_id == company.organization_id

    errors.add(:paid_by, "must belong to the payment company's organization")
  end

  def paid_state_is_complete
    if paid_at.present?
      errors.add(:payment_date, "is required for a paid payment") if payment_date.blank?
      errors.add(:paid_by, "is required for a paid payment") if paid_by.blank?
      if payment_method == "check" && printed_at.blank? && prepared_at.blank? && !issued_outside_app?
        errors.add(:base, "A generated check package is required before a check can be paid")
      end
      if payment_method.in?(%w[ach eftps wire card]) && confirmation_number.to_s.strip.blank?
        errors.add(:confirmation_number, "is required for a paid electronic payment")
      end
    elsif paid_by.present?
      errors.add(:paid_at, "is required when a paid-by user is recorded")
    end
  end
end
