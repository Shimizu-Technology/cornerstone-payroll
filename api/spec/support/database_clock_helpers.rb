# frozen_string_literal: true

module DatabaseClockHelpers
  def database_guam_today
    # The reconciliation insert guard uses PostgreSQL's Guam date, including when RSpec shifts Ruby's clock.
    @database_guam_today ||= ApplicationRecord.connection.select_value("SELECT (clock_timestamp() AT TIME ZONE 'Pacific/Guam')::date")
  end
end

RSpec.configure { |config| config.include DatabaseClockHelpers }
