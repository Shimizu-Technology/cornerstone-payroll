# frozen_string_literal: true

# Whether a signed-in employee has agreed to the Employee App Terms and Privacy
# Notice in effect now, and recording that they have. Sign-up, claim and
# reactivation record acceptance in their own audit rows; after a new version
# takes effect, the employee app asks once more at the next sign-in and this
# records the answer as employee_links#terms_accepted. Every acceptance stays
# in audit_logs: which version, when, and which login.
module EmployeeTermsAcceptance
  ACTION = "terms_accepted"
  ACTIONS = EmployeeAppStatusReport::TERMS_ACTIONS

  module_function

  def accepted_version(link)
    AuditLog.where(company_id: link.company_id, record_type: EmployeeLinks::AUDIT_RECORD_TYPE, record_id: link.id, action: ACTIONS)
      .where("jsonb_exists(audit_logs.metadata, 'terms_version')")
      .order(created_at: :desc, id: :desc).pick(Arel.sql("audit_logs.metadata ->> 'terms_version'"))
  end

  # nil when no terms are published yet, so nothing is asked.
  def status(link)
    terms = EmployeeTermsVersion.current
    return nil unless terms

    previous_version = accepted_version(link)
    accepted = previous_version == terms.version
    { version: terms.version, title: EmployeeTermsVersion::TITLE, terms_url: terms.terms_url,
      privacy_url: terms.privacy_url, accepted: accepted,
      changed_documents: accepted ? [] : changed_documents(terms, previous_version) }
  end

  def changed_documents(current_terms, previous_version)
    return [] if previous_version.blank?

    previous = EmployeeTermsVersion.find_by(version: previous_version)
    return [] unless previous

    changed = []
    changed << "terms" if previous.terms_url != current_terms.terms_url
    changed << "privacy" if previous.privacy_url != current_terms.privacy_url
    changed
  end

  # Returns :accepted, or :terms_updated when the version agreed to is no
  # longer the one in effect.
  def accept!(link, user:, version:, request:)
    terms = EmployeeTermsVersion.current
    return :terms_updated unless terms && version.is_a?(String) && version == terms.version
    return :accepted if accepted_version(link) == terms.version

    EmployeeLinks.audit!(link, ACTION, user: user, request: request, metadata: { terms_version: terms.version })
    :accepted
  end
end
