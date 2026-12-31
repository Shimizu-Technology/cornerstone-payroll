# frozen_string_literal: true

# The firm's own §7216 consent forms, for recording a consent a client signed
# on paper (p2.57). Staff pick what the client agreed to; the version and
# wording come from the firm's template, so nobody retypes a legal form.
#
# An option is one version of one form: every published or superseded template
# of the organization, and the wording the app came with, which is what the
# firm's portal shows until it publishes its own. A draft is never offered.
module TaxReturnConsentForms
  module_function

  # [{ purpose_key, version, title, expiry_days, in_use_from, in_use_until,
  #    builtin }], the form in use first, for each purpose.
  def options(organization)
    TaxComplianceTemplate::CONSENT_KEYS.flat_map do |key|
      versions(organization, key).map do |template|
        { purpose_key: key, version: template.version, title: template.title, expiry_days: template.default_expiry_days,
          in_use_from: template.effective_at&.iso8601, in_use_until: template.superseded_at&.iso8601,
          builtin: !template.persisted? }
      end
    end
  end

  def find(organization, purpose_key, version)
    return unless TaxComplianceTemplate::CONSENT_KEYS.include?(purpose_key.to_s)

    versions(organization, purpose_key.to_s).find { |template| template.version == version.to_s }
  end

  def versions(organization, purpose_key)
    published = TaxComplianceTemplate.for_organization(organization).where(template_key: purpose_key).where.not(status: "draft")
      .order(effective_at: :desc, id: :desc).to_a
    builtin = TaxComplianceTemplate.builtin_default_for(organization: organization, template_key: purpose_key)
    in_use, earlier = published.partition(&:active?)
    (in_use + earlier + [ builtin ]).uniq(&:version)
  end
end
