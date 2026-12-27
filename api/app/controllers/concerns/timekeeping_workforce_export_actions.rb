# frozen_string_literal: true

# Workforce hours exports (#883) for the staff and the time supervisor
# controllers: a JSON preview and the four downloads, all built from one
# Timekeeping::WorkforceHoursExport payload for the requested scope.
module TimekeepingWorkforceExportActions
  extend ActiveSupport::Concern
  include TimekeepingWorkforceReportActions

  def show
    access = workforce_access!
    payload = workforce_export(access).payload
    render json: payload.merge(
      "audience" => access.audience.to_s,
      "formats" => Timekeeping::WorkforceHoursExport::FORMATS.map do |key|
        { "key" => key, "label" => Timekeeping::WorkforceHoursExport::FORMAT_LABELS.fetch(key) }
      end,
      "review_group_options" => access.available_groups.map { |group| { "id" => group.id, "name" => group.name } },
      "pay_periods" => workforce_pay_periods,
      "quick_pay_periods" => Timekeeping::WorkSummary.quick_pay_periods(current_company)
    )
  end

  def download
    # Authorize first, so a caller who may not read hours learns nothing
    # (not even which download kinds exist) from a validation error.
    access = workforce_access!
    kind = params[:kind].to_s
    unless Timekeeping::WorkforceHoursExport::FORMATS.include?(kind)
      raise Timekeeping::ShiftReview::ValidationError.new("invalid_export_kind", "Choose one of the listed downloads.")
    end

    payload = workforce_export(access).payload
    file = if kind.end_with?("_pdf")
      Timekeeping::WorkforceHoursExport::PdfFile.new(payload, kind: kind)
    else
      Timekeeping::WorkforceHoursExport::CsvFile.new(payload, kind: kind)
    end
    data = file.generate
    record_workforce_download!(**workforce_download_audit(kind, payload))
    send_data data, filename: file.filename, type: file.content_type, disposition: "attachment"
  end

  private

  def workforce_export(access)
    from_date, to_date = workforce_range
    Timekeeping::WorkforceHoursExport.new(
      company: current_company,
      review_groups: access.review_groups,
      include_unassigned: access.include_unassigned,
      from_date: from_date,
      to_date: to_date,
      employee_id: Timekeeping::WorkforceAccess.parse_optional_id(params[:employee_id], code: "invalid_employee", message: "Invalid worker.")
    )
  end

  def workforce_range
    Timekeeping::WorkforceAccess.parse_range!(params[:from_date], params[:to_date], max_days: Timekeeping::WorkforceHoursExport::MAX_RANGE_DAYS)
  end

  # Staff can pick a pay period; a time supervisor picks dates only.
  def workforce_pay_periods
    []
  end

  def workforce_download_audit(kind, payload)
    label = Timekeeping::WorkforceHoursExport::FORMAT_LABELS.fetch(kind)
    scope = payload.fetch("scope")
    totals = payload.fetch("totals")
    groups = scope["review_groups"].map { |group| group["name"] }
    groups << Timekeeping::WorkforceHoursExport::NO_GROUP_NAME if scope["unassigned_included"]
    groups = groups.join(", ")
    {
      action: "timekeeping_workforce_exports#download",
      label: label,
      summary: "#{label}: #{scope['from_date']} to #{scope['to_date']}, #{groups}; " \
               "#{totals['shift_count']} shifts, #{totals['worked_hours']} hours (reference #{payload['reference']})",
      metadata: {
        "kind" => kind,
        "from_date" => scope["from_date"],
        "to_date" => scope["to_date"],
        "review_group_ids" => scope["review_groups"].map { |group| group["id"] },
        "unassigned_included" => scope["unassigned_included"],
        "employee_id" => scope["employee_id"],
        "reference" => payload["reference"],
        "shift_count" => totals["shift_count"],
        "worked_seconds" => totals["worked_seconds"]
      }
    }
  end
end
