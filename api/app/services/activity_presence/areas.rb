# frozen_string_literal: true

module ActivityPresence
  # Allowlist of privacy-safe application area identifiers.
  # Never accepts arbitrary URLs, query strings, SSNs, amounts, or form input.
  module Areas
    LABELS = {
      "dashboard" => "Dashboard",
      "client_portal_home" => "Client portal home",
      "client_inbox" => "Client inbox",
      "pay_runs" => "Pay periods",
      "pay_run_detail" => "Payroll run",
      "payroll_item_detail" => "Paycheck details",
      "employees" => "Employees",
      "employee_detail" => "Employee profile",
      "contact_details" => "Contact details",
      "departments" => "Departments",
      "checks_payments" => "Payments & check register",
      "reports" => "Reports",
      "client_profitability" => "Client profitability",
      "year_end" => "Year-end filing",
      "payroll_submissions" => "Pay period files",
      "client_messages" => "Messages",
      "client_documents" => "Documents",
      "change_requests" => "Change requests",
      "team_access" => "Team Access",
      "verifications" => "Verifications",
      "employee_loans" => "Employee loans",
      "payroll_fields" => "Payroll fields",
      "timecard_ocr" => "Timecard OCR",
      "transmittals" => "Transmittals",
      "finance" => "Finance & invoicing",
      "historical_payroll" => "Data migration",
      "payroll_go_live" => "Payroll go-live",
      "employee_app" => "Employee app",
      "client_settings" => "Client settings",
      "time_tracking" => "Time tracking",
      "admin_users" => "User management",
      "admin_clients" => "Client management",
      "admin_tax_config" => "Tax configuration",
      "admin_audit_logs" => "Activity history",
      "admin_activity" => "Live activity",
      "admin_organizations" => "Organizations",
      "account_settings" => "Account & notifications",
      "other" => "Workspace"
    }.freeze

    PAY_RUN_AREAS = %w[pay_run_detail payroll_item_detail].freeze

    module_function

    def normalize(raw_area, client: false)
      key = raw_area.to_s.strip.downcase
      return "client_portal_home" if client && key == "dashboard"
      return key if LABELS.key?(key)

      "other"
    end

    def pay_run_area?(area)
      PAY_RUN_AREAS.include?(area.to_s)
    end

    def label_for(area, client: false)
      key = area.to_s
      return client ? "Client portal home" : "Workspace" if key.blank?

      LABELS.fetch(key, "Workspace")
    end

    def format_period_range(start_date, end_date)
      return nil if start_date.blank? || end_date.blank?

      if start_date.year == end_date.year && start_date.month == end_date.month
        "#{start_date.strftime('%b %-d')}–#{end_date.day}"
      elsif start_date.year == end_date.year
        "#{start_date.strftime('%b %-d')}–#{end_date.strftime('%b %-d')}"
      else
        "#{start_date.strftime('%b %-d, %Y')}–#{end_date.strftime('%b %-d, %Y')}"
      end
    end

    def describe(area:, company_name: nil, pay_period: nil, client: false)
      base = label_for(area, client: client)
      if pay_run_area?(area) && pay_period
        period_str = format_period_range(pay_period.start_date, pay_period.end_date)
        parts = [ base, company_name.presence, period_str ].compact
        return parts.join(" · ")
      end

      base
    end
  end
end
