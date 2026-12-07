# frozen_string_literal: true

# Operations Board dates (#977), all Guam (ChST) calendar dates: the period a
# recurrence puts a date in, and a template task's due date from its offset.
#
# - weekly: Monday to Sunday. biweekly and custom (N days): consecutive
#   periods counted from the assignment's anchor (its cadence_anchor, else
#   active_from), or from EPOCH, a Monday, when it has neither, so the same
#   date always lands in the same period.
# - monthly, quarterly, annually: calendar months, quarters and years.
#
# Business days skip weekends and, for the years BusinessCalendar covers,
# Guam legal holidays; outside those years only weekends are skipped.
class PracticeOperationSchedule
  EPOCH = Date.new(2024, 1, 1)

  Period = Data.define(:start_on, :end_on) do
    def key
      "#{start_on.iso8601}..#{end_on.iso8601}"
    end
  end

  def self.period_for(date, recurrence:, interval: nil, anchor: nil)
    case recurrence
    when "weekly" then Period.new(date.beginning_of_week(:monday), date.end_of_week(:monday))
    when "biweekly" then rolling(date, 14, anchor)
    when "monthly" then Period.new(date.beginning_of_month, date.end_of_month)
    when "quarterly" then Period.new(date.beginning_of_quarter, date.end_of_quarter)
    when "annually" then Period.new(date.beginning_of_year, date.end_of_year)
    when "custom" then interval.to_i.positive? ? rolling(date, interval.to_i, anchor) : nil
    end
  end

  def self.rolling(date, length, anchor)
    anchor ||= EPOCH
    start = anchor + ((date - anchor).to_i.div(length) * length)
    Period.new(start, start + (length - 1))
  end
  private_class_method :rolling

  # nil when the template task has no due offset.
  def self.due_on(template_task, period)
    return nil unless template_task.due_offset?

    anchor = template_task.due_offset_from == "period_end" ? period.end_on : period.start_on
    value = template_task.due_offset_value
    template_task.due_offset_unit == "business_days" ? add_business_days(anchor, value) : anchor + value
  end

  def self.add_business_days(date, count)
    step = count.negative? ? -1 : 1
    remaining = count.abs
    cursor = date
    while remaining.positive?
      cursor += step
      remaining -= 1 if business_day?(cursor)
    end
    cursor
  end

  def self.business_day?(date)
    return false if date.saturday? || date.sunday?
    return true unless BusinessCalendar::SUPPORTED_YEARS.include?(date.year)

    !BusinessCalendar.holiday?(date, jurisdiction: :guam)
  end

  # Whether following graph (id => dependency IDs) from start_ids reaches
  # target: a dependency cycle when target is the row being saved.
  def self.reaches?(graph, start_ids, target)
    seen = Set.new
    queue = Array(start_ids).dup
    while (id = queue.shift)
      return true if id == target
      next unless seen.add?(id)

      queue.concat(Array(graph[id]))
    end
    false
  end

  # Template task IDs ordered so each comes after its dependencies.
  def self.dependency_order(graph)
    ordered = []
    visiting = Set.new
    visit = lambda do |id|
      return if ordered.include?(id) || !graph.key?(id)
      raise ArgumentError, "Dependencies form a cycle" unless visiting.add?(id)

      graph.fetch(id).each { |dependency| visit.call(dependency) }
      ordered << id
    end
    graph.each_key { |id| visit.call(id) }
    ordered
  end
end
