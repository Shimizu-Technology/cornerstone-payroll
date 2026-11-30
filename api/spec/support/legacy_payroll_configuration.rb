# frozen_string_literal: true

module LegacyPayrollConfiguration
  # Model fixtures for configurations already persisted before the M3.5a guard.
  def persist_legacy_configuration(model, **attributes)
    model.new(attributes).tap { |record| record.save!(validate: false) }
  end
end

RSpec.configure { |config| config.include LegacyPayrollConfiguration }
