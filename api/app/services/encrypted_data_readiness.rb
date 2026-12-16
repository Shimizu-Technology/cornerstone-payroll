# frozen_string_literal: true

class EncryptedDataReadiness
  class PlaintextValue < StandardError; end

  BATCH_SIZE = 100

  # Derives all concrete models declaring Active Record `encrypts` and their
  # encrypted attribute names so new encrypted models are covered automatically.
  def self.targets
    Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/models"))

    ApplicationRecord.descendants
      .reject(&:abstract_class?)
      .select { |model| model.name.present? && model.encrypted_attributes.present? }
      .reject { |model| inherited_encrypted_attributes?(model) }
      .sort_by(&:name)
      .each_with_object({}) do |model, map|
        map[model] = model.encrypted_attributes.to_a.sort
      end
  end

  # Payroll models are read under Payroll's system scope. Tax-isolated models
  # (#971) show no rows there, so they're read afterwards, never nested, under
  # the audited Tax system scope, which appends one tax_audit_logs entry and
  # writes nothing to Payroll's audit_logs.
  def self.verify!
    payroll_targets, tax_targets = targets.partition { |model, _| !tax_isolated?(model) }.map(&:to_h)
    TenantScope.as_system(reason: "Read persisted encryption readiness across companies") { verify_records!(payroll_targets) }
    if tax_targets.any?
      TenantScope.as_tax_system(reason: "Read persisted Tax encryption readiness across organizations",
        actor: name, action: "encrypted_data_readiness") do
        tax_targets.each { |model, attributes| verify_model!(model, attributes) }
      end
    end
    true
  end

  def self.tax_isolated?(model)
    RlsTables::RLS_TAX_PROTECTED_TABLES.include?(model.table_name)
  end
  private_class_method :tax_isolated?

  def self.verify_records!(payroll_targets)
    payroll_targets.each do |model, attributes|
      verify_model!(model, attributes)
    end

    plaintext_eins = ContractorEinEncryption.plaintext_ids.size
    if plaintext_eins.positive?
      raise PlaintextValue,
        "#{plaintext_eins} contractor EIN(s) are not encrypted; run bin/rails employees:encrypt_contractor_eins"
    end

    true
  end
  private_class_method :verify_records!

  def self.verify_model!(model, attributes)
    if model == EmployeeTaxIdHistory
      EmployeeTaxIdHistory.each_for_encryption_readiness(attributes, batch_size: BATCH_SIZE) do |record|
        attributes.each { |attribute| record.public_send(attribute) }
      end
      return
    end

    scope = model == UserSession ? model.active : model.unscoped
    scope.select(model.primary_key, *attributes).find_each(batch_size: BATCH_SIZE) do |record|
      attributes.each { |attribute| record.public_send(attribute) }
    end
  end
  private_class_method :verify_model!

  def self.inherited_encrypted_attributes?(model)
    parent = model.superclass
    parent.respond_to?(:encrypted_attributes) && model.encrypted_attributes == parent.encrypted_attributes
  end
  private_class_method :inherited_encrypted_attributes?
end
