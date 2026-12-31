# frozen_string_literal: true

# The Employees page's "Last paid" and "Not paid in 60 days", for the firm's
# list and the client portal's. Only that page asks (include_last_paid), so
# pickers, the pay-run worksheet and Contact details skip the extra reads.
module EmployeeLastPaidList
  private

  def last_paid_requested?
    !EmployeeContactProjection.requested?(params) &&
      (ActiveModel::Type::Boolean.new.cast(params[:include_last_paid]) == true || not_paid_recently_filter?)
  end

  def not_paid_recently_filter?
    ActiveModel::Type::Boolean.new.cast(params[:not_paid_recently]) == true
  end

  # The people the filter lists, and its count: the same scope for both. It
  # picks its own statuses, so the page's status choice doesn't change it.
  def not_paid_recently(employees)
    EmployeeLastPaid.not_paid_recently(apply_filters(employees, any_status: true), company_id: current_company_id)
  end

  def load_last_paid_dates(employees)
    @last_paid_dates = EmployeeLastPaid.dates(company_id: current_company_id, employee_ids: employees.map(&:id))
  end

  # A list row carries the date only where the list asked for it. One person's
  # page always does.
  def last_paid_field(employee)
    return { "last_paid_on" => EmployeeLastPaid.on(employee)&.iso8601 } unless @listing
    return {} unless @last_paid_dates

    { "last_paid_on" => @last_paid_dates[employee.id]&.iso8601 }
  end
end
