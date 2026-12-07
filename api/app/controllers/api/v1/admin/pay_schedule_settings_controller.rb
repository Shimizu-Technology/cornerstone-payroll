# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PayScheduleSettingsController < BaseController
        def show
          render json: current_payload
        end

        def update
          schedule, workweek = CompanyPayScheduleChangeService.call!(
            company: current_company,
            actor: current_user,
            effective_on: Date.iso8601(settings_params.fetch(:effective_on)),
            schedule_attributes: schedule_params,
            workweek_attributes: workweek_params
          )

          render json: schedule ? payload(schedule, workweek) : current_payload
        rescue KeyError, Date::Error, ArgumentError, TypeError => e
          render json: { error: "Invalid effective date: #{e.message}" }, status: :unprocessable_entity
        rescue CompanyPayScheduleChangeService::ChangeError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue ActiveRecord::RecordInvalid => e
          render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
        end

        private

        def current_payload
          upcoming = current_company.company_pay_schedules.where(effective_on: (configuration_date + 1)..).order(:effective_on).first
          payload(current_schedule, current_workweek, upcoming: upcoming)
        end

        def settings_params
          params.require(:pay_schedule_settings).permit(
            :effective_on, :workweek_only,
            pay_schedule: [ :frequency, :period_rule, :period_start_weekday, :period_anchor_date, :pay_date_rule, :pay_date_offset_days,
                            :payroll_cutoff_days_before, :payroll_cutoff_at_minutes, :time_tracking_cutoff_rule,
                            :time_tracking_cutoff_days, :timezone, :notes, :payday_exception_reason, :payday_exception_ends_on,
                            :client_files_due_days_before_payday, :client_approval_due_days_before_payday ],
            workweek: [ :starts_on_weekday, :starts_at_minutes, :timezone, :notes,
                        :weekly_overtime_threshold_hours, :daily_overtime_threshold_hours ]
          )
        end

        def schedule_params
          if ActiveModel::Type::Boolean.new.cast(settings_params[:workweek_only])
            if settings_params.key?(:pay_schedule)
              raise CompanyPayScheduleChangeService::ChangeError, "A workweek-only confirmation cannot include payroll schedule changes."
            end

            return nil
          end

          settings_params.fetch(:pay_schedule).to_h.symbolize_keys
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

        def payload(schedule, workweek, upcoming: nil)
          firm_ops = ModuleSwitch.on?(current_company, ModuleSwitch::FIRM_OPS_KEY)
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
              next_firm_schedule: (next_firm_schedule if firm_ops)
            }
          }
        end

        # The next scheduled cycle's firm dates (Files due, Approve by, Pay
        # date). Manual schedules have no derived next cycle, so none is shown.
        def next_firm_schedule
          catalog = PayrollSubmissions::Catalog.new(company: current_company, today: configuration_date)
          entry = catalog.next_scheduled_entry(on_or_after: configuration_date)
          return unless entry

          saved = PayrollSubmissionPeriod.find_by(company_id: current_company.id, start_date: entry.start_date, end_date: entry.end_date)
          entry.record ||= saved
          pay_date = catalog.pay_date_for(entry)
          return unless pay_date

          deadlines = PayrollOperationalDeadlines.call(end_date: entry.end_date, pay_date: pay_date,
            schedule: entry.schedule, files_due_on: saved&.files_due_on, approval_due_on: saved&.approval_due_on)
          { start_date: entry.start_date, end_date: entry.end_date }.merge(deadlines.as_json)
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
            :id, :frequency, :period_rule, :period_start_weekday, :period_anchor_date, :pay_date_rule,
            :pay_date_offset_days, :payroll_cutoff_days_before, :payroll_cutoff_at_minutes,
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
