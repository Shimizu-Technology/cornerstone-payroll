# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204001000_add_hours_source_provenance")

RSpec.describe HoursSources::Configuration do
  let(:cutover_date) { PayrollBusinessClock.today }

  def backfill
    ActiveRecord::Migration.suppress_messages do
      AddHoursSourceProvenance.new.backfill(on: cutover_date)
    end
  end

  it "matches SQL, Ruby, and main's resolution for every valid intake and connection configuration" do
    keys = Company::PAYROLL_INTAKE_SOURCE_TYPES
    configurations = (0..keys.length).flat_map { |count| keys.combination(count).to_a }.flat_map do |formats|
      portals = formats & %w[mosa_revel cornerstone_workbook]
      portals = [ nil ] if portals.empty?
      portals.product([ nil, "inactive", "aire_services", "custom", "cornerstone_tax" ]).map do |portal, connection|
        company = create(:company, payroll_intake_source_types: formats, payroll_intake_primary_portal_source: portal)
        company.update_columns(primary_hours_source: nil)
        if connection
          create(:time_tracking_source, company: company,
            source_type: connection == "inactive" ? "aire_services" : connection, active: connection != "inactive")
        end

        [ company, formats, portal, connection ]
      end
    end
    backfill

    configurations.each do |company, formats, portal, connection|
      main = CompanyFeatures.for(company, on: cutover_date)
      expected = main.intake_adapter || main.hours_source
      connected = { "aire_services" => "connected_app", "custom" => "custom_time_tracking",
        "cornerstone_tax" => "cornerstone_tax_time_tracking" }[connection]
      configuration = described_class.new(company.reload, on: cutover_date)
      expect(company.primary_hours_source).to eq(expected)
      expect(company.legacy_run_hours_source).to eq(configuration.legacy_primary)
      expect(configuration.payload[:secondary].pluck(:key)).to match_array(
        (%w[manual timecard_ocr] + formats + [ connected ].compact) - [ expected ]
      )
      expect(configuration.payload[:portal_format]&.fetch(:key)).to eq(portal)
    end
  end

  it "matches main's saved profiles and the Ruby fallback for unavailable sources" do
    cases = %w[manual salaried_only connected_app mosa_revel cornerstone_workbook spike_email].product([ true, false ])
    companies = cases.map do |source, enabled|
      formats = enabled ? Company::PAYROLL_INTAKE_SOURCE_TYPES : [ "spike_email" ]
      company = create(:company, payroll_intake_source_types: formats,
        payroll_intake_primary_portal_source: ("mosa_revel" if enabled))
      company.update_columns(primary_hours_source: nil)
      create(:time_tracking_source, company: company, source_type: "aire_services") if enabled
      adapter = Company::PAYROLL_INTAKE_SOURCE_TYPES.include?(source)
      company.client_operating_profiles.create!(version: 1, effective_on: cutover_date,
        offering: "payroll_service", hours_source: adapter ? "intake_adapter" : source,
        intake_adapter: (source if adapter), reason: "Synthetic operating decision")
      company
    end
    backfill

    companies.each do |company|
      configuration = described_class.new(company.reload, on: cutover_date)
      main = CompanyFeatures.for(company, on: cutover_date)
      expected = main.intake_adapter || main.hours_source
      expect(company.primary_hours_source).to eq(configuration.legacy_primary)
      expect(configuration.primary).to eq(expected) if configuration.available_primary_keys.include?(expected)
    end
  end

  it "pins open runs from their worked hours without rewriting hours, gross or committed runs" do
    company = create(:company, payroll_intake_source_types: %w[mosa_revel spike_email])
    company.update_columns(primary_hours_source: nil)
    committed = create(:pay_period, :committed, company: company)
    empty = create(:pay_period, company: company)
    draft = create(:pay_period, company: company)
    [ draft, empty ].each { |period| period.update_columns(primary_hours_source: nil) }
    employee = create(:employee, company: company)
    records = [
      create(:payroll_item, pay_period: committed, company: company, employee: employee,
        hours_worked: 16, overtime_hours: 1, gross_pay: 270, import_source: "mosa_revel"),
      create(:payroll_item, pay_period: draft, company: company, employee: employee,
        hours_worked: 18, overtime_hours: 2, gross_pay: 315, import_source: "spike_email")
    ]
    before = [ committed, *records ].map(&:attributes)
    draft_before = draft.attributes.except("primary_hours_source")
    backfill

    expect(company.reload.primary_hours_source).to eq("mosa_revel")
    expect(draft.reload.primary_hours_source).to eq("spike_email")
    expect(empty.reload.primary_hours_source).to eq("mosa_revel")
    expect([ committed, *records ].map { |record| record.reload.attributes }).to eq(before)
    expect(draft.attributes.except("primary_hours_source")).to eq(draft_before)
    company.update!(primary_hours_source: "manual")
    backfill
    expect(company.reload.primary_hours_source).to eq("manual")
    expect(draft.reload.primary_hours_source).to eq("spike_email")
    expect(empty.reload.primary_hours_source).to eq("mosa_revel")
  end
end
