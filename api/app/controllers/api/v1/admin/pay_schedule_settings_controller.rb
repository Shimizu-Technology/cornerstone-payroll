# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayScheduleSettingsController < BaseController
        include RecentVerification

        def show
          render json: current_payload(preview_effective_on: parsed_preview_effective_on)
        rescue Date::Error, ArgumentError, TypeError => e
          render json: { error: "Invalid effective date: #{e.message}" }, status: :unprocessable_entity
        end

        def update
          schedule, workweek = CompanyPayScheduleChangeService.call!(
            company: current_company,
            actor: current_user,
            effective_on: Date.iso8601(settings_params.fetch(:effective_on)),
            schedule_attributes: schedule_params,
            workweek_attributes: workweek_params,
            payday_non_business_day_rule: payday_non_business_day_rule_param,
            operating_profile_lock_version: parsed_operating_profile_lock_version,
            cutoff_rule_verified: !impersonated_session? && MfaPolicy.recently_step_up_verified?(@clerk_token_payload, user: current_user)
          )

          render json: schedule ? payload(schedule, workweek) : current_payload
        rescue KeyError, Date::Error, ArgumentError, TypeError => e
          render json: { error: "Invalid effective date: #{e.message}" }, status: :unprocessable_entity
        rescue CompanyPayScheduleChangeService::CutoffRuleForbidden => e
          render json: { code: "cutoff_rule_forbidden", error: e.message }, status: :forbidden
        rescue CompanyPayScheduleChangeService::CutoffRuleUnverified
          # Only this part of the schedule needs a step-up, so it's asked for here, with nothing saved.
          require_direct_recent_verification!(impersonation_error: "Exit Sign in as before changing the time-tracking lock rule.")
        rescue CompanyPayScheduleChangeService::ChangeError, ClientOperatingProfiles::UpdateService::Invalid => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ClientOperatingProfiles::UpdateService::Forbidden => e
          render json: { error: e.message }, status: :forbidden
        rescue ClientOperatingProfiles::UpdateService::Conflict => e
          render json: { error: e.message }, status: :conflict
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_schedule_settings/payday_calendar?year=2027
        # The year's paydays on the schedule in effect at the year's start (or
        # today's), after the company's weekend and holiday rule, with the pay
        # count and the 27th-check flag.
        def payday_calendar
          year = Integer(params[:year].presence || PayrollBusinessClock.today.year.to_s, 10)
          schedule = CompanyPaySchedule.for_date(current_company_id, Date.new(year, 1, 1)) || current_schedule
          return render json: { payday_calendar: nil, reason: "No automatic pay schedule is set up." } unless automatic?(schedule)

          render json: { payday_calendar: PaydayRule.year_calendar(schedule, year).merge(schedule_id: schedule.id,
            schedule_effective_on: schedule.effective_on.iso8601, schedule_ends_on: schedule.ends_on&.iso8601) }
        rescue ArgumentError, TypeError, KeyError
          render json: { error: "Enter a valid year." }, status: :unprocessable_entity
        rescue BusinessCalendar::UnsupportedYearError => e
          render json: { error: e.message }, status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_schedule_settings/payday_proposal?start_date=…&end_date=…
        # The pay date the company's rule proposes for one regular period.
        def payday_proposal
          start_date = Date.iso8601(params.require(:start_date))
          end_date = Date.iso8601(params.require(:end_date))
          schedule = CompanyPaySchedule.for_date(current_company_id, start_date)
          decision = PaydayRule.decide_for(schedule, end_date)
          return render json: { payday_decision: nil } unless decision

          # Each period in the year uses its own effective settings, as payday_calendar does.
          calendar = PaydayRule.year_calendar(schedule, decision.pay_on.year)
          render json: { payday_decision: decision.as_json, pay_count: calendar.slice(:year, :count, :expected_count, :flags) }
        rescue ActionController::ParameterMissing, Date::Error, TypeError
          render json: { error: "Enter valid start and end dates." }, status: :unprocessable_entity
        rescue BusinessCalendar::UnsupportedYearError
          render json: { payday_decision: decision&.as_json, pay_count: nil }
        end

        # GET /api/v1/admin/pay_schedule_settings/upcoming_paydays
        # The next few pay periods and paydays from the saved schedule, for
        # the Coming paydays list. While payroll.firm_ops is on each one also
        # has its Files due and Approve by dates. files_due_days and
        # approval_due_days preview unsaved values for the periods that start
        # on or after effective_on (the date the change would take effect);
        # blank means the default. Nothing is saved.
        def upcoming_paydays
          count = Integer(params[:count].presence || UPCOMING_PAYDAY_COUNT.to_s, 10).clamp(1, UPCOMING_PAYDAY_MAX)
          preview_from = params[:effective_on].presence && Date.iso8601(params[:effective_on].to_s)
          preview = deadline_preview_offsets
          firm_ops = ModuleSwitch.on?(current_company, ModuleSwitch::FIRM_OPS_KEY)
          catalog = PayrollSubmissions::Catalog.new(company: current_company, today: configuration_date)
          entries = upcoming_entries(catalog, count)

          rows = entries.filter_map do |entry|
            pay_date = catalog.pay_date_for(entry)
            next unless pay_date

            row = { start_date: entry.start_date.iso8601, end_date: entry.end_date.iso8601, pay_date: pay_date.iso8601,
                    schedule_pay_date: schedule_pay_date_if_different(catalog, entry, pay_date) }.compact
            next row unless firm_ops

            schedule = preview && (preview_from.nil? || entry.start_date >= preview_from) ? preview : entry.schedule
            deadlines = PayrollOperationalDeadlines.call(end_date: entry.end_date, pay_date: pay_date, schedule: schedule,
              files_due_on: entry.record&.files_due_on, approval_due_on: entry.record&.approval_due_on)
            row.merge(deadlines.as_json.except(:pay_date))
          end
          render json: { upcoming_paydays: rows, firm_ops_enabled: firm_ops, reason: (no_upcoming_paydays_reason(entries) if rows.empty?) }
        rescue ArgumentError, TypeError, Date::Error
          render json: { error: "Enter whole days from 0 to #{PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY}, and a valid date." },
            status: :unprocessable_entity
        end

        # GET /api/v1/admin/pay_schedule_settings/payday_preview
        # What an unsaved schedule change does to paydays, from the date it
        # would start: the coming paydays now, and the ones the change would
        # make. The change is never saved, or even added to the company.
        def payday_preview
          effective_on = Date.iso8601(params.require(:effective_on).to_s)
          rule = params[:payday_non_business_day_rule].presence
          raise ArgumentError if rule && PaydayRule::RULES.exclude?(rule)

          draft = PayScheduleDraft.build(company: current_company, actor: current_user, effective_on: effective_on,
            attributes: params.permit(*SCHEDULE_FIELDS))
          # As a save: the rule already in effect isn't written again, so each
          # pay period keeps using the one in effect when it ends.
          rule = nil if rule == PaydayRule.settings_for(current_company, on: effective_on).first

          catalog = PayrollSubmissions::Catalog.new(company: current_company, today: configuration_date)
          current = upcoming_entries(catalog, UPCOMING_PAYDAY_COUNT, from: effective_on)
            .filter_map { |entry| preview_row(catalog, entry) }
          problem = draft_schedule_problem(draft)
          proposed = problem ? [] : proposed_preview_rows(catalog, draft, rule)
          render json: { current_paydays: current, proposed_paydays: proposed,
            reason: problem || (PREVIEW_MANUAL_REASON if proposed.empty?) }
        rescue PayScheduleDraft::Invalid => e
          render json: { error: e.message, field: e.field }, status: :unprocessable_entity
        rescue ActionController::ParameterMissing, ArgumentError, TypeError, RangeError, Date::Error
          render json: { error: "Enter a valid start date and pay schedule to see the paydays." }, status: :unprocessable_entity
        end

        private

        # What the Pay schedule form sends, for a save and for the payday preview.
        SCHEDULE_FIELDS = %i[frequency period_rule period_start_weekday period_anchor_date
          semimonthly_weekday semimonthly_first_ordinal semimonthly_second_ordinal pay_date_rule pay_date_offset_days
          payroll_cutoff_days_before payroll_cutoff_at_minutes time_tracking_cutoff_rule time_tracking_cutoff_days
          timezone notes payday_exception_reason payday_exception_ends_on
          client_files_due_days_before_payday client_approval_due_days_before_payday].freeze
        PREVIEW_MANUAL_REASON = "With pay dates set by hand, each payday is chosen when its payroll is made."
        # The parts of an unfinished form that leave paydays impossible to work
        # out. Everything else (who confirmed it, exceptions) is checked on save.
        PREVIEW_PROBLEMS = {
          frequency: "Choose how often people are paid.",
          period_rule: "Choose how pay periods are set.",
          period_start_weekday: "Choose the day pay periods start.",
          period_anchor_date: "Enter a known period start date that falls on the day pay periods start.",
          semimonthly_weekday: "Choose the payday weekday.",
          semimonthly_first_ordinal: "Choose the first payday of the month.",
          semimonthly_second_ordinal: "Choose a second payday at least two weeks after the first.",
          pay_date_rule: "Choose a pay-date rule that works with these pay periods.",
          time_tracking_cutoff_rule: "Choose the last day to send hours."
        }.freeze
        # Long enough for six twice-a-month paydays.
        PREVIEW_WINDOW = 130.days

        UPCOMING_PAYDAY_COUNT = 6
        UPCOMING_PAYDAY_MAX = 12
        # Back far enough that a cycle paid up to a month after it ends is still found.
        UPCOMING_PAYDAY_LOOKBACK = 62.days
        UPCOMING_PAYDAY_CYCLE_LIMIT = 60
        DeadlinePreview = Struct.new(:client_files_due_days_before_payday, :client_approval_due_days_before_payday)

        # The schedule's own payday, when this period was given another one, so
        # the list can say why one payday is out of step with the rest.
        def schedule_pay_date_if_different(catalog, entry, pay_date)
          return if PaydayRule.pay_date_follows_schedule?(entry.schedule, entry.end_date, pay_date, pay_period: catalog.live_pay_period(entry))

          PaydayRule.proposed_pay_date(entry.schedule, entry.end_date)&.iso8601
        end

        def draft_schedule_problem(draft)
          draft.valid?
          PREVIEW_PROBLEMS.find { |field, _| draft.errors.include?(field) }&.last
        end

        def proposed_preview_rows(catalog, draft, rule)
          # A change that starts in the past still only moves paydays to come.
          from = [ draft.effective_on, configuration_date - UPCOMING_PAYDAY_LOOKBACK ].max
          through = [ from, configuration_date ].max + PREVIEW_WINDOW
          entries = catalog.scheduled_cycles(draft, from: from, through: through)
          with_saved_periods(catalog, entries)
          entries.filter_map do |entry|
            decision = PaydayRule.decide_for(draft, entry.end_date, rule: rule)
            next unless decision

            # As PaydayRule.proposed_pay_date: a date the rule can't settle
            # stays as scheduled until a person confirms it.
            entry.pay_date = decision.shifted? ? decision.pay_on : decision.scheduled_on
            preview_row(catalog, entry, needs_decision: decision.needs_decision?)
          end.select { |row| row[:pay_date] >= configuration_date.iso8601 }.first(UPCOMING_PAYDAY_COUNT)
        end

        def preview_row(catalog, entry, needs_decision: false)
          pay_date = catalog.pay_date_for(entry)
          return unless pay_date

          made = catalog.live_pay_period(entry).present?
          { start_date: entry.start_date.iso8601, end_date: entry.end_date.iso8601, pay_date: pay_date.iso8601,
            payroll_made: made, needs_decision: needs_decision && !made }
        end

        # Unsaved Files due / Approve by offsets, or nil when neither is sent.
        def deadline_preview_offsets
          keys = %i[files_due_days approval_due_days]
          return unless keys.any? { |key| params.key?(key) }

          files, approval = keys.map do |key|
            raw = params[key].to_s.strip
            next nil if raw.empty?

            days = Integer(raw, 10)
            raise ArgumentError unless days.between?(0, PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY)

            days
          end
          DeadlinePreview.new(files, approval)
        end

        # Why the list is empty: no automatic periods at all, or periods whose
        # pay date is set by hand and not set yet.
        def no_upcoming_paydays_reason(entries)
          return "No automatic pay schedule is set up, so paydays are set one pay period at a time." if entries.empty?

          "The pay date is set by hand on each pay period, so coming paydays show here once their pay periods have a pay date."
        end

        # The next count scheduled cycles whose payday hasn't passed, each with
        # its own effective schedule, saved portal period and live pay run. A
        # payday stays listed through its own pay date (Guam days), so a
        # period that has ended still shows until it is paid. Where one
        # schedule ends, the list goes on with the next one that is saved.
        # from: starts at the cycle that includes this date instead.
        def upcoming_entries(catalog, count, from: nil)
          today = configuration_date
          entries = []
          reference = [ today - UPCOMING_PAYDAY_LOOKBACK, from ].compact.max
          while entries.count { |entry| entry.end_date >= today } < count && entries.size < UPCOMING_PAYDAY_CYCLE_LIMIT
            entry = catalog.next_scheduled_entry(on_or_after: reference)
            unless entry
              later = current_company.company_pay_schedules.where("effective_on > ?", reference).order(:effective_on).first
              break unless later

              reference = later.effective_on
              next
            end

            entries << entry
            reference = entry.end_date.next_day
          end

          with_saved_periods(catalog, entries)
          entries.select do |entry|
            pay_date = catalog.pay_date_for(entry)
            # A pay date set by hand and not set yet: the period is current until it ends.
            pay_date ? pay_date >= today : entry.end_date >= today
          end.first(count)
        end

        # Gives each cycle its saved portal period and live pay run, if any.
        def with_saved_periods(catalog, entries)
          catalog.preload_live_pay_periods(entries)
          saved = PayrollSubmissionPeriod.where(company_id: current_company.id, start_date: entries.map(&:start_date))
            .index_by { |record| [ record.start_date, record.end_date ] }
          entries.each { |entry| entry.record ||= saved[[ entry.start_date, entry.end_date ]] }
        end

        def automatic?(schedule)
          schedule && !schedule.manual_dates? && schedule.pay_date_rule != "manual"
        end

        def current_payload(preview_effective_on: nil)
          upcoming = current_company.company_pay_schedules.where(effective_on: (configuration_date + 1)..).order(:effective_on).first
          payload(current_schedule, current_workweek, upcoming: upcoming, preview_effective_on: preview_effective_on)
        end

        def settings_params
          params.require(:pay_schedule_settings).permit(
            :effective_on, :workweek_only, :payday_non_business_day_rule, :operating_profile_lock_version,
            pay_schedule: SCHEDULE_FIELDS,
            workweek: [ :starts_on_weekday, :starts_at_minutes, :timezone, :notes,
                        :weekly_overtime_threshold_hours, :daily_overtime_threshold_hours ]
          )
        end

        def schedule_params
          if ActiveModel::Type::Boolean.new.cast(settings_params[:workweek_only])
            if settings_params.key?(:pay_schedule) || settings_params[:payday_non_business_day_rule].present?
              raise CompanyPayScheduleChangeService::ChangeError, "A workweek-only confirmation cannot include payroll schedule changes."
            end

            return nil
          end

          settings_params.fetch(:pay_schedule).to_h.symbolize_keys
        end

        def payday_non_business_day_rule_param
          settings_params[:payday_non_business_day_rule].presence
        end

        def parsed_operating_profile_lock_version
          raw = settings_params[:operating_profile_lock_version]
          return nil if raw.nil? || raw == ""

          Integer(raw.to_s, 10)
        rescue ArgumentError, TypeError
          raise ClientOperatingProfiles::UpdateService::Invalid, "Provide a valid lock_version."
        end

        def parsed_preview_effective_on
          raw = params[:effective_on].presence
          return nil unless raw

          Date.iso8601(raw.to_s)
        end

        def workweek_params
          settings_params.fetch(:workweek).to_h.symbolize_keys
        end

        def current_schedule
          CompanyPaySchedule.for_date(current_company_id, configuration_date)
        end

        def current_workweek
          CompanyWorkweek.for_date(current_company_id, configuration_date)
        end

        def configuration_date
          PayrollBusinessClock.today
        end

        def payload(schedule, workweek, upcoming: nil, preview_effective_on: nil)
          firm_ops = ModuleSwitch.on?(current_company, ModuleSwitch::FIRM_OPS_KEY)
          history_cutoff = preview_effective_on || schedule&.effective_on || upcoming&.effective_on || configuration_date
          {
            pay_schedule_settings: {
              aire_connected: current_company.time_tracking_sources.active.exists?(source_type: "aire_services"),
              pay_schedule: serialize_schedule(schedule),
              upcoming_pay_schedule: upcoming && serialize_schedule(upcoming),
              workweek: serialize_workweek(workweek),
              firm_ops_enabled: firm_ops,
              firm_deadline_defaults: {
                client_files_due_days_before_payday: PayrollOperationalDeadlines::DEFAULT_FILES_DUE_DAYS_BEFORE_PAYDAY,
                client_approval_due_days_before_payday: PayrollOperationalDeadlines::DEFAULT_APPROVAL_DUE_DAYS_BEFORE_PAYDAY,
                max_days_before_payday: PayrollOperationalDeadlines::MAX_DAYS_BEFORE_PAYDAY
              },
              next_firm_schedule: (next_firm_schedule if firm_ops),
              payday_rule: payday_rule_payload(on: payday_rule_effective_date(schedule)),
              payday_rule_at_effective_on: (payday_rule_payload(on: preview_effective_on) if preview_effective_on),
              operating_profile_lock_version: operating_profile_lock_version,
              suggested_period: suggested_period_payload(schedule),
              open_calculated_history_runs: open_calculated_history_runs_payload(history_cutoff)
            }
          }
        end

        # The next scheduled cycle's firm dates (Files due, Approve by, Pay
        # date). Manual schedules have no derived next cycle, so none is shown.
        def next_firm_schedule
          catalog = PayrollSubmissions::Catalog.new(company: current_company, today: configuration_date)
          # The nearest payday not yet passed, as on Coming paydays.
          entry = upcoming_entries(catalog, 1).first
          return unless entry

          saved = entry.record
          pay_date = catalog.pay_date_for(entry)
          return unless pay_date

          deadlines = PayrollOperationalDeadlines.call(end_date: entry.end_date, pay_date: pay_date,
            schedule: entry.schedule, files_due_on: saved&.files_due_on, approval_due_on: saved&.approval_due_on)
          { start_date: entry.start_date, end_date: entry.end_date }.merge(deadlines.as_json)
        end

        # The company's weekend and holiday payday rule, set on the operating
        # profile (firm default with a company override).
        def payday_rule_payload(on: configuration_date)
          rule, calendar = PaydayRule.settings_for(current_company, on: on)
          { rule: rule, rule_label: PaydayRule::RULE_LABELS.fetch(rule), calendar: calendar }
        end

        def payday_rule_effective_date(schedule)
          return configuration_date unless schedule&.nth_weekday_schedule?

          [ configuration_date, schedule.effective_on ].compact.max
        end

        def operating_profile_lock_version
          current_company.client_operating_profiles.history_order.limit(1).pick(:lock_version) || 0
        end

        def suggested_period_payload(schedule)
          return nil unless schedule&.nth_weekday_schedule?

          reference = [ configuration_date, schedule.effective_on ].compact.max
          entry = PayrollSubmissions::Catalog.new(company: current_company, today: configuration_date)
            .next_scheduled_entry(on_or_after: reference)
          return nil unless entry

          {
            start_date: entry.start_date.iso8601,
            end_date: entry.end_date.iso8601,
            pay_date: entry.pay_date&.iso8601
          }
        end

        # Non-retired, uncommitted calculated regular runs that should be
        # recorded as prior-provider history before live payroll begins.
        def open_calculated_history_runs_payload(cutoff_date)
          scope = current_company.pay_periods
            .where(status: "calculated", committed_at: nil, cycle: "regular", run_purpose: "regular",
              correction_status: [ nil, "correction" ], parallel_run: false, test_workspace_role: nil)
          scope = scope.where("start_date < ?", cutoff_date) if cutoff_date
          scope
            .order(:end_date, :id)
            .pluck(:id, :start_date, :end_date, :pay_date)
            .map do |id, start_date, end_date, pay_date|
              {
                id: id,
                start_date: start_date.iso8601,
                end_date: end_date.iso8601,
                pay_date: pay_date.iso8601
              }
            end
        end

        def serialize_schedule(schedule)
          schedule ||= current_company.company_pay_schedules.build(
            frequency: current_company.pay_frequency,
            period_rule: "manual",
            pay_date_rule: "manual",
            timezone: "Pacific/Guam",
            source: "legacy_system_default",
            confirmation_status: "needs_confirmation",
            effective_on: configuration_date
          )
          schedule.as_json(only: [
            :id, :frequency, :period_rule, :period_start_weekday, :period_anchor_date,
            :semimonthly_weekday, :semimonthly_first_ordinal, :semimonthly_second_ordinal,
            :pay_date_rule, :pay_date_offset_days, :payroll_cutoff_days_before, :payroll_cutoff_at_minutes,
            :time_tracking_cutoff_rule, :time_tracking_cutoff_days, :timezone, :source, :confirmation_status,
            :confirmed_at, :effective_on, :ends_on, :notes, :payday_exception_reason, :payday_exception_ends_on,
            :client_files_due_days_before_payday, :client_approval_due_days_before_payday
          ])
        end

        def serialize_workweek(workweek)
          workweek ||= current_company.company_workweeks.build(
            starts_on_weekday: 0,
            starts_at_minutes: 0,
            timezone: "Pacific/Guam",
            source: "legacy_system_default",
            confirmation_status: "needs_confirmation",
            effective_on: configuration_date
          )
          workweek.as_json(only: [
            :id, :starts_on_weekday, :starts_at_minutes, :timezone, :source,
            :confirmation_status, :confirmed_at, :effective_on, :ends_on, :notes
          ]).merge(
            "weekly_overtime_threshold_hours" => workweek.effective_weekly_overtime_threshold_hours.to_f,
            "daily_overtime_threshold_hours" => workweek.daily_overtime_threshold_hours&.to_f
          )
        end
      end
    end
  end
end
