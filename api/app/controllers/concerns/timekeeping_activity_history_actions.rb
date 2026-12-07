# frozen_string_literal: true

# The timekeeping activity history page and its CSV download (#883), for the
# staff and the time supervisor controllers. The CSV is the same filtered
# view as the page, up to Timekeeping::ActivityHistory::CSV_LIMIT events.
module TimekeepingActivityHistoryActions
  extend ActiveSupport::Concern
  include TimekeepingWorkforceReportActions

  def index
    render json: activity_history.page(cursor: params[:cursor])
  end

  def export
    return if refuse_workforce_view_as!

    history = activity_history
    events = history.csv_rows
    data = history.csv(events)
    filters = activity_history_filters
    record_workforce_download!(
      action: "timekeeping_activity_history#export",
      label: "Activity history (CSV)",
      summary: "Activity history (CSV): #{filters[:from_date]} to #{filters[:to_date]}, #{events.size} events. Filters: #{history.filter_summary}",
      metadata: {
        "kind" => "activity_csv",
        "from_date" => filters[:from_date],
        "to_date" => filters[:to_date],
        "review_group_ids" => activity_history_access.group_ids,
        "event_count" => events.size
      }
    )
    send_data data, filename: history.csv_filename, type: "text/csv; charset=utf-8", disposition: "attachment"
  end

  private

  def activity_history_access
    @activity_history_access ||= workforce_access!
  end

  def activity_history
    @activity_history ||= Timekeeping::ActivityHistory.new(access: activity_history_access, filters: activity_history_filters)
  end

  def activity_history_filters
    params.permit(:from_date, :to_date, :category, :actor_user_id, :employee_id, :review_group_id, :q).to_h.symbolize_keys
  end
end
