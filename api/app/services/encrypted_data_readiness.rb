# frozen_string_literal: true

class EncryptedDataReadiness
  class PlaintextValue < StandardError; end

  TARGETS = {
    Employee => %i[ssn_encrypted bank_routing_number_encrypted bank_account_number_encrypted contractor_ein],
    TimeTrackingSource => %i[shared_secret],
    EmployeeChangeRequest => %i[sensitive_payload_encrypted],
    HistoricalWorker => %i[private_snapshot],
    TimeTrackingDelegation => %i[token],
    W2cCorrectionItem => %i[before_ssn after_ssn]
  }.freeze

  def self.verify!
    TenantScope.as_system(reason: "Read persisted encryption readiness across companies") { verify_records! }
  end

  def self.verify_records!
    TARGETS.each do |model, attributes|
      model.unscoped.select(model.primary_key, *attributes).find_each(batch_size: 100) do |record|
        attributes.each { |attribute| record.public_send(attribute) }
      end
    end

    UserSession.active.select(UserSession.primary_key, :workos_access_token).find_each(batch_size: 100) do |session|
      session.workos_access_token
    end

    plaintext_eins = ContractorEinEncryption.plaintext_ids.size
    if plaintext_eins.positive?
      raise PlaintextValue,
        "#{plaintext_eins} contractor EIN(s) are not encrypted; run bin/rails employees:encrypt_contractor_eins"
    end

    true
  end
  private_class_method :verify_records!
end
