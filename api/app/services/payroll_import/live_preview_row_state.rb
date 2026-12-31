# frozen_string_literal: true

module PayrollImport
  # A retained source package freezes each preview row when it is created. Owner
  # pay and existing paycheck rows can change afterwards (staff enter a person's
  # pay while reviewing), and apply! reads the live values. This refreshes only
  # those fields so a reopened review matches what apply! will check.
  #
  # It also flags Revel hours that would replace hours staff changed by hand
  # after an earlier import, so the review can show old -> new and ask first.
  #
  # Sources applied through PayrollIntake::ApplyService (the universal
  # workbook) refuse only a row another source or a person saved, so with
  # `source_type` the review asks by that rule instead.
  #
  # Pay can change after the files were opened too, when a raise in them is
  # approved: the rates and the job choice shown are the ones payroll has now.
  # A row without hours of its own shows the job the saved hours are on now.
  class LivePreviewRowState
    RATE_KEYS = %w[pay_rate wage_rate_options selected_wage_rate_id wage_rate_default_source
      wage_rate_default_pay_period_id wage_rate_needs_review].freeze

    # Saved rows with the rates of the rows on screen; nothing else changes.
    def self.with_shown_rates(saved, shown)
      shown = Array(shown).index_by { |row| row["source_row_id"] }
      Array(saved).map do |row|
        now = shown[row["source_row_id"]]
        next row unless now && now["employee_id"] == row["employee_id"]

        # As JSON, the way the saved row holds them.
        row.except(*RATE_KEYS).merge(now.slice(*RATE_KEYS).as_json)
      end
    end

    # The pay rates a review of these files shows, as one value. Apply asks for
    # it back, so nobody imports at a rate that changed after their review opened.
    def self.rates_shown(source_package, pay_period)
      employees = Employee.where(company_id: pay_period.company_id, id: source_package.rows.map(&:employee_id))
        .includes(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).order(:id)
      rates = employees.map do |employee|
        [ employee.id, employee.payroll_rate_on(pay_period.end_date).to_d.to_s,
          employee.wage_rates_on(pay_period.end_date).map { |rate| [ rate.id, rate.rate.to_d.to_s ] }.sort ]
      end
      Digest::SHA256.hexdigest(rates.to_json)[0, 32]
    end

    def initialize(pay_period, source_type: nil)
      @pay_period = pay_period
      @source_type = source_type
    end

    def refresh(rows)
      rows = Array(rows)
      employee_ids = rows.filter_map { |row| row["employee_id"] }
      return rows if employee_ids.empty?

      items = @pay_period.payroll_items.where(employee_id: employee_ids).index_by(&:employee_id)
      applied_hours = self.class.applied_hours_by_employee(@pay_period)
      rows = with_current_rates(rows, items) if @source_type.blank?
      rows.map { |row| refresh_row(row, items[row["employee_id"]], applied_hours) }
    end

    private

    def with_current_rates(rows, items)
      employees = Employee.where(company_id: @pay_period.company_id, id: rows.pluck("employee_id"))
        .includes(:employee_wage_rates, :employee_wage_rate_versions, :employee_compensation_changes).index_by(&:id)
      rows.map do |row|
        employee = employees[row["employee_id"]]
        saved_hours = items[row["employee_id"]] if row["workbook_only"]
        next row unless employee && row.key?("pay_rate") && (saved_hours || rates_changed?(row, employee))

        choice = WageRateChoice.new(employee: employee, pay_period: @pay_period).preview(paycheck: saved_hours)
        row.except(*RATE_KEYS).merge("pay_rate" => employee.payroll_rate_on(@pay_period.end_date).to_f).merge(choice.deep_stringify_keys)
      end
    end

    def rates_changed?(row, employee)
      return true if row["pay_rate"].to_d != employee.payroll_rate_on(@pay_period.end_date).to_d

      saved = Array(row["wage_rate_options"])
      # No job to choose when the files were opened; there may be one now.
      return WageRateChoice.new(employee: employee, pay_period: @pay_period).preview.present? if saved.empty?

      saved.to_h { |option| [ option["id"], option["rate"].to_d ] } != employee.wage_rates_on(@pay_period.end_date).to_h { |rate| [ rate.id, rate.rate ] }
    end

    # A source package's rows are applied by ApplyService, which asks only
    # before replacing a row another source or a person saved, or paid time
    # off staff entered.
    def overwrite_required?(item, row)
      return true if PayrollIntake::ClientPaidLeave.replaces_staff?(item, row["pto_hours"])
      return PayrollIntake::ApplyService.replaces_other_source?(item, @source_type) if @source_type.present?

      ImportService.overwrite_required?(item, source_period_pay: row["period_pay"])
    end

    def refresh_row(row, item, applied_hours)
      row = row.merge(
        "overwrite_required" => overwrite_required?(item, row),
        "hand_edited_hours" => self.class.hand_edited_hours(row, item, applied_hours: applied_hours)
      )
      return row unless row["period_pay_required"]

      source = positive_amount(row["period_pay"])
      manual = manual_period_pay(item)
      row.merge(
        "current_period_pay" => (source || manual)&.to_s("F"),
        "period_pay_source" => source ? "change_workbook" : (manual ? "payroll_worksheet" : nil),
        "period_pay_missing" => source.nil? && manual.nil?
      )
    end

    def positive_amount(value)
      amount = BigDecimal(value.to_s, exception: false)
      amount if amount&.positive?
    end

    def manual_period_pay(item)
      self.class.manual_period_pay(item)
    end

    # Saved hours that differ from what the last import left on the row, when
    # this import would replace them with different Revel hours.
    def self.hand_edited_hours(row, item, applied_hours: {})
      row = row.to_h.stringify_keys
      return if item.blank? || !item.tracks_reviewed_hours? || row["workbook_only"]

      imported = item.imported_hours_snapshot
      imported = applied_hours[item.employee_id] unless imported.is_a?(Hash)
      return unless imported.is_a?(Hash)

      saved = { "regular_hours" => item.hours_worked.to_d, "overtime_hours" => item.overtime_hours.to_d }
      incoming = { "regular_hours" => row["regular_hours"].to_d, "overtime_hours" => row["overtime_hours"].to_d }
      return unless incoming != saved && typed_hours?(item, saved, imported)

      {
        "employee_id" => item.employee_id,
        "employee_name" => row["employee_name"],
        "saved_regular_hours" => saved["regular_hours"].to_s("F"),
        "saved_overtime_hours" => saved["overtime_hours"].to_s("F"),
        "source_regular_hours" => incoming["regular_hours"].to_s("F"),
        "source_overtime_hours" => incoming["overtime_hours"].to_s("F")
      }
    end

    # The recorded hours are the file's alone, with the client's extra hours the
    # import added noted beside them. Those are the client's until staff type
    # over them. While they are still on the paycheck as applied, what counts is
    # the hours beneath them.
    def self.typed_hours?(item, saved, imported)
      client = item.custom_columns_data.to_h["client_change_evidence"].to_h
      client = {} unless client["kind"] == "extra_hours"
      return true if imported["client_hours"].to_h.any? { |field, hours| hours.to_d != client["delta_#{field}"].to_d }

      beneath = saved
      if client.key?("baseline_regular_hours")
        applied, beneath = %w[applied baseline].map do |stage|
          { "regular_hours" => client["#{stage}_regular_hours"].to_d,
            "overtime_hours" => client.fetch("#{stage}_overtime_hours", saved["overtime_hours"]).to_d }
        end
        return true if saved != applied
      end
      beneath.any? { |key, hours| hours != imported[key].to_d }
    end

    # Rows imported before the import recorded its hours fall back to the
    # Revel hours in the last applied import. A workbook-only row wrote no
    # hours, so any hours on it were entered by hand.
    def self.applied_hours_by_employee(pay_period)
      record = PayrollImportRecord.where(pay_period: pay_period, status: "applied").order(id: :desc).first
      left_out = record&.payroll_intake_session&.rows&.where&.not(disposition: "included")&.ids.to_a
      Array(record&.matched_data).each_with_object({}) do |source, hours|
        source = source.to_h.stringify_keys
        next if source["employee_id"].blank? || left_out.include?(source["source_row_id"].to_i)

        imported = source["workbook_only"] ? {} : source
        hours[source["employee_id"].to_i] = {
          "regular_hours" => imported["regular_hours"].to_d.to_s("F"),
          "overtime_hours" => imported["overtime_hours"].to_d.to_s("F")
        }
      end
    end

    # Pay entered by hand. Pay that an earlier workbook import wrote does not count.
    def self.manual_period_pay(item)
      return if item.blank? || item.salary_override.to_d <= 0

      evidence = item.custom_columns_data.to_h["period_pay_evidence"].to_h
      return if %w[mosa_change_workbook client_submission].include?(evidence["source_type"])

      item.salary_override.to_d
    end
  end
end
