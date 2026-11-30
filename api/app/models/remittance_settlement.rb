# frozen_string_literal: true

class RemittanceSettlement < ApplicationRecord
  SWITCH_KEY = "payroll.remittance_recording"
  PAYERS = %w[cornerstone client other].freeze
  METHODS = %w[check client_paper_check ach eftps wire card cash other].freeze
  ELECTRONIC_METHODS = %w[ach eftps wire card].freeze
  EVIDENCE_KINDS = %w[electronic_confirmation reference_only independently_verified].freeze

  belongs_to :company
  belongs_to :module_switch, class_name: "CompanyModuleSwitch", optional: true
  belongs_to :instrument_check, class_name: "NonEmployeeCheck", optional: true
  belongs_to :recorded_by, class_name: "User"
  belongs_to :verified_by, class_name: "User", optional: true
  belongs_to :date_attested_by, class_name: "User", optional: true
  belongs_to :superseded_by, class_name: "RemittanceSettlement", optional: true
  has_many :applications, class_name: "RemittanceSettlementApplication", foreign_key: :settlement_id,
    inverse_of: :settlement, dependent: :restrict_with_exception

  scope :current, -> { where(superseded_by_id: nil, returned_at: nil, withdrawn_at: nil) }
  scope :unapplied, -> {
    where(<<~SQL.squish)
      remittance_settlements.amount > (
        SELECT COALESCE(SUM(application.amount), 0)
        FROM remittance_settlement_applications application
        WHERE application.settlement_id = remittance_settlements.id
          AND application.company_id = remittance_settlements.company_id AND application.state = 'active'
      )
    SQL
  }

  validates :authority, :payer_name, :settled_on, :reference, :intended_allocation, :idempotency_key, presence: true
  validates :module_switch, presence: true, unless: :returned_at?
  validates :payer, inclusion: { in: PAYERS }
  validates :method, inclusion: { in: METHODS }
  validates :evidence_kind, inclusion: { in: EVIDENCE_KINDS }
  validates :amount, numericality: { greater_than: 0 }
  validates :verification_source, :verified_on, :verified_by, presence: true, if: -> { evidence_kind == "independently_verified" }
  validate :preserve_evidence, on: :update
  before_destroy { throw :abort }

  def self.unresolved_for(pay_period, category: nil, authority: nil)
    line = { pay_period_id: pay_period.id }
    line[:category] = category if category
    scope = current.unapplied.where(company_id: pay_period.company_id)
      .where("intended_allocation @> ?::jsonb", [ line ].to_json)
    authority ? scope.where(authority:) : scope
  end

  def self.naming_payments(payment_ids)
    where(instrument_check_id: payment_ids).or(where(issued_reservation_id: payment_ids))
  end

  def self.unresolved_for_period(pay_period, category: nil, authority: nil)
    payments = PayrollLiabilityCheckAllocation.joins(payroll_liability_entry: :payroll_liability_posting)
      .where(company_id: pay_period.company_id, payroll_liability_postings: { pay_period_id: pay_period.id })
    payments = payments.where(payroll_liability_entries: { category: }) if category
    payments = payments.where(payroll_liability_entries: { authority: }) if authority

    checks = NonEmployeeCheck.where(company_id: pay_period.company_id)
    named = checks.where(id: payments.select(:non_employee_check_id))
    direct = checks.where(pay_period_id: pay_period.id)
    if category.nil?
      named = named.or(direct)
    elsif category == RemittanceSettlements::FitCheckStatus::FIT_CATEGORY
      named = named.or(direct.where(auto_generated_type: "fit_deposit"))
    end
    unresolved_for(pay_period, category:, authority:).or(
      current.unapplied.where(company_id: pay_period.company_id).naming_payments(named.select(:id))
    )
  end

  def unapplied_amount
    return 0.to_d if returned_at || withdrawn_at || superseded_by_id

    amount - applications.active.sum(:amount)
  end

  private

  def preserve_evidence
    return if changes_to_save.keys.without("updated_at") == [ "superseded_by_id" ] &&
      superseded_by_id_in_database.nil? && superseded_by_id.present?

    errors.add(:base, "Settlement evidence can only be superseded")
  end
end
