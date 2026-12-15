# frozen_string_literal: true

# The pay-period work summary (p2.04) as JSON, CSV or PDF. All three come
# from one Timekeeping::WorkSummary payload, never cached, and each download
# is audited with its period and total.
module WorkSummaryResponses
  extend ActiveSupport::Concern

  private

  def render_work_summary(summary)
    no_store_work_summary!
    render json: summary.payload(period_key: work_summary_period_param)
  end

  def send_work_summary(summary, format, audit:)
    no_store_work_summary!
    payload = summary.payload(period_key: work_summary_period_param)
    export = format == "csv" ? Timekeeping::WorkSummary::CsvExport.new(payload) : Timekeeping::WorkSummary::Pdf.new(payload)
    bytes = export.generate
    audit.call(
      action: "timekeeping_work_summary_downloaded",
      metadata: { format: format, period: payload.dig("period", "key"), total_minutes: payload.dig("totals", "minutes") }
    )
    skip_default_audit_log!
    response.headers["X-Content-Type-Options"] = "nosniff"
    type = format == "csv" ? "text/csv; charset=utf-8" : "application/pdf"
    send_data bytes, filename: export.filename, type: type, disposition: "attachment"
  end

  # Absent means the period covering today; anything else must be a listed period's key.
  def work_summary_period_param
    params[:period]
  end

  def no_store_work_summary!
    response.headers["Cache-Control"] = "private, no-store"
  end

  def render_work_summary_error(error)
    render json: { code: error.code, error: error.message }, status: error.status
  end
end
