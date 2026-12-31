# frozen_string_literal: true

# The client namespace is for client-role users only. Staff work through the
# admin namespace, so their edits are validated and audited as staff actions
# (ROLE_PERMISSION_MATRIX: "staff users do not enter the client namespace").
#
# A client viewer (User#client_viewer?) is read-only: every write in the
# client namespace is refused here, in one place, whatever the controller.
# Two short lists are the only exceptions:
# - VIEWER_WRITES: read receipts (opening a document, reading a thread).
# - VIEWER_MESSAGE_WRITES: starting a conversation with the firm, answering
#   one, and writing about a payday (which does one or the other, and never
#   saves the pay period or links a pay run to it:
#   PayrollSubmissions::Actions#post_message!). Text only: a message naming a
#   file is refused. Closing, reopening and renaming a
#   conversation, uploading, and answering a file request stay refused, and so
#   does everything here for staff in View As or Sign in as.
# Notification settings (/api/v1/notification_settings) stay open to viewers
# by design: they are the viewer's own alert preferences, not a company
# change, and that route is outside the client namespace.
#
# The client portal is part of Portals & HR. While a company's plan is
# enforced without it, every client write is refused (403
# module_not_entitled); reads, read receipts and C-05 commit receipts stay
# open so the client keeps its history. Writes that take the company lock
# check the plan and the person's own access again inside it
# (client_portal_write_locks).
module ClientPortalAccess
  extend ActiveSupport::Concern

  class CompanyWriteAccessChanged < StandardError; end

  VIEW_ONLY = "Your access is view-only. Ask your account manager for changes."
  VIEW_ONLY_NO_FILES = "Your login can send messages, but not files. A manager at your company can send the file."
  VIEWER_WRITES = %w[api/v1/client/documents#opened api/v1/client/portal_threads#mark_read].freeze
  VIEWER_MESSAGE_WRITES = %w[
    api/v1/client/portal_threads#create
    api/v1/client/portal_messages#create
    api/v1/client/payroll_submission_periods#messages
  ].freeze
  CLIENT_PORTAL_MODULE = "company.portals_and_hr"

  included do
    before_action :refuse_client_viewer_write!
    before_action :refuse_unentitled_client_portal_write!
    rescue_from ClientPortalAccess::CompanyWriteAccessChanged, UserCompanyAccessLocks::ClientAccessChanged do
      render json: { error: "This workspace is read-only or your access has changed." }, status: :forbidden
    end
  end

  private

  # Client form writes that predate ClientManagerPolicy (paper W-9 upload,
  # W-9 invite, paper W-4 entry) refuse View As and Clerk Sign in as with the
  # policy's own answer, whatever the release gate says, as the slice 3
  # review actions do. Returns true when it rendered the refusal.
  def refuse_impersonated_client_form_write!
    return false unless Current.impersonated_session?

    render json: { error: ClientManagerPolicy.refusal_message(:impersonated), code: "client_manager_impersonated" },
      status: :forbidden
    true
  end

  # Called after the company lock, matching the staff lock order.
  def revalidate_client_company_write_access!
    actor = User.lock.find_by(id: current_user.id)
    current_company.company_assignments.where(user_id: current_user.id).lock.load
    return actor if actor&.client? && !actor.client_viewer? &&
      actor.payroll_access_allowed?(deactivate_closed_practice: false) && actor.can_access_company?(current_company.id) &&
      !current_company.test_workspace_read_only?

    raise ClientPortalAccess::CompanyWriteAccessChanged
  end

  def refuse_client_viewer_write!
    return unless current_user&.client_viewer?
    return if read_or_receipt_request?

    error = VIEW_ONLY
    if viewer_message_request?
      return unless message_files_requested?

      error = VIEW_ONLY_NO_FILES
    end
    render json: { error: error, code: "client_view_only" }, status: :forbidden
  end

  # A viewer writing to the firm themselves. Staff signed in as a viewer (View
  # As, or Clerk's Sign in as) still can't write as them.
  def viewer_message_request?
    VIEWER_MESSAGE_WRITES.include?("#{controller_path}##{action_name}") && !Current.impersonated_session?
  end

  def message_files_requested?
    params[:document_ids].present? || params[:document_id].present?
  end

  # Left to the access checks when the user or company isn't resolved yet,
  # so this never answers for a company the user can't reach.
  def refuse_unentitled_client_portal_write!
    return if read_or_receipt_request?
    return unless current_user&.client? && current_company && current_user.can_access_company?(current_company.id)

    PlatformEntitlements.require_module!(current_company, CLIENT_PORTAL_MODULE)
  end

  # The canonical company lock chain for a client portal write, taking
  # Organization FOR SHARE so a concurrent entitlement write either commits
  # first (and is seen here) or waits for this one.
  def client_portal_write_locks(company, expected_organization_id:, company_lock: true)
    ModuleSwitch.with_open_locks(company, [], expected_organization_id: expected_organization_id,
      organization_lock: "FOR SHARE", company_lock: company_lock) do |locks|
      PlatformEntitlements.require_module!(locks[:company], CLIENT_PORTAL_MODULE)
      UserCompanyAccessLocks.recheck_client!(user: current_user, company: locks[:company])
      yield locks
    end
  end

  def read_or_receipt_request?
    request.get? || request.head? || VIEWER_WRITES.include?("#{controller_path}##{action_name}")
  end

  def require_client_portal_access!
    return if current_user&.client?

    render json: { error: "Client portal access required" }, status: :forbidden
  end
end
