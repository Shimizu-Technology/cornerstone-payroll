# frozen_string_literal: true

require "rails_helper"

RSpec.describe HoursSources::Configuration do
  # Captured from b36e8e348's CompanyFeatures matrix. The legacy operating
  # profile classified staff-only Spike differently from the portal default.
  legacy_formats = {
    [] => [ [ nil, nil ] ],
    %w[spike_email] => [ [ nil, "spike_email" ] ],
    %w[mosa_revel] => [ [ "mosa_revel", "mosa_revel" ] ],
    %w[cornerstone_workbook] => [ [ "cornerstone_workbook", "cornerstone_workbook" ] ],
    %w[mosa_revel spike_email] => [ [ "mosa_revel", "mosa_revel" ] ],
    %w[cornerstone_workbook spike_email] => [ [ "cornerstone_workbook", "cornerstone_workbook" ] ],
    %w[mosa_revel cornerstone_workbook] => %w[mosa_revel cornerstone_workbook].map { |key| [ key, key ] },
    %w[mosa_revel cornerstone_workbook spike_email] => %w[mosa_revel cornerstone_workbook].map { |key| [ key, key ] }
  }

  legacy_formats.each do |formats, portal_choices|
    portal_choices.each do |portal, legacy_adapter|
      [ nil, "inactive", "aire_services", "custom", "cornerstone_tax" ].each do |connection|
        it "keeps main's import eligibility for #{formats.inspect}, portal #{portal.inspect}, connection #{connection.inspect}" do
          company = create(:company, payroll_intake_source_types: formats, payroll_intake_primary_portal_source: portal)
          if connection
            create(:time_tracking_source, company: company,
              source_type: connection == "inactive" ? "aire_services" : connection, active: connection != "inactive")
          end

          legacy_primary = connection == "aire_services" ? "connected_app" : portal || "manual"
          connected = { "aire_services" => "connected_app", "custom" => "custom_time_tracking",
            "cornerstone_tax" => "cornerstone_tax_time_tracking" }[connection]
          main_staff_sources = %w[manual timecard_ocr] + formats + [ connected ].compact
          payload = described_class.new(company).payload

          expect(payload[:primary][:key]).to eq(legacy_primary)
          expect(payload[:secondary].pluck(:key)).to match_array(main_staff_sources - [ legacy_primary ])
          expect(payload[:portal_format]&.fetch(:key)).to eq(portal)
          feature_source = connection == "aire_services" ? "connected_app" : legacy_adapter ? "intake_adapter" : "manual"
          expect(CompanyFeatures.for(company)).to have_attributes(
            hours_source: feature_source, intake_adapter: connection == "aire_services" ? nil : legacy_adapter)
          expect(company.payroll_intake_descriptors.map(&:key)).to match_array(formats)
        end
      end
    end
  end

  %w[manual salaried_only connected_app mosa_revel cornerstone_workbook spike_email].each do |source|
    it "honors the saved operating profile for #{source} with the mixed-company imports still available" do
      company = create(:company, payroll_intake_source_types: %w[mosa_revel cornerstone_workbook spike_email],
        payroll_intake_primary_portal_source: "mosa_revel")
      create(:time_tracking_source, company: company, source_type: "aire_services")
      adapter = Company::PAYROLL_INTAKE_SOURCE_TYPES.include?(source)
      ClientOperatingProfile.create!(company: company, version: 1, effective_on: PayrollBusinessClock.today,
        offering: "payroll_service", hours_source: adapter ? "intake_adapter" : source, intake_adapter: adapter ? source : nil,
        reason: "Synthetic operating decision")

      payload = described_class.new(company).payload
      expect(payload[:primary][:key]).to eq(source)
      expect(payload[:portal_format][:key]).to eq("mosa_revel")
      expect(payload[:secondary].pluck(:key)).to match_array(
        %w[mosa_revel cornerstone_workbook spike_email connected_app manual timecard_ocr] - [ source ])
    end
  end
end
