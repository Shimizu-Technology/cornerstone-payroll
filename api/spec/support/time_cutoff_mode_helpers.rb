# frozen_string_literal: true

# Sets a company's time cutoff mode (W-D) as a fixture, without the admin
# endpoint's checks.
module TimeCutoffModeHelpers
  def set_time_cutoff_mode!(company, mode)
    TenantScope.with_company(company.id) do
      row = TimekeepingPolicySetting.find_by(company_id: company.id)
      next TimekeepingPolicySetting.create!(company: company, time_cutoff_mode: mode) unless row

      row.update!(time_cutoff_mode: mode, version: row.version + 1)
      row
    end
  end
end

RSpec.configure { |config| config.include TimeCutoffModeHelpers }
