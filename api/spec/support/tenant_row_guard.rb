# frozen_string_literal: true

module TenantRowGuard
  # Core tenants and fixtures commonly created by migration specs. Count them
  # in one snapshot without relying on model metadata after DDL.
  TABLES = %w[
    organizations companies users company_assignments departments employees
    pay_periods payroll_items non_employee_checks company_pay_schedules
    company_module_switches employee_w4_elections employee_account_links
    employee_signed_form_uploads client_documents payroll_review_packages
    payroll_submissions payroll_filing_records form_941x_corrections w2c_correction_batches
    portal_notification_events portal_notification_deliveries timekeeping_clock_subjects
    timekeeping_shifts timekeeping_shift_exceptions daily_time_records timecards
  ].freeze
  COUNT_SQL = "SELECT " + TABLES.map { |table| "(SELECT COUNT(*) FROM public.#{table}) AS #{table}" }.join(", ")

  def self.counts
    # One autocommit SELECT per snapshot. Neither the connection checkout nor
    # the tenant scope should wrap example.run, which may need exclusive DDL locks.
    ApplicationRecord.with_connection(prevent_permanent_checkout: true) do |connection|
      TenantScope.as_system(reason: "Check non-transactional spec cleanup") do
        ApplicationRecord.uncached { connection.select_one(COUNT_SQL, "Tenant row guard") }
      end
    end
  end

  def self.check(example)
    before = counts
    # RSpec records example and after-hook failures and returns here to collect
    # additional failures. If an around hook itself raises, let it propagate
    # without masking it with a query against a possibly broken schema.
    example.run

    changes = counts.filter_map do |table, count|
      original = before.fetch(table)
      "#{table} #{original} -> #{count}" unless original == count
    end
    return if changes.empty?

    raise RSpec::Expectations::ExpectationNotMetError, <<~MESSAGE
      Non-transactional spec leaked tenant rows at #{example.location} (#{example.full_description})
      #{changes.join(", ")}
      Create rows inside the rolled_back block or clean up explicitly.
      See the rolled_back helper in spec/migrations/create_certified_payroll_projects_and_classifications_spec.rb
      or the inline rollback in spec/migrations/create_company_module_switches_spec.rb.
    MESSAGE
  end
end

RSpec.configure do |config|
  # Loaded after DdlStatementCache, so its ensure still resets plans on failure.
  # Wrap local around hooks too, since they may roll back after example.run.
  config.around do |example|
    if self.class.respond_to?(:use_transactional_tests) && self.class.use_transactional_tests == false
      TenantRowGuard.check(example)
    else
      example.run
    end
  end
end
