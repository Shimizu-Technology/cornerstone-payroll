# frozen_string_literal: true

# Generates an assignment's operation cycle for the period containing a
# ChST date (#977), with one task per active template task the assignment
# doesn't exclude. Run it inside the organization's Tax staff scope (manual)
# or the audited Tax system scope (automatic), inside a transaction.
#
# Idempotent: it locks the template FOR SHARE and then the assignment (the
# order every writer of both uses: template first), returns the existing
# cycle when the period already has one (created: false), and a racing insert
# that loses on idx_practice_operation_cycles_unique_period returns the
# winner's cycle.
#
# Refused (never generated):
# - payroll_category_refused: a payroll template or a legacy assignment;
#   payroll runs stay on the Payroll Run Board.
# - tax_client_archived, template_inactive, assignment_inactive,
#   outside_active_window, period_unavailable, no_tasks.
#
# Dependencies between template tasks carry over to the generated tasks; a
# dependency on an excluded or inactive template task is dropped. A default
# assignee who no longer holds a Tax grant leaves the task unassigned.
class PracticeOperationCycleGenerator
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super(message)
    end
  end

  Result = Data.define(:cycle, :created)

  def self.generate!(assignment:, date:, mode:, actor: nil)
    new(assignment, date, mode, actor).generate!
  end

  def initialize(assignment, date, mode, actor)
    @assignment = assignment
    @date = date
    @mode = mode
    @actor = actor
  end

  def generate!
    # practice_operation_template_id is read-only, so the template can be
    # locked before the assignment.
    template = PracticeOperationTemplate.for_organization(@assignment.organization_id).lock("FOR SHARE")
      .find(@assignment.practice_operation_template_id)
    @assignment.lock!
    check!(template)

    recurrence, interval = @assignment.effective_recurrence
    period = PracticeOperationSchedule.period_for(@date, recurrence: recurrence, interval: interval,
      anchor: @assignment.effective_anchor)
    refuse!("period_unavailable", "The cadence has no period for this date") unless period

    existing = existing_cycle(period)
    return Result.new(cycle: existing, created: false) if existing

    template_tasks = generated_template_tasks(template)
    refuse!("no_tasks", "The template has no active tasks for this client") if template_tasks.empty?

    cycle = PracticeOperationCycle.transaction(requires_new: true) { create_cycle!(template, template_tasks, period) }
    Result.new(cycle: cycle, created: true)
  rescue ActiveRecord::RecordNotUnique
    cycle = existing_cycle(period)
    raise unless cycle

    Result.new(cycle: cycle, created: false)
  end

  private

  def refuse!(code, message)
    raise Refused.new(code, message)
  end

  def check!(template)
    if template.payroll? || @assignment.legacy_readonly
      refuse!("payroll_category_refused", "Payroll runs stay on the Payroll Run Board; payroll cycles can't be generated")
    end
    refuse!("tax_client_archived", "Archived clients don't get new cycles") if @assignment.tax_client.archived?
    refuse!("template_inactive", "The operation template is inactive") unless template.is_active
    refuse!("assignment_inactive", "The client's assignment is inactive") unless @assignment.is_active
    return if @assignment.active_on?(@date)

    refuse!("outside_active_window", "The date is outside the assignment's active window")
  end

  def existing_cycle(period)
    PracticeOperationCycle.for_organization(@assignment.organization_id).find_by(tax_client_id: @assignment.tax_client_id,
      practice_operation_template_id: @assignment.practice_operation_template_id, period_key: period.key)
  end

  def generated_template_tasks(template)
    template.template_tasks.active.where.not(id: @assignment.excluded_template_task_ids).ordered.to_a
  end

  def create_cycle!(template, template_tasks, period)
    by_id = template_tasks.index_by(&:id)
    graph = template_tasks.to_h { |task| [ task.id, task.dependency_template_task_ids & by_id.keys ] }
    due_dates = template_tasks.to_h { |task| [ task.id, PracticeOperationSchedule.due_on(task, period) ] }
    cycle = PracticeOperationCycle.create!(
      organization_id: @assignment.organization_id, tax_client_id: @assignment.tax_client_id, template: template,
      assignment: @assignment, category: template.category, cycle_label: label(template, period),
      period_start: period.start_on, period_end: period.end_on, due_on: due_dates.values.compact.max || period.end_on,
      status: "active", generation_mode: @mode, generated_at: Time.current, generated_by: @actor
    )
    generated = {}
    PracticeOperationSchedule.dependency_order(graph).each do |template_task_id|
      template_task = by_id.fetch(template_task_id)
      generated[template_task_id] = cycle.tasks.create!(
        organization_id: cycle.organization_id, template_task: template_task, title: template_task.title,
        description: template_task.description, position: template_task.position,
        evidence_required: template_task.evidence_required, due_on: due_dates[template_task_id],
        assigned_to_id: grant_holder(template_task.default_assignee_id),
        dependency_task_ids: graph.fetch(template_task_id).map { |id| generated.fetch(id).id }
      )
    end
    cycle
  end

  def grant_holder(user_id)
    user_id if user_id && TaxStaffAccessGrant.lookup_active(user_id: user_id, organization_id: @assignment.organization_id)
  end

  def label(template, period)
    "#{template.name} (#{period.start_on.strftime('%b %-d')} - #{period.end_on.strftime('%b %-d, %Y')})".first(300)
  end
end
