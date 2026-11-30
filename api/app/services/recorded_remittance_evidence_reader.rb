# frozen_string_literal: true

# C2. Reads the ledger evidence after the recording switch is turned off too.
class RecordedRemittanceEvidenceReader
  UNVERIFIED_WAGE = { state: "unverified", date: nil, basis: nil }.freeze
  UNVERIFIED_REMITTANCE = { state: "unverified", date: nil, settlement_id: nil }.freeze

  def initialize(company:)
    @company = company
  end

  def wage_delivery(pay_period_ids)
    ids = pay_period_ids.map(&:to_i).uniq
    attestations = WageDeliveryAttestation.current.where(company_id: @company.id, pay_period_id: ids).index_by(&:pay_period_id)
    unresolved = ids - attestations.keys
    fallback = if defined?(RemittanceEvidenceReader)
      RemittanceEvidenceReader.new(company: @company).wage_delivery(unresolved)
    else
      {}
    end
    ids.index_with do |id|
      attestation = attestations[id]
      if attestation
        { state: "attested", date: attestation.delivered_on, basis: attestation.basis }
      else
        fallback.fetch(id, UNVERIFIED_WAGE)
      end
    end
  end

  def remittance_dates(allocation_ids)
    ids = allocation_ids.map(&:to_i).uniq
    allocations = PayrollLiabilityCheckAllocation.where(company_id: @company.id, id: ids).index_by(&:id)
    applications = RemittanceSettlementApplication.active.where(company_id: @company.id,
      non_employee_check_id: allocations.values.map(&:non_employee_check_id))
      .joins(:settlement).merge(RemittanceSettlement.current.where(company_id: @company.id))
      .includes(:settlement).group_by(&:non_employee_check_id)

    ids.index_with do |id|
      matches = applications.fetch(allocations[id]&.non_employee_check_id, [])
      next UNVERIFIED_REMITTANCE unless matches.one?

      settlement = matches.first.settlement
      state = case settlement.evidence_kind
      when "independently_verified"
        settlement.verified_by_id == settlement.recorded_by_id ? "attested" : "verified"
      when "electronic_confirmation"
        "attested" if settlement.date_attested_by_id
      end
      state ? { state:, date: settlement.settled_on, settlement_id: settlement.id } :
        UNVERIFIED_REMITTANCE.merge(settlement_id: settlement.id)
    end
  end
end
