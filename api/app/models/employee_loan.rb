# frozen_string_literal: true

class EmployeeLoan < ApplicationRecord
  TRACKING_MODES = %w[balance_tracked recurring_no_balance].freeze
  STATUSES = %w[active paid_off suspended stopped].freeze
  BALANCE_SOURCES = %w[new_loan quickbooks statement employee_confirmation other_verified].freeze
  PAYOFF_UNDO_STATUSES = %w[active suspended].freeze
  PAYOFF_CHANGED_MESSAGE = "This loan changed after the payoff. Reload the loan to see its history."

  class NoLongerPaidOff < ArgumentError; end

  belongs_to :employee
  belongs_to :company
  belongs_to :deduction_type, optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :stopped_by, class_name: "User", optional: true
  # Declared before loan_transactions so a delete is refused before any
  # transaction is destroyed (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md R2-S5).
  has_many :schedule_entries, class_name: "EmployeeLoanScheduleEntry", dependent: :restrict_with_error
  has_many :loan_schedule_lines, class_name: "PayrollItemLoanScheduleLine", dependent: :restrict_with_error
  has_many :loan_transactions, dependent: :destroy
  has_many :employee_payroll_fields, dependent: :nullify

  before_validation :initialize_balance_provenance

  validates :name, presence: true
  validates :tracking_mode, presence: true, inclusion: { in: TRACKING_MODES }
  validates :original_amount, presence: true, numericality: { greater_than: 0 }, if: :balance_tracked?
  validates :current_balance, presence: true, numericality: { greater_than_or_equal_to: 0 }, if: :balance_tracked?
  validates :opening_balance, presence: true, numericality: { greater_than: 0 }, if: :balance_tracked?
  validates :balance_as_of, presence: true, if: :balance_tracked?
  validates :balance_source, presence: true, inclusion: { in: BALANCE_SOURCES }, if: :balance_tracked?
  validates :payment_amount, numericality: { greater_than: 0 }, allow_nil: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :deduction_schedule, inclusion: { in: LoanSchedules::SCHEDULES }
  validates :payment_amount, presence: { message: "is required to deduct on a schedule" }, if: -> { LoanSchedules.applies?(self) }

  validate :repayment_scope_is_valid
  validate :tracking_mode_is_immutable, on: :update
  validate :carried_amount_is_kept, on: :update
  validate :tracking_shape_is_valid
  validate :status_shape_is_valid

  scope :active, -> { where(status: "active") }
  scope :paid_off, -> { where(status: "paid_off") }
  scope :for_employee, ->(employee_id) { where(employee_id: employee_id) }

  # A zero-dollar payoff and its undo have no ledger rows. The undo's
  # audit event preserves the dates of that status-only change.
  def self.undone_zero_payoff_dates(company:, loan_ids:, as_of_date:)
    AuditLog.where(company_id: company.id, record_type: "employee_loans", record_id: loan_ids, action: "employee_loans#undo_paid_off")
      .where("metadata ->> 'reversal_transaction_id' IS NULL")
      .where("metadata ->> 'paid_off_date' <= ? AND metadata ->> 'undo_date' > ?", as_of_date.iso8601, as_of_date.iso8601)
      .newest_first.each_with_object({}) do |event, dates|
        dates[event.record_id.to_i] ||= Date.iso8601(event.metadata.fetch("paid_off_date"))
      end
  end

  def active?
    status == "active"
  end

  def paid_off?
    status == "paid_off"
  end

  def stopped?
    status == "stopped"
  end

  def balance_tracked?
    tracking_mode == "balance_tracked"
  end

  def recurring_no_balance?
    tracking_mode == "recurring_no_balance"
  end

  # schedule_line: for a scheduled loan paid by payroll, the line commit step
  # 1 checked (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.5 step 4). It
  # replaces the scheduled_payment_for check, which would see this run's own
  # due once commit step 2 has written it.
  #
  # apply_to_carried: for a manual payment on a loan with a carried amount
  # (§6.4). nil applies it when scheduled loan deductions are on.
  def record_payment!(amount:, pay_period: nil, payroll_item: nil, date: nil, notes: nil, recorded_by: nil, schedule_snapshot: {},
    schedule_line: nil, apply_to_carried: nil)
    raise ArgumentError, "Payment amount must be positive" unless amount.positive?
    if payroll_item.nil?
      # A manual payment takes the schedule locks first, then checks for
      # ledger entries under the loan lock: a commit that writes this loan's
      # first due in between must route it to the carry-aware path (§6.4),
      # in the Organization -> Company -> activation -> loan order (§6.2).
      return LoanSchedules.with_schedule_locks(company) do |locked|
        with_lock do
          next record_manual_payment_with_carry!(amount:, date:, notes:, recorded_by:, apply_to_carried:, locked:) if schedule_entries.exists?

          record_locked_payment!(amount:, pay_period:, payroll_item: nil, date:, notes:, recorded_by:)
        end
      end
    end

    with_lock do
      record_locked_payment!(amount:, pay_period:, payroll_item:, date:, notes:, recorded_by:, schedule_snapshot:, schedule_line:)
    end
  end

  def mark_paid_off!(date: nil, notes: nil, recorded_by: nil)
    return with_carry_locks { mark_paid_off!(date:, notes:, recorded_by:) } if carry_locks_needed?

    with_lock do
      raise ArgumentError, "A recurring deduction without a balance should be stopped, not marked paid off" unless balance_tracked?
      raise ArgumentError, "Loan is already paid off" if paid_off?

      transaction_date = date || PayrollBusinessClock.today
      owed = schedule_entries.exists? ? LoanSchedules::Ledger.owed(self) : 0.to_d
      if current_balance.positive?
        transaction = loan_transactions.create!(
          transaction_type: "payment",
          amount: current_balance,
          balance_before: current_balance,
          balance_after: 0,
          transaction_date: transaction_date,
          notes: notes.presence || "Marked paid off",
          source: "manual",
          recorded_by: recorded_by
        )
      end

      update!(current_balance: 0, status: "paid_off", paid_off_date: transaction_date)
      # Link Mark Paid Off to its payment without relying on free-text notes.
      # A zero-dollar payoff has no payment, so capture the ledger state it closed.
      AuditLog.record!(user: recorded_by, actor: (AuditActor.system_job("Loan payoff") unless recorded_by),
        company_id: company_id, action: "employee_loans#mark_paid_off", record_type: "employee_loans",
        record_id: id, subject_name: name,
        metadata: { zero_balance: transaction.nil?, paid_off_date: paid_off_date,
          latest_transaction_id: transaction&.id || loan_transactions.maximum(:id) })
      # Paying off clears the carry with the balance, whatever the loan's
      # schedule is now (§6.4, R2-S2). owed ≤ balance, so a carry means a
      # positive balance and a transaction to link.
      if owed.positive?
        LoanSchedules::Ledger.append!(self, entry_type: "payment", amount: owed, loan_transaction: transaction)
      end
    end
  end

  def payoff_undo_preview
    payment, carry = payoff_to_undo
    {
      allowed: true,
      kind: payoff_undo_kind(payment),
      payoff_date: paid_off_date,
      balance_to_restore: format("%.2f", payment&.amount || 0),
      carry_to_restore: format("%.2f", carry&.amount || 0),
      version: updated_at.iso8601(6)
    }
  rescue ArgumentError => e
    { allowed: false, reason: e.message }
  end

  def undo_paid_off!(status:, reason:, actor:, expected_version: nil)
    reason = reason.to_s.strip
    raise ArgumentError, "Enter a reason for undoing this payoff." if reason.blank?
    raise ArgumentError, "Choose whether to start taking deductions again or keep them paused." unless PAYOFF_UNDO_STATUSES.include?(status)

    with_carry_locks do
      with_lock do
        payment, carry = payoff_to_undo
        raise ArgumentError, PAYOFF_CHANGED_MESSAGE if expected_version && expected_version != updated_at.iso8601(6)

        payoff_date = paid_off_date
        undo_date = PayrollBusinessClock.today
        balance = payment&.amount || current_balance
        if payment
          reversal = loan_transactions.create!(
            transaction_type: "adjustment", source: "manual", amount: payment.amount,
            balance_before: current_balance, balance_after: balance,
            transaction_date: undo_date, reverses_transaction: payment,
            recorded_by: actor, notes: "Payoff undone: #{reason}"
          )
        end
        update!(current_balance: balance, status: status, paid_off_date: nil)
        reverse_schedule_payment!(carry, reversal) if carry
        AuditLog.record!(user: actor, company_id: company_id, action: "employee_loans#undo_paid_off",
          record_type: "employee_loans", record_id: id, subject_name: name,
          metadata: { reason: reason, payoff_transaction_id: payment&.id, reversal_transaction_id: reversal&.id,
            balance_restored: balance, carry_restored: carry&.amount || 0.to_d,
            paid_off_date: payoff_date, undo_date: undo_date, status: status })
      end
    end
  end

  def suspend!(notes: nil)
    with_lock do
      raise ArgumentError, "Paid-off loans cannot be suspended" if paid_off?
      raise ArgumentError, "Stopped deductions cannot be paused" if stopped?
      raise ArgumentError, "Loan is already suspended" if status == "suspended"

      update!(status: "suspended", notes: append_note(notes))
    end
  end

  def reactivate!(notes: nil)
    with_lock do
      raise ArgumentError, "Paid-off loans cannot be reactivated" if paid_off?
      raise ArgumentError, "Stopped deductions cannot be reactivated; create a new authorized schedule" if stopped?
      raise ArgumentError, "Loan is already active" if active?

      update!(status: "active", notes: append_note(notes))
    end
  end

  def stop!(actor:, reason:)
    with_lock do
      raise ArgumentError, "Only recurring deductions without a balance can be stopped" unless recurring_no_balance?
      raise ArgumentError, "Paid-off loans are already closed" if paid_off?
      raise ArgumentError, "Loan deduction is already stopped" if stopped?
      raise ArgumentError, "Enter why this deduction is being stopped" if reason.to_s.strip.blank?
      if schedule_entries.exists? && (owed = LoanSchedules::Ledger.owed(self)).positive?
        raise ArgumentError, LoanSchedules.carried_message(self, owed, "stopping")
      end

      update!(
        status: "stopped",
        stopped_at: Time.current,
        stopped_by: actor,
        notes: append_note("Stopped: #{reason.to_s.strip}")
      )
    end
  end

  def record_addition!(amount:, date: nil, notes: nil, recorded_by: nil)
    raise ArgumentError, "Addition amount must be positive" unless amount.positive?
    raise ArgumentError, "A recurring deduction without a balance cannot receive a loan advance" unless balance_tracked?

    with_lock do
      balance_before = current_balance
      loan_transactions.create!(
        transaction_type: "addition",
        amount: amount,
        balance_before: balance_before,
        balance_after: balance_before + amount,
        transaction_date: date || PayrollBusinessClock.today,
        notes: notes,
        source: "manual",
        recorded_by: recorded_by
      )

      update!(
        current_balance: (balance_before + amount).round(2),
        status: "active",
        paid_off_date: nil
      )
    end
  end

  # Calculation is read-only; the ledger moves only when payroll is committed.
  #
  # A scheduled loan needs pay_period: (leaving it out raises, so no caller
  # silently falls back to every payday). It returns the line's target for
  # requested_amount: :scheduled, and min(requested, target) for a number
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §5.1). schedule_line: lets the
  # calculator reuse a line it already worked out.
  def scheduled_payment_for(pay_date:, requested_amount:, pay_period: nil, schedule_line: nil)
    if LoanSchedules.applies?(self)
      raise ArgumentError, "#{name} deducts on a schedule; a payroll run is required" unless pay_period
      return 0.to_d unless LoanSchedules.eligible?(self, pay_date: pay_period.pay_date)

      line = schedule_line || LoanSchedules::RunContext.new(pay_period).line_for(self)
      target = line ? line.target.to_d : 0.to_d
      return target if requested_amount == :scheduled

      return [ requested_amount.to_d.round(2), target ].min
    end

    return 0.to_d unless active?
    return 0.to_d if first_deduction_date.present? && pay_date < first_deduction_date
    return 0.to_d if balance_as_of.present? && pay_date < balance_as_of

    requested = requested_amount.to_d.round(2)
    return requested if recurring_no_balance?

    [ requested, training_replay_balance_before(pay_date) ].min.round(2)
  end

  def reverse_payroll_payment!(payment, actor:, reason:)
    with_lock do
      payment.reload
      return if payment.reversal
      raise ArgumentError, "Payment does not belong to this loan" unless payment.employee_loan_id == id && payment.source == "payroll"

      new_balance = balance_tracked? ? current_balance + payment.amount : nil
      reversal = loan_transactions.create!(
        transaction_type: "adjustment", source: "payroll", amount: payment.amount,
        balance_before: current_balance, balance_after: new_balance,
        transaction_date: PayrollBusinessClock.today, payroll_item: payment.payroll_item,
        pay_period: payment.pay_period, reverses_transaction: payment,
        recorded_by: actor, notes: "Payroll void: #{reason}"
      )
      if balance_tracked?
        update!(current_balance: new_balance, status: paid_off? ? "active" : status, paid_off_date: nil)
      end
      # The money goes back on the books as owed, whatever the loan's
      # schedule is now (§3.3, S1). The month's due stays.
      entry = schedule_entries.find_by(loan_transaction_id: payment.id, entry_type: "payment")
      reverse_schedule_payment!(entry, reversal) if entry
    end
  end

  # The balance scheduled-loan math caps against: the current balance, less
  # earlier practice payroll payments in a training replay (as for payroll).
  def schedule_balance_before(pay_date)
    training_replay_balance_before(pay_date)
  end

  # A stopped field assignment must not hide a separate legacy schedule.
  # Calculation and commit use the same eligibility rule for either source.
  def repayment_schedule_active_on?(pay_date)
    field_schedule_active = employee_payroll_fields.active.effective_on(pay_date).joins(:payroll_field_definition)
      .where(payroll_field_definitions: { active: true }).exists?
    legacy_schedule_active = deduction_type&.active? &&
      employee.employee_deductions.active.exists?(deduction_type_id: deduction_type_id)

    field_schedule_active || legacy_schedule_active == true
  end

  private

  def payoff_to_undo
    raise ArgumentError, "A recurring deduction without a balance cannot be marked paid off." unless balance_tracked?
    raise NoLongerPaidOff, "This loan is no longer paid off." unless paid_off?
    raise ArgumentError, PAYOFF_CHANGED_MESSAGE unless paid_off_date && current_balance.zero?
    raise ArgumentError, "This payoff is dated in the future. Try again on or after the payoff date." if paid_off_date > PayrollBusinessClock.today

    # Check write order as well as effective date. A later entry can be
    # backdated, and a backdated payoff must still be the latest dated entry.
    payment = loan_transactions.order(id: :desc).first
    return [ nil, nil ] if zero_balance_payoff?(payment)
    raise ArgumentError, "This loan has no recorded manual payoff to undo." unless payment

    unless payment.transaction_type == "payment" && payment.transaction_date == paid_off_date &&
        payment.balance_after&.zero? && payment.balance_before == payment.amount
      raise ArgumentError, PAYOFF_CHANGED_MESSAGE
    end
    if payment.source == "payroll"
      raise ArgumentError, "Payroll paid off this loan. Void or correct that payroll to restore the balance."
    end
    if payment.source != "manual" || payment.reversal ||
        loan_transactions.where("transaction_date > ?", paid_off_date).exists?
      raise ArgumentError, PAYOFF_CHANGED_MESSAGE
    end

    [ payment, schedule_entries.find_by(loan_transaction_id: payment.id, entry_type: "payment") ]
  end

  def zero_balance_payoff?(latest_transaction)
    entry = mark_paid_off_audits.where("created_at >= ?", updated_at).newest_first.first
    return false unless entry
    # Older Marks used the default audit event without payoff metadata. With
    # no ledger history, a contemporaneous Mark is enough to identify it.
    return latest_transaction.nil? unless entry.metadata.key?("zero_balance")

    entry.metadata["zero_balance"] && entry.metadata["paid_off_date"] == paid_off_date.iso8601 &&
      entry.metadata["latest_transaction_id"] == latest_transaction&.id
  end

  def payoff_undo_kind(payment)
    return "marked_paid_off" unless payment

    # Older manual ledger rows establish a payment, even when the audit log
    # doesn't link that payment to the specific staff action that wrote it.
    marked = mark_paid_off_audits.where("metadata @> ?", { zero_balance: false, latest_transaction_id: payment.id }.to_json).exists?
    marked ? "marked_paid_off" : "recorded_payment"
  end

  def mark_paid_off_audits
    AuditLog.where(company_id: company_id, record_type: "employee_loans", record_id: id, action: "employee_loans#mark_paid_off")
  end

  def reverse_schedule_payment!(entry, reversal)
    LoanSchedules::Ledger.append!(self, entry_type: "payment_reversal", amount: entry.amount, reverses_entry: entry,
      loan_transaction: reversal, pay_period_id: reversal.pay_period_id, payroll_item_id: reversal.payroll_item_id)
  end

  # The payment itself, under the loan lock (and, for a manual payment on a
  # loan without ledger entries, the schedule locks record_payment! took).
  def record_locked_payment!(amount:, pay_period:, payroll_item:, date:, notes:, recorded_by:, schedule_snapshot: {}, schedule_line: nil)
    if payroll_item
      existing = loan_transactions.payments.find_by(payroll_item_id: payroll_item.id)
      if existing && !existing.reversal
        raise ArgumentError, "Payroll loan payment differs from its recorded amount" unless existing.amount == amount
        return existing.amount
      end
      unless payroll_item.employee_id == employee_id && payroll_item.company_id == company_id
        raise ArgumentError, "Payroll loan payment belongs to another employee or client"
      end
      raise ArgumentError, "Reversed payroll payments cannot be reapplied; create a correction payroll" if existing
      lock_repayment_configuration!
      snapshot = schedule_snapshot.to_h.stringify_keys
      if snapshot["tracking_mode"].present? && snapshot["tracking_mode"] != tracking_mode
        raise ArgumentError, "#{name}: deduction type changed. Unapprove and recalculate this payroll before committing"
      end
      default_request_changed = snapshot["default"] && (
        snapshot.key?("scheduled_request") ?
          snapshot["scheduled_request"].to_d != NamedPayrollLoanInput.scheduled_request(self, transaction_pay_date(pay_period, date)).to_d :
          payment_amount.nil?
      )
      if snapshot["default"] && (snapshot["payment_amount"].to_s != payment_amount.to_s || snapshot["first_deduction_date"].to_s != first_deduction_date.to_s || default_request_changed)
        raise ArgumentError, "#{name}: repayment schedule changed. Unapprove and recalculate this payroll before committing"
      end
      if LoanSchedules.applies?(self)
        validate_schedule_line_payment!(schedule_line, payroll_item, amount)
        unless active? && repayment_schedule_active_on?(transaction_pay_date(pay_period, date))
          raise ArgumentError, "#{name}: loan balance or schedule changed. Unapprove and recalculate this payroll before committing"
        end
      elsif !(active? && repayment_schedule_active_on?(transaction_pay_date(pay_period, date)) && scheduled_payment_for(pay_date: transaction_pay_date(pay_period, date), requested_amount: amount) == amount)
        raise ArgumentError, "#{name}: loan balance or schedule changed. Unapprove and recalculate this payroll before committing"
      end
    end
    raise ArgumentError, "Loan is not active" unless active?

    owed_before = payroll_item && (LoanSchedules.applies?(self) || schedule_entries.exists?) ? LoanSchedules::Ledger.owed(self) : nil
    actual_payment = balance_tracked? ? [ amount, current_balance ].min : amount
    balance_before = balance_tracked? ? current_balance : nil
    transaction_date = date || PayrollBusinessClock.today

    transaction = loan_transactions.create!(
      pay_period: pay_period,
      payroll_item: payroll_item,
      transaction_type: "payment",
      amount: actual_payment,
      balance_before: balance_before,
      balance_after: balance_tracked? ? balance_before - actual_payment : nil,
      transaction_date: transaction_date,
      notes: notes,
      source: payroll_item.present? ? "payroll" : "manual",
      recorded_by: recorded_by
    )

    if balance_tracked?
      new_balance = (balance_before - actual_payment).round(2)
      attrs = { current_balance: new_balance }
      attrs[:status] = "paid_off" if new_balance.zero?
      attrs[:paid_off_date] = transaction_date if new_balance.zero?
      update!(attrs)
    end
    record_payroll_schedule_payment!(transaction, owed_before, pay_period, payroll_item) if owed_before

    actual_payment
  end

  # §5.5 step 4: the paycheck row matches the line commit step 1 checked.
  def validate_schedule_line_payment!(line, payroll_item, amount)
    raise ArgumentError, "#{name}: scheduled loan line is missing. Unapprove and recalculate this payroll before committing" unless line
    unless line.employee_loan_id == id && line.payroll_item_id == payroll_item.id && line.taken.to_d == amount.to_d &&
        amount.to_d <= line.target.to_d
      raise ArgumentError, "#{name}: repayment schedule changed. Unapprove and recalculate this payroll before committing"
    end
  end

  # A payroll payment on a scheduled loan pays the carried and scheduled
  # amounts (§3.3). On a balance-tracked loan that is no longer scheduled but
  # still carries an amount (a void after it moved to every payday, R2-S2),
  # the payment applies max(0, owed − new balance), so owed ≤ balance holds.
  def record_payroll_schedule_payment!(transaction, owed_before, pay_period, payroll_item)
    amount = if LoanSchedules.applies?(self)
      transaction.amount
    elsif balance_tracked?
      [ owed_before - current_balance.to_d, 0.to_d ].max
    else
      0.to_d
    end
    return unless amount.positive?

    LoanSchedules::Ledger.append!(self, entry_type: "payment", amount: amount.round(2), loan_transaction: transaction,
      pay_period: pay_period, payroll_item: payroll_item)
  end

  # §6.4: a manual payment on a loan with a carried amount. Checked, it pays
  # min(actual payment, owed) of the carry and needs the switch on. Unchecked,
  # a balance-tracked loan still applies max(0, owed − new balance).
  #
  # Runs inside record_payment!'s lock chain (locked: what
  # LoanSchedules.with_schedule_locks yielded) and the loan lock, so the
  # ledger read here is the one the payment is applied against.
  def record_manual_payment_with_carry!(amount:, date:, notes:, recorded_by:, apply_to_carried:, locked:)
    apply = apply_to_carried.nil? ? ModuleSwitch.on?(company, LoanSchedules::SCHEDULE_KEY) : apply_to_carried
    owed = LoanSchedules::Ledger.owed(self)
    # A payment applied to a carry needs the switch; one on a loan with
    # nothing carried, or not applied, never does.
    apply &&= owed.positive?
    raise ModuleSwitch::Off, LoanSchedules::OFF_MESSAGE if apply && !locked.fetch(:activation)
    raise ArgumentError, "Loan is not active" unless active?

    actual_payment = balance_tracked? ? [ amount, current_balance ].min : amount
    balance_before = balance_tracked? ? current_balance : nil
    transaction_date = date || PayrollBusinessClock.today
    transaction = loan_transactions.create!(
      transaction_type: "payment", amount: actual_payment, balance_before: balance_before,
      balance_after: balance_tracked? ? balance_before - actual_payment : nil, transaction_date: transaction_date,
      notes: notes, source: "manual", recorded_by: recorded_by
    )
    if balance_tracked?
      new_balance = (balance_before - actual_payment).round(2)
      attrs = { current_balance: new_balance }
      attrs[:status] = "paid_off" if new_balance.zero?
      attrs[:paid_off_date] = transaction_date if new_balance.zero?
      update!(attrs)
    end
    applied = apply ? [ actual_payment, owed ].min : 0.to_d
    applied = [ applied, owed - current_balance.to_d ].max if balance_tracked?
    if applied.positive?
      LoanSchedules::Ledger.append!(self, entry_type: "payment", amount: applied.round(2), loan_transaction: transaction)
    end
    actual_payment
  end

  def carry_locks_needed?
    persisted? && !@holding_carry_locks && schedule_entries.exists?
  end

  # Org -> Company -> activation (when on) -> loan, as §6.2 orders them, so a
  # write that clears a carry serializes with ModuleSwitch.turn_off!.
  def with_carry_locks
    LoanSchedules.with_schedule_locks(company) do
      @holding_carry_locks = true
      yield
    ensure
      @holding_carry_locks = false
    end
  end

  # Keep schedule edits behind the loan payment until its transaction finishes.
  # Loan controller edits take the same loan -> schedule lock order.
  def lock_repayment_configuration!
    assignments = employee_payroll_fields.order(:id).lock.to_a
    PayrollFieldDefinition.where(id: assignments.map(&:payroll_field_definition_id)).order(:id).lock.load
    if deduction_type_id.present?
      employee.employee_deductions.where(deduction_type_id: deduction_type_id).order(:id).lock.load
    end
  end


  def training_replay_balance_before(pay_date)
    return current_balance unless company&.training_replay?

    prior_practice_payments = PayrollItemDeduction
      .joins(payroll_item: :pay_period)
      .where(employee_loan_id: id)
      .where(pay_periods: { company_id: company_id, test_workspace_role: "practice", status: %w[calculated approved] })
      .where("pay_periods.pay_date < ?", pay_date)
      .sum(:amount)

    [ current_balance.to_d - prior_practice_payments.to_d, 0.to_d ].max
  end

  def repayment_scope_is_valid
    errors.add(:company, "must match the employee's client") if employee && company_id != employee.company_id
    if deduction_type && (deduction_type.company_id != company_id || !deduction_type.loan? || !deduction_type.post_tax?)
      errors.add(:deduction_type, "must be a post-tax loan deduction for this client")
    end
    if deduction_type_id && self.class.where(employee_id: employee_id, deduction_type_id: deduction_type_id).where.not(id: id).exists?
      errors.add(:deduction_type, "already has a loan balance; use a separate repayment schedule")
    end
    if first_deduction_date && balance_as_of && first_deduction_date < balance_as_of
      errors.add(:first_deduction_date, "must be on or after the verified balance date")
    end
  end

  def tracking_mode_is_immutable
    return unless will_save_change_to_tracking_mode?

    errors.add(:tracking_mode, "cannot be changed after the deduction is created")
  end

  # While an amount is carried (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §3.5,
  # R2-B2, R3-S5): the first deduction date and balance date can't move later
  # (blank to a date counts as later), and the loan can't leave its schedule.
  def carried_amount_is_kept
    later = %i[first_deduction_date balance_as_of].select do |field|
      next false unless will_save_change_to_attribute?(field)

      before, after = attribute_in_database(field), public_send(field)
      after.present? && (before.blank? || after > before)
    end
    leaving = will_save_change_to_deduction_schedule? && deduction_schedule_in_database == LoanSchedules::SECOND_PAYDAY_OF_MONTH
    return if later.empty? && !leaving
    return unless schedule_entries.exists?

    owed = LoanSchedules::Ledger.owed(self)
    return unless owed.positive?

    if leaving
      errors.add(:base, LoanSchedules.carried_message(self, owed, "switching it to every payday"))
    else
      errors.add(:base, LoanSchedules.carried_message(self, owed, "moving the #{later.first == :first_deduction_date ? 'first deduction date' : 'balance date'} later"))
    end
  end

  def tracking_shape_is_valid
    if recurring_no_balance?
      balance_fields = [ original_amount, opening_balance, current_balance, balance_as_of, balance_source ]
      errors.add(:base, "A recurring deduction without a balance cannot store loan balance values") if balance_fields.any?(&:present?)
      errors.add(:principal_amount_known, "must be false when no balance is tracked") if principal_amount_known?
      errors.add(:payment_amount, "is required for a recurring deduction") unless payment_amount&.positive?
      errors.add(:first_deduction_date, "is required for a recurring deduction") if first_deduction_date.blank?
    elsif balance_tracked?
      errors.add(:status, "cannot be stopped; suspend it or mark it paid off") if stopped?
    end
  end

  def status_shape_is_valid
    if stopped?
      errors.add(:stopped_at, "is required") if stopped_at.blank?
    elsif stopped_at.present? || stopped_by.present?
      errors.add(:base, "Stop evidence is only valid for a stopped deduction")
    end

    errors.add(:status, "paid off is only valid for a balance-tracked loan") if paid_off? && !balance_tracked?
  end

  def transaction_pay_date(pay_period, date)
    pay_period&.pay_date || date || PayrollBusinessClock.today
  end

  def initialize_balance_provenance
    if recurring_no_balance?
      self.original_amount = nil
      self.opening_balance = nil
      self.current_balance = nil
      self.balance_as_of = nil
      self.balance_source = nil
      self.principal_amount_known = false
      return
    end

    self.opening_balance ||= original_amount
    self.balance_as_of ||= start_date || PayrollBusinessClock.today
    self.balance_source ||= "new_loan"
  end

  def append_note(note)
    return notes if note.blank?
    return note if notes.blank?

    [ notes, note ].join("\n")
  end
end
