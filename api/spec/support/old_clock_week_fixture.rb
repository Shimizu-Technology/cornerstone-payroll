# frozen_string_literal: true

# A clock change partway through a workweek (p4.12), on top of
# NativeTimePayFixture: the old clock's committed payroll for the days before
# the change, and the ownership fence that hands the clock to Payroll. The
# including spec defines company, admin and setup. Workers, rates and hours
# are made up.
module OldClockWeekFixture
  JAN_16 = Date.new(2027, 1, 16) # A Saturday; workweeks start Sunday.

  def verified_2027_taxes!
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).and_call_original
    allow(AnnualTaxConfig).to receive(:supported_withholding_year?).with(2027).and_return(true)
    return if AnnualTaxConfig.for_year(2027)&.verified?

    source_pdf = "%PDF-1.7\nSynthetic IRS Pub 15-T\n"
    manifest = JSON.parse(Rails.root.join("spec/fixtures/worksheet_1a/projected_2027.json").read).merge(
      "source" => { "status" => "final", "tax_year" => 2027, "revision" => "Synthetic 2027 final",
        "url" => Worksheet1a.archived_url(2027), "sha256" => Digest::SHA256.hexdigest(source_pdf), "pages" => [ 10, 12 ] }
    )
    importer = Worksheet1aImport.new(manifest.to_json, source_pdf: source_pdf)
    config = importer.apply!(approved_manifest_sha256: importer.dry_run.fetch(:manifest_sha256), imported_by: admin.id)
    config.verify!(actor: create(:user, role: "admin", organization: organization, company: company),
      source_note: "Synthetic 2027 test sign-off", reviewed_digest: config.review_digest)
  end

  # A real company (a demo can't have an old clock) that opted in to Payroll's.
  def old_clock_company!
    create(:company, organization: organization, name: "Harbor Finch Aviation", payroll_environment: "live", demo: false,
      subdomain_slug: "old-clock-#{SecureRandom.hex(3)}", auto_create_fit_check: false)
  end

  # Phone clock and cutoff switches on, Sunday workweek, and one review group
  # the admin reviews. admin needs a clerk_id.
  def old_clock_setup!
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: NativeTimePayFixture::GUAM,
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek")
      activation = ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: admin, expected_id: nil,
        checks: ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" },
        session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
      ModuleSwitch.turn_on!(company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: admin, expected_id: nil)
      group = TimekeepingReviewGroup.create!(company: company, name: "Crew", code: "CREW", status: "active", created_by_user: admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: admin,
        assigned_by_user: admin, assigned_at: Time.current, status: "active")
      { activation: activation, group: group }
    end
  end

  # Payroll owns the clock from effective_on.
  def clock_changes_on!(effective_on)
    TenantScope.with_company(company.id) do
      TimekeepingPeriodOwnershipFence.create!(company: company, state: "native_active", native_effective_on: effective_on,
        activation_generation: 1, external_fenced_at: Time.current, external_fence_checksum: "a" * 64,
        external_in_flight_accounted_at: Time.current, native_in_flight_accounted_at: Time.current,
        activated_at: Time.current, updated_by_user: admin)
    end
  end

  def old_clock_source
    @old_clock_source ||= TenantScope.with_company(company.id) do
      TimeTrackingSource.new(company: company, source_type: "aire_services", name: "Old clock", base_url: "https://old-clock.example.test",
        shared_secret: "not-a-real-secret", connection_uuid: SecureRandom.uuid, active: false).tap { |source| source.save!(validate: false) }
    end
  end

  def old_clock_user(employee) = "old-#{employee.id}"

  # The old clock's payroll for start_date..end_date, with its final batch
  # applied. workers: { employee => [ [date, hours, rate?, label?], ... ] };
  # a worker's whole paycheck is those lines, overtime included in the hours.
  # holds: [ [employee or nil, date, hours, reason], ... ] the batch kept back.
  def old_clock_payroll!(workers, start_date: Date.new(2027, 1, 1), end_date: Date.new(2027, 1, 15), status: "committed", holds: [])
    TenantScope.with_company(company.id) do
      period = create(:pay_period, company: company, start_date: start_date, end_date: end_date, pay_date: end_date + 14,
        status: "draft")
      lines = workers.to_h do |employee, days|
        [ employee, days.map { |date, hours, rate, label| old_clock_line(employee, date, hours, rate, label) } ]
      end
      payload = {
        "purpose" => "regular",
        "employees" => lines.map { |employee, rows| { "source_user_id" => old_clock_user(employee), "adjustments" => rows.map { |row| row.except("rate", "label") } } },
        "exclusions" => holds.map do |employee, date, hours, reason|
          { "source_user_id" => employee ? old_clock_user(employee) : "old-stranger", "source_time_entry_id" => "held-#{date}",
            "original_work_date" => date.iso8601, "held_total_hours" => hours.to_s, "reason" => reason }
        end
      }
      import = old_clock_import!(period, payload, start_date: start_date, end_date: end_date)
      lines.each { |employee, rows| old_clock_paycheck!(period, import, employee, rows) }
      period.update_columns(status: status, committed_at: (Time.current if status == "committed"))
      period
    end
  end

  def old_clock_line(employee, date, hours, rate, label)
    entry = "entry-#{employee.id}-#{date}-#{label}".parameterize
    { "source_time_entry_id" => entry, "line_key" => "#{entry}:regular", "original_work_date" => date.iso8601,
      "total_hours" => hours.to_s, "rate" => rate, "label" => label }
  end

  def old_clock_import!(period, payload, start_date: period.start_date, end_date: period.end_date)
    batch = SecureRandom.uuid
    TimeTrackingImport.create!(pay_period: period, time_tracking_source: old_clock_source, status: "applied",
      start_date: start_date, end_date: end_date, fetch_start_date: start_date - 6, fetch_end_date: end_date,
      source_payload_hash: Digest::SHA256.hexdigest(batch), external_batch_id: batch,
      external_batch_checksum: Digest::SHA256.hexdigest("checksum-#{batch}"), contract_version: "2026-09",
      source_cutoff_at: Time.current, raw_payload: payload)
  end

  def old_clock_paycheck!(period, import, employee, rows)
    TimeTrackingEmployeeMapping.find_or_create_by!(company_id: company.id, time_tracking_source: old_clock_source,
      source_user_id: old_clock_user(employee)) { |mapping| mapping.employee = employee }
    total = rows.sum { |row| row["total_hours"].to_d }
    item = PayrollItem.find_by(pay_period: period, employee: employee)
    if item
      # A second batch on the same payroll, after it was committed.
      item.update_columns(hours_worked: item.hours_worked.to_d + total)
    else
      item = period.payroll_items.create!(company: company, employee: employee, employment_type: "hourly", pay_rate: employee.pay_rate,
        hours_worked: total, payment_delivery_method: "paper_check")
      item.calculate!
    end
    rows.each do |row|
      rate = row["rate"] && EmployeeWageRate.find_by(employee_id: employee.id, label: row["label"])
      snapshot = row["rate"] ? { "rate" => row["rate"].to_s, "label" => row["label"], "employee_wage_rate_id" => rate&.id } : {}
      TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: old_clock_source, time_tracking_import: import,
        pay_period: period, payroll_item: item, employee: employee, source_user_id: old_clock_user(employee),
        source_time_entry_id: row["source_time_entry_id"], line_key: row["line_key"], source_kind: "current",
        original_work_date: Date.iso8601(row["original_work_date"]), earning_snapshot: snapshot,
        total_hours: row["total_hours"].to_d, regular_hours: row["total_hours"].to_d, overtime_hours: 0)
    end
    item
  end
end
