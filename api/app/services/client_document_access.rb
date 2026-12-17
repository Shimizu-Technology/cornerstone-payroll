# frozen_string_literal: true

# The one rule for which general documents a client portal user may know
# about. Every client path (lists, search, counts, files, messages, live
# updates, checklists, credentials, payroll files, notifications) asks here,
# so a hidden file is the same as a missing one everywhere.
#
# - A file staff marked staff-only is never shown.
# - The only client user who sees an Identity file is the one who uploaded it,
#   whatever the company's setting says. Staff can't share one. Form I-9 scans
#   are never shown to client users; SignedFormUploadActions sees to that.
# - Onboarding and direct deposit files are shown only while the company's
#   "Sensitive documents visible to client users" setting is on.
# - A client user still sees a file they uploaded themselves.
#
# With no user (an alert or file meant for everyone at the client), nothing
# counts as their own. Staff reads don't come through here.
class ClientDocumentAccess
  ALWAYS_PRIVATE_CATEGORIES = %w[identity].freeze
  SETTING_PRIVATE_CATEGORIES = %w[employee_onboarding direct_deposit].freeze
  PRIVATE_CATEGORIES = (ALWAYS_PRIVATE_CATEGORIES + SETTING_PRIVATE_CATEGORIES).freeze

  IDENTITY_REASON = "Identity files can't be shared with client users."
  SETTING_REASON = "This company's operating profile hides onboarding and direct deposit files from client users."

  def initialize(company:, user: nil)
    raise ArgumentError, "company is required" unless company

    @company = company
    @user = user if user&.client?
  end

  # Why staff can't share this category with the client, or nil if they can.
  def private_reason(category)
    return IDENTITY_REASON if ALWAYS_PRIVATE_CATEGORIES.include?(category)

    SETTING_REASON if private_categories.include?(category)
  end

  def sensitive_documents_visible?
    private_categories == ALWAYS_PRIVATE_CATEGORIES
  end

  # Narrows a ClientDocument relation to what this user may see.
  def scope(relation = ClientDocument.all)
    shared = relation.where(company_id: @company.id).client_visible
    open = shared.where.not(category: private_categories)
    return open unless @user

    open.or(shared.where(uploaded_by_id: @user.id, shared_by_staff: false))
  end

  # The same rule for a document that is already loaded.
  def visible?(document)
    return false unless document && document.company_id == @company.id && document.visible_to_client?
    return true unless private_categories.include?(document.category)

    @user.present? && document.uploaded_by_id == @user.id && !document.shared_by_staff?
  end

  private

  def private_categories
    @private_categories ||= if CompanyFeatures.for(@company).sensitive_documents_visible?
      ALWAYS_PRIVATE_CATEGORIES
    else
      PRIVATE_CATEGORIES
    end
  end
end
