# frozen_string_literal: true

class RemittanceEvidenceReader
  UNVERIFIED_WAGE = { state: "unverified", date: nil, basis: nil }.freeze
  UNVERIFIED_PAYMENT = { state: "unverified", date: nil, settlement_id: nil }.freeze

  def initialize(company:)
    @company = company
  end

  def wage_delivery(pay_period_ids)
    items = PayrollItem.where(company: @company, pay_period_id: pay_period_ids)
      .financially_reportable.where("net_pay > 0")
      .includes(:pay_period, :company, direct_deposit_payment_confirmation: :user)
      .group_by(&:pay_period_id)
    pay_period_ids.index_with do |id|
      payments = items.fetch(id, [])
      confirmations = payments.map(&:direct_deposit_payment_confirmation)
      if confirmations.any? && confirmations.all? { |confirmation| confirmation&.historical_evidence_valid? }
        { state: "verified", date: confirmations.map(&:settled_on).max, basis: "direct_deposit_confirmations" }
      else
        UNVERIFIED_WAGE
      end
    end
  end

  def remittance_dates(allocation_ids)
    allocation_ids.index_with { UNVERIFIED_PAYMENT }
  end
end
