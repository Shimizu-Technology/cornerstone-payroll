# frozen_string_literal: true

# C5 identifies the initial span by employee creation and later spans by a
# terminated-to-active transition. Inactive-to-active changes are not hires.
class HrEmploymentSpan
  REHIRE_EVENT = { event_type: "reactivated", previous_status: "terminated", resulting_status: "active" }.freeze

  attr_reader :employee, :event

  def initialize(employee, event = nil)
    @employee = employee
    @event = event
  end

  def self.for_task(task)
    event = if task.source_type == "status_event"
      rehire_events.where(company_id: task.company_id, employee_id: task.employee_id).find(task.source_id)
    end
    new(task.employee, event)
  end

  def self.rehire_events
    EmployeeStatusEvent.where(REHIRE_EVENT)
  end

  def self.rehire_event?(event)
    REHIRE_EVENT.all? { |attribute, value| event[attribute] == value }
  end

  def source_type
    event ? "status_event" : "employee_created"
  end

  def source_id
    event&.id || employee.id
  end

  def start_on
    event&.effective_date || employee.hire_date
  end

  def overdue_at_creation?(target_days)
    return false if event || !start_on

    start_on + target_days < employee.created_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).to_date
  end

  def previous_separation
    return unless event

    predecessor = lifecycle_events.where("(effective_date, id) < (?, ?)", event.effective_date, event.id)
      .order(effective_date: :desc, id: :desc).first
    predecessor if predecessor&.event_type == "terminated"
  end

  def separation
    events = lifecycle_events
    events = events.where("(effective_date, id) > (?, ?)", event.effective_date, event.id) if event
    first = events.order(:effective_date, :id).first
    first&.effective_date if first&.event_type == "terminated"
  end

  private

  def lifecycle_events
    employee.employee_status_events.where(company_id: employee.company_id, event_type: %w[terminated reactivated])
      .where("event_type = 'terminated' OR previous_status = 'terminated'")
  end
end
