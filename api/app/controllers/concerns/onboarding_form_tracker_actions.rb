# frozen_string_literal: true

# The forms tracker (onboarding spec v6 §3, §4), shared by the staff and
# client APIs. Staff see every company they can open; client managers see and
# run their own companies without Cornerstone; client viewers see names, the
# form, its status and due date, and every write answers 403.
#
# A bulk send needs the sender's own fresh second factor. Approval of what
# comes back stays staff-only and isn't here.
module OnboardingFormTrackerActions
  extend ActiveSupport::Concern
  include RecentVerification

  REQUEST_KEY = /\A[A-Za-z0-9-]{16,64}\z/
  # Every action that writes, or previews a write. Refused under "Sign in as"
  # and in a view-only support session.
  WRITE_ACTIONS = %i[preview start_batch cancel_batch w4_invite paper_search update_settings].freeze

  included do
    before_action :disable_tracker_caching
    before_action :check_tracker_company
    before_action :refuse_impersonated_session!, only: WRITE_ACTIONS
    before_action :refuse_viewer!, only: %i[batch blank_forms]
    before_action :require_batch_step_up!, only: :start_batch

    rescue_from ActiveRecord::RecordNotFound do
      render json: { error: "Not found in this company." }, status: :not_found
    end
    rescue_from EmployeeLinks::Forbidden do |error|
      render json: { error: error.message }, status: :forbidden
    end
    rescue_from ActiveRecord::ReadOnlyError do
      render json: { error: "Not available in a view-only support session." }, status: :forbidden
    end
    rescue_from OnboardingForms::W4Invite::Refused, OnboardingForms::Batch::Refused, OnboardingForms::PaperSearch::Refused,
      OnboardingForms::BlankFormsPdf::Unavailable, EmployeeLinks::Error do |error|
      render json: { error: EmployeeLinks::AppUrl.client_message_for(error.message, current_user) }, status: :unprocessable_content
    end
  end

  def show
    tracker = OnboardingForms::Tracker.new(current_company, staff: current_user.staff_member?)
    # Viewers never see a batch, and their reads never write (spec v6 §3.5).
    latest = OnboardingForms::Batch.latest(current_company) unless viewer?
    OnboardingForms::Batch.nudge!(latest) if latest && !impersonated?
    # A mixed send runs a W-4 batch, then a W-9 batch. Keep the other form's latest batch on the page too, so its
    # failed, skipped and left-out rows stay visible after the next batch starts. One batch runs at a time, so
    # this one is never the running one.
    other = OnboardingForms::Batch.latest(current_company, form_kind: latest.form_kind == "w9" ? "w4" : "w9") if latest
    render json: { data: tracker_payload(tracker, latest&.reload, other) }
  end

  def preview
    plan = OnboardingForms::Batch.preview(company: current_company, actor: current_user, employee_ids: params[:employee_ids],
      form_kind: batch_form_kind)
    render json: { data: plan.merge(recipients: plan[:recipients].map(&:to_h), excluded: plan[:excluded].map(&:to_h)) }
  end

  def start_batch
    key = params[:request_key]
    raise OnboardingForms::Batch::Refused, "Refresh the page and try again." unless key.is_a?(String) && key.match?(REQUEST_KEY)

    skip_default_audit_log!
    batch, replayed = OnboardingForms::Batch.start!(company: current_company, actor: current_user,
      employee_ids: params[:employee_ids], request_key: key, request: request, form_kind: batch_form_kind,
      email_binding_confirmed: params[:email_binding_confirmed], confirmation_key: params[:confirmation_key])
    render json: { data: OnboardingForms::Batch.payload(batch, for_staff: staff?) }, status: replayed ? :ok : :accepted
  end

  def batch
    record = OnboardingFormBatch.where(company_id: current_company.id).find(params[:batch_id])
    OnboardingForms::Batch.nudge!(record) unless impersonated?
    render json: { data: OnboardingForms::Batch.payload(record.reload, for_staff: staff?) }
  end

  def cancel_batch
    record = OnboardingFormBatch.where(company_id: current_company.id).find(params[:batch_id])
    skip_default_audit_log!
    record = OnboardingForms::Batch.cancel!(batch: record, actor: current_user, request: request)
    render json: { data: OnboardingForms::Batch.payload(record, for_staff: staff?) }
  end

  def w4_invite
    employee = current_company.employees.find(params[:employee_id])
    skip_default_audit_log!
    result = OnboardingForms::W4Invite.call(employee: employee, actor: current_user, request: request)
    render json: { data: { employee_id: employee.id, status: result.send_record.status, email_status: result.email_status,
      channel: result.send_record.channel } }
  end

  def paper_search
    employee = current_company.employees.find(params[:employee_id])
    skip_default_audit_log!
    search = OnboardingForms::PaperSearch.record!(employee: employee, actor: current_user, form_kind: params[:form_kind],
      reason: params[:reason], request: request)
    render json: { data: search_payload(search) }, status: :created
  end

  def update_settings
    skip_default_audit_log!
    setting = OnboardingForms::Settings.update!(company: current_company, actor: current_user,
      redo_all: params[:redo_all], request: request)
    render json: { data: setting_payload(setting) }
  end

  def blank_forms
    ids = params[:employee_ids].to_s.split(",").map(&:strip).select { |id| id.match?(/\A[1-9]\d{0,17}\z/) }.map(&:to_i).uniq
    records = current_company.employees.where(id: ids).index_by(&:id)
    employees = ids.filter_map { |id| records[id] }
    pdf = OnboardingForms::BlankFormsPdf.render(company: current_company, employees: employees, form_kind: params[:form])
    send_data pdf, filename: OnboardingForms::BlankFormsPdf.filename(params[:form]), type: "application/pdf", disposition: "attachment"
  end

  private

  # "w4" unless the request asks for a W-9 batch; anything else is refused.
  def batch_form_kind
    kind = params[:form_kind].presence || "w4"
    raise OnboardingForms::Batch::Refused, "Choose W-4 or W-9 invites." unless %w[w4 w9].include?(kind)

    kind
  end

  def require_batch_step_up!
    require_direct_second_factor_verification!(
      impersonation_error: "Exit Sign in as before sending invites in bulk.",
      enrollment_message: "Set up two-step sign-in on your own account before sending invites in bulk."
    )
  end

  def refuse_impersonated_session!
    return unless impersonated?

    message = Current.view_as_grant ? "Not available in a view-only support session." : OnboardingForms::Guard::IMPERSONATION_MESSAGE
    render json: { code: "view_as_read_only", error: message }, status: :forbidden
  end

  def refuse_viewer!
    return unless viewer?

    render json: { error: "Read-only access shows names, forms and statuses only." }, status: :forbidden
  end

  def impersonated?
    Current.impersonated_session?
  end

  def disable_tracker_caching
    response.headers["Cache-Control"] = "private, no-store"
  end

  def check_tracker_company
    return if current_company && (params[:company_id].nil? || params[:company_id] == current_company.id.to_s)

    render json: { error: "Company not found." }, status: :not_found
  end

  def staff?
    current_user.staff_member?
  end

  def viewer?
    current_user.client? && current_user.client_viewer?
  end

  REVIEW_FORMS = {
    w4: { switch: W4PaperEntryService::KEY, action: :review_w4 },
    w9: { switch: W9Digital::KEY, action: :review_w9 }
  }.freeze

  # The same checks as the review controllers' index and show. Staff:
  # Admin::W4ReviewsController / Admin::W9ReviewsController (the form's
  # switch and payroll operations), never under Sign in as. Client managers:
  # ClientFormReviewAccess (the form's switch, then ClientManagerPolicy, which
  # covers the release gate, the client portal, practice copies, View As and
  # the per-form manager setting). Viewers never review.
  def can_review?(form)
    rule = REVIEW_FORMS.fetch(form)
    return false if viewer? || impersonated?
    return false unless ModuleSwitch.on?(current_company, rule[:switch])
    return ClientManagerPolicy.allowed?(current_user, rule[:action], company: current_company) if current_user.client?

    StaffRolePolicy.allowed?(current_user, :payroll_operations)
  end

  def can_send?
    !viewer? && !impersonated? && EmployeeLinks.manage_invitations_allowed?(current_user, current_company)
  end

  # Bulk W-9 invites: the same senders, who may also send a Form W-9 invite.
  def can_send_w9?
    can_send? && W9InviteService.inviter_allowed?(current_user, current_company)
  end

  def tracker_payload(tracker, latest, other = nil)
    rows = tracker.rows
    setting = tracker.setting
    w4_link_enabled = OnboardingForms::W4Delivery.link_enabled?(current_company, setting: setting)
    {
      company_id: current_company.id,
      rows: rows.map { |row| row_payload(row, tracker) },
      counts: viewer? ? viewer_counts(rows) : counts(rows),
      setting: setting_payload(setting),
      batch: latest && OnboardingForms::Batch.payload(latest, for_staff: staff?),
      other_batch: other && OnboardingForms::Batch.payload(other, for_staff: staff?),
      app_enabled: tracker.app_enabled?,
      # A worker can sign a W-4 online in the app, or on an emailed W-4 link
      # (docs/design/LOGIN_FREE_W4_LINK_2026-12-22.md §3), which needs no app.
      online_w4_open: OnboardingForms::W4Request.online_open?(current_company) || w4_link_enabled,
      w4_link_enabled: w4_link_enabled,
      w4_form_year: OnboardingForms::W4Request.offered_year,
      max_batch_size: OnboardingForms::Batch::MAX_SIZE,
      # Viewers can't send, so they don't get the company's sending volume.
      daily_remaining: (OnboardingForms::Batch.daily_remaining(current_company) unless viewer?),
      daily_remaining_w9: (OnboardingForms::W9Batch.daily_remaining(current_company) unless viewer?),
      # Why W-9 invites can't go out from here now (digital W-9 off, or its
      # wording not approved), or nil.
      w9_unavailable: (OnboardingForms::W9Batch.unavailable_reason(current_company) unless viewer?),
      permissions: {
        view_only: viewer? || impersonated?,
        can_send: can_send?,
        can_send_w9: can_send_w9?,
        can_record_search: can_send?,
        can_change_setting: can_send?,
        can_print_codes: !impersonated? && EmployeeLinks.staff_management_allowed?(current_user, current_company),
        # Whether the W-4 and W-9 review screens will open for this person, so
        # a row's Review button never leads to a 403 or 404.
        can_review_w4: can_review?(:w4),
        can_review_w9: can_review?(:w9),
        staff: staff?
      }
    }.tap { |payload| payload.except!(:daily_remaining, :daily_remaining_w9, :w9_unavailable) if viewer? }
  end

  # Viewers get names, the form, its status and due date (spec v6 §3.5).
  def row_payload(row, tracker)
    base = { employee_id: row.employee.id, name: row.employee.display_name, form: row.form, status: row.status,
      status_label: row.status_label, due_on: row.due_on&.iso8601 }
    return base if viewer?

    base.merge(
      next_action: row.next_action, request_line: row.request_line, has_email: row.has_email,
      masked_email: (OnboardingForms::Batch.mask_email(row.employee.email) if row.has_email),
      app_state: row.app_state, no_email: row.no_email_pile, never_received: row.never_received,
      redo_needed: row.redo_needed, send_block: row.send_block, open_request_on: row.open_request&.iso8601,
      awaiting_worker: row.awaiting_worker, review_id: row.review_id, w4_turn: row.w4_turn,
      default_selected: row.default_selected, wording: row.wording, search: row.search && search_payload(row.search),
      w4_route: (tracker.w4_route(row.employee) if row.form == "w4")
    )
  end

  # Viewers get counts they could work out from their own rows.
  def viewer_counts(rows)
    { w4: rows.count { |row| row.form == "w4" }, w9: rows.count { |row| row.form == "w9" },
      by_status: rows.group_by(&:status).transform_values(&:size), missing: rows.count(&:missing?),
      no_email: 0, never_received: 0, never_received_searched: 0, redo_needed: 0, open_request: 0 }
  end

  def counts(rows)
    w4 = rows.select { |row| row.form == "w4" }
    w9 = rows.select { |row| row.form == "w9" }
    {
      w4: w4.size, w9: w9.size,
      by_status: rows.group_by(&:status).transform_values(&:size),
      missing: rows.count(&:missing?),
      no_email: rows.count(&:no_email_pile),
      never_received: w4.count(&:never_received),
      # Of those, the ones someone searched paper for and recorded "not found".
      # The rest (new hires, mostly) were never looked for.
      never_received_searched: w4.count { |row| row.never_received && row.search.present? },
      redo_needed: rows.count(&:redo_needed),
      # Only requests still waiting on the worker: not ones answered, closed, or on file.
      open_request: rows.count(&:awaiting_worker)
    }
  end

  def search_payload(search)
    { id: search.id, form_kind: search.form_kind, outcome: search.outcome, reason: search.reason,
      recorded_at: search.recorded_at.iso8601,
      recorded_by: staff? || !search.recorded_by_staff ? search.recorded_by.name : current_company.payroll_firm_name.upcase_first }
  end

  def setting_payload(setting)
    { redo_all: setting.redo_all?, redo_all_since: setting.redo_all_since&.iso8601 }
  end
end
