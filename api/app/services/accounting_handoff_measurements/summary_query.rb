# frozen_string_literal: true

module AccountingHandoffMeasurements
  # Firm summary of logged re-keying sessions across the staff member's
  # accessible clients in their current organization. Live totals never
  # include demo companies; demo sessions show only when asked for (or when a
  # demo client is selected), with their own totals. A fixed number of
  # queries, whatever the number of clients or sessions.
  class SummaryQuery
    class UnauthorizedError < StandardError; end
    class NotFound < StandardError; end

    RECENT_LIMIT = 50
    PAY_PERIOD_LIMIT = 26
    TRUE_VALUES = %w[1 true yes].freeze

    def self.accessible_companies_relation(actor)
      AgencyNotices::QueueQuery.accessible_companies_relation(actor, organization_id: actor&.organization_id)
    end

    def initialize(user:, params: {}, default_company_id: nil)
      @user = user
      @params = params
      @default_company_id = default_company_id
      validate_filters!
    end

    def call
      actor = verify_live_actor!

      AgencyNotices::QueueQuery.with_consistent_read_snapshot do
        companies = self.class.accessible_companies_relation(actor).order(:name, :id).to_a
        companies_by_id = companies.index_by(&:id)
        selected = selected_company(companies_by_id)
        enabled_ids = ModuleSwitch.enabled_company_ids(companies, AccountingHandoffMeasurement::SWITCH_KEY).to_set
        with_rows_ids = AccountingHandoffMeasurement.where(company_id: companies_by_id.keys).distinct.pluck(:company_id).to_set

        include_demo = TRUE_VALUES.include?(@params[:include_demo].to_s.downcase) || selected&.demo? == true
        scope_companies = selected ? [ selected ] : companies
        visible_companies = scope_companies.select { |company| include_demo || !company.demo? }
        measurements = AccountingHandoffMeasurement.where(company_id: scope_companies.map(&:id))
        measurements = measurements.where(target_system: @params[:target_system].to_s) if @params[:target_system].present?
        visible_measurements = measurements.where(company_id: visible_companies.map(&:id))

        totals = grouped_metrics(measurements.joins(:company), "companies.demo")
        by_client = grouped_metrics(visible_measurements, "accounting_handoff_measurements.company_id")
        active = active_company(actor, companies_by_id, enabled_ids)
        show_demo_totals = include_demo && scope_companies.any?(&:demo?)

        {
          summary: {
            live: totals.fetch(false, empty_metrics),
            demo: show_demo_totals ? totals.fetch(true, empty_metrics) : nil,
            demo_runs_logged: totals.fetch(true, empty_metrics).fetch(:runs_logged)
          },
          by_client: visible_companies.filter_map do |company|
            metrics = by_client[company.id]
            { company_id: company.id, company_name: company.name, demo: company.demo? }.merge(metrics) if metrics
          end,
          sessions: recent_sessions(visible_measurements),
          meta: {
            companies: companies.select { |company| enabled_ids.include?(company.id) || with_rows_ids.include?(company.id) }.map do |company|
              {
                id: company.id,
                name: company.name,
                demo: company.demo?,
                can_log: can_log?(actor, company, enabled_ids),
                has_measurements: with_rows_ids.include?(company.id)
              }
            end,
            active_company: active,
            filters: {
              company_id: selected&.id,
              target_system: @params[:target_system].presence,
              include_demo: include_demo
            },
            target_systems: AccountingHandoffMeasurement::TARGET_SYSTEMS.map { |key, label| { value: key, label: label } },
            recent_limit: RECENT_LIMIT,
            as_of_chst: PayrollBusinessClock.today.iso8601,
            timezone: PayrollBusinessClock::TIME_ZONE
          }
        }
      end
    end

    # True when the staff member can open the page: at least one accessible
    # client has the switch on or already has logged sessions.
    def available?
      actor = verify_live_actor!
      company_scope = self.class.accessible_companies_relation(actor)
      companies = company_scope.to_a
      ModuleSwitch.enabled_company_ids(companies, AccountingHandoffMeasurement::SWITCH_KEY).any? ||
        AccountingHandoffMeasurement.where(company_id: company_scope.select(:id)).exists?
    end

    private

    def validate_filters!
      if @params[:company_id].present? && !@params[:company_id].to_s.match?(Recorder::ID_PATTERN)
        raise ArgumentError, "Select a valid client"
      end
      if @params[:active_company_id].present? && !@params[:active_company_id].to_s.match?(Recorder::ID_PATTERN)
        raise ArgumentError, "Select a valid client"
      end
      if @params[:target_system].present? && !AccountingHandoffMeasurement::TARGET_SYSTEMS.key?(@params[:target_system].to_s)
        raise ArgumentError, "Choose a valid accounting system"
      end
    end

    def verify_live_actor!
      raise UnauthorizedError, "Access denied" if @user&.id.blank? || @user.organization_id.blank?

      ApplicationRecord.uncached do
        fresh = User.includes(:organization).find_by(id: @user.id, organization_id: @user.organization_id, active: true)
        unless fresh && fresh.practice_company_id.nil? &&
            StaffRolePolicy.allowed?(fresh, :staff_workspace) &&
            StaffRolePolicy.allowed?(fresh, :payroll_operations) &&
            fresh.payroll_access_allowed?(deactivate_closed_practice: false)
          raise UnauthorizedError, "Access denied"
        end

        fresh
      end
    end

    def selected_company(companies_by_id)
      return nil if @params[:company_id].blank?

      companies_by_id[@params[:company_id].to_i] || raise(NotFound, "Company not found")
    end

    # The log form's client: the one asked for, else the workspace's current
    # client when it is accessible.
    def active_company(actor, companies_by_id, enabled_ids)
      requested = @params[:active_company_id].presence || @default_company_id
      company = companies_by_id[requested.to_i] if requested.to_s.match?(Recorder::ID_PATTERN)
      return nil unless company

      can_log = can_log?(actor, company, enabled_ids)
      periods = if can_log
        PayPeriod.committed.where(company_id: company.id)
          .order(pay_date: :desc, id: :desc)
          .limit(PAY_PERIOD_LIMIT)
          .map { |period| serialize_pay_period(period) }
      else
        []
      end

      { id: company.id, name: company.name, demo: company.demo?, can_log: can_log, pay_periods: periods }
    end

    def can_log?(actor, company, enabled_ids)
      enabled_ids.include?(company.id) && !company.practice_copy? &&
        StaffRolePolicy.allowed?(actor, :manage_filing_review, company: company)
    end

    # One row per group: count, exact median (percentile_cont averages the two
    # middle values on an even count), mean, total minutes, total errors and
    # sessions with at least one error.
    def grouped_metrics(relation, group_sql)
      relation.group(Arel.sql(group_sql)).pluck(
        Arel.sql(group_sql),
        Arel.sql("COUNT(*)"),
        Arel.sql("percentile_cont(0.5) WITHIN GROUP (ORDER BY accounting_handoff_measurements.minutes_spent)"),
        Arel.sql("AVG(accounting_handoff_measurements.minutes_spent)"),
        Arel.sql("SUM(accounting_handoff_measurements.minutes_spent)"),
        Arel.sql("SUM(accounting_handoff_measurements.error_count)"),
        Arel.sql("COUNT(*) FILTER (WHERE accounting_handoff_measurements.error_count > 0)")
      ).to_h do |key, count, median, mean, total_minutes, total_errors, with_errors|
        [ key, metrics(count.to_i, median, mean, total_minutes.to_i, total_errors.to_i, with_errors.to_i) ]
      end
    end

    def metrics(count, median, mean, total_minutes, total_errors, with_errors)
      return empty_metrics if count.zero?

      {
        runs_logged: count,
        median_minutes: BigDecimal(median.to_s).round(1).to_f,
        mean_minutes: BigDecimal(mean.to_s).round(1).to_f,
        total_minutes: total_minutes,
        total_hours: (BigDecimal(total_minutes) / 60).round(2).to_f,
        total_errors: total_errors,
        runs_with_errors: with_errors,
        error_rate: (BigDecimal(with_errors) / count).round(4).to_f,
        errors_per_run: (BigDecimal(total_errors) / count).round(2).to_f
      }
    end

    def empty_metrics
      {
        runs_logged: 0,
        median_minutes: nil,
        mean_minutes: nil,
        total_minutes: 0,
        total_hours: 0.0,
        total_errors: 0,
        runs_with_errors: 0,
        error_rate: nil,
        errors_per_run: nil
      }
    end

    def recent_sessions(relation)
      relation.includes(:company, :pay_period, :recorded_by)
        .order(recorded_at: :desc, id: :desc)
        .limit(RECENT_LIMIT)
        .map { |measurement| serialize_session(measurement) }
    end

    def serialize_session(measurement)
      company = measurement.company
      {
        id: measurement.id,
        company_id: company.id,
        company_name: company.name,
        demo: company.demo?,
        pay_period: measurement.pay_period && serialize_pay_period(measurement.pay_period),
        target_system: measurement.target_system,
        target_system_label: measurement.target_system_label,
        minutes_spent: measurement.minutes_spent,
        error_count: measurement.error_count,
        error_notes: measurement.error_notes,
        recorded_by_name: recorded_by_name(measurement, company),
        recorded_at: measurement.recorded_at.iso8601
      }
    end

    # A staff name shows only while that person belongs to the client's
    # current organization: after a company moves firms, the old firm's staff
    # stay anonymous.
    def recorded_by_name(measurement, company)
      recorder = measurement.recorded_by
      recorder.name if recorder && recorder.organization_id == company.organization_id
    end

    def serialize_pay_period(period)
      {
        id: period.id,
        start_date: period.start_date.iso8601,
        end_date: period.end_date.iso8601,
        pay_date: period.pay_date.iso8601,
        cycle: period.cycle
      }
    end
  end
end
