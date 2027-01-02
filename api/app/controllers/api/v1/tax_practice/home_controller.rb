# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Tax Home, for every Tax staff role (p2.85), in one read: the counts on
      # its line, what the signed-in person should open next, and their own
      # tasks for today. Who is clocked in is Payroll's, so the page asks
      # Payroll for it and nothing of it comes from here.
      class HomeController < BaseController
        include TaxReturnRows

        # The one to open, and the three after it.
        NEXT_UP = 4
        MAX_SKIPPED = 200
        MAX_TASKS = 50
        COUNTS = %i[total open late mine waiting_for_my_review due_soon due_thirty_days nobody unpaid].freeze
        # The firm's own stages on the line, by what the stage is.
        STAGE_KINDS = %i[sign file pickup].freeze

        # GET /api/v1/tax_practice/home
        # skip: return IDs this person put off for now, comma separated.
        # refresh: the page read itself again; the audit entry says so.
        def show
          skip = skipped_ids
          return if performed?

          counts = list_query.counts
          waiting = next_up(skip)
          tasks = my_tasks
          task_total = tasks.size < MAX_TASKS ? tasks.size : my_task_scope.count
          tax_audit("read", resource_type: "TaxReturn", metadata: { home: true, total: counts[:total],
            result_count: waiting.items.size, task_count: tasks.size }.merge(page_refresh_metadata))
          render json: {
            today: list_query.today.iso8601, counts: counts.slice(*COUNTS), stages: stage_counts(counts[:by_stage]),
            next_up: {
              total: waiting.total, skipped: waiting.skipped,
              items: waiting.items.map do |item|
                { reason: item.reason, new_paper: item.new_paper, return: TaxReturnPayload.summary(item.tax_return, next_step: item.next_step) }
              end
            },
            tasks: tasks.map { |task| PracticeOperationsPayload.daily_task(task, assigned_to_name: current_user.name) },
            task_total: task_total
          }
        end

        private

        def skipped_ids
          ids = params[:skip].to_s.split(",").map { |id| tax_record_id(id) }
          return ids if ids.size <= MAX_SKIPPED && ids.none?(&:nil?)

          tax_audit("read", metadata: { invalid_filter: "skip" })
          render json: { error: "Invalid skip list", code: "invalid_filter" }, status: :unprocessable_content
        end

        def next_up(skip)
          TaxReturns::NextUp.new(query: list_query, steps: next_steps, actor: current_user, admin: current_tax_grant.admin?,
            load_rows: method(:load_rows)).call(limit: NEXT_UP, skip: skip)
        end

        # The firm's active stages for signing, filing and pickup, in its own
        # order. Each count is the stage's open returns, as its list shows.
        def stage_counts(by_stage)
          counts = by_stage.to_h { |row| [ row[:stage_id], row[:count] ] }
          list_query.stages.select(&:is_active).reject(&:is_terminal).sort_by { |stage| [ stage.position, stage.id ] }
            .filter_map do |stage|
              kind = TaxReturns::NextStep.kind(stage)
              next unless STAGE_KINDS.include?(kind)

              { stage_id: stage.id, name: stage.name, kind: kind, count: counts.fetch(stage.id, 0) }
            end
        end

        # In the board's order. When there are more than fit, the ones still
        # to do come before any that are done.
        def my_tasks
          my_task_scope.includes(:tax_client)
            .order(PracticeDailyTask.arel_table[:status].in(PracticeDailyTask::DONE_STATUSES)).ordered
            .limit(MAX_TASKS).sort_by { |task| [ task.position, task.id ] }
        end

        def my_task_scope
          PracticeDailyTask.for_organization(tax_organization)
            .where(task_date: PayrollBusinessClock.today, assigned_to_id: current_user.id)
        end
      end
    end
  end
end
