# frozen_string_literal: true

module TaxWorkHours
  # Where a scheduled or manual refresh should stop once Payroll's own time
  # has taken over (p2.07): the day before the last switch date, when there
  # is a company-wide one. Only narrows the request; Importer#replace! still
  # re-checks switch dates under the organization lock before it saves.
  module LegacyRange
    def self.end_for(organization, range_end:, settings: nil)
      authority = ClientProfitability::TimeAuthority.for_organization(organization, settings: settings || ClientProfitabilitySetting.find_by(organization_id: organization.id))
      through = authority&.active? ? authority.legacy_through : nil
      through ? [ range_end, through ].min : range_end
    end
  end
end
