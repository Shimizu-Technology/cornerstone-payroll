# frozen_string_literal: true

# The firm's own §7216 consent forms, for recording a consent a client signed
# on paper (p2.57). Staff pick what the client agreed to; the version and
# wording come from the firm's template, so nobody retypes a legal form.
#
# An option is one template, named by its id: a firm's own form may carry the
# same version as the built-in one and still say something else. Options are
# every published or superseded template of the organization, and the wording
# the app came with, which is what the firm's portal shows until it publishes
# its own. A draft is never offered.
module TaxReturnConsentForms
  # The id of the wording the app came with, which has no row of its own.
  BUILTIN_ID = "builtin"

  module_function

  # [{ id, purpose_key, version, title, expiry_days, in_use_from, in_use_until,
  #    builtin, body_text }], the form in use first, for each purpose. The
  # built-in wording was in use until the firm's first own form. body_text is
  # for comparing with the paper, its blanks named in brackets.
  def options(organization)
    TaxComplianceTemplate::CONSENT_KEYS.flat_map do |key|
      forms = templates(organization, key)
      first_own = forms.filter_map(&:effective_at).min
      forms.map do |template|
        builtin = !template.persisted?
        until_at = used_until(template, first_own)
        { id: builtin ? BUILTIN_ID : template.id.to_s, purpose_key: key, version: template.version, title: template.title,
          expiry_days: template.default_expiry_days, in_use_from: template.effective_at&.iso8601,
          in_use_until: until_at&.iso8601, builtin: builtin,
          body_text: template.body_text.gsub(/\{\{([a-z_]+)\}\}/) { "[#{Regexp.last_match(1).tr('_', ' ')}]" } }
      end
    end
  end

  def find(organization, purpose_key, id)
    return unless TaxComplianceTemplate::CONSENT_KEYS.include?(purpose_key.to_s)

    templates(organization, purpose_key.to_s).find { |template| (template.id || BUILTIN_ID).to_s == id.to_s }
  end

  # Whether more than one form was in use on the (Guam) day it was signed.
  # Then only the person holding the paper can say which one it is.
  def several_in_use?(organization, purpose_key, signed_at)
    return false unless signed_at && TaxComplianceTemplate::CONSENT_KEYS.include?(purpose_key.to_s)

    signed_on = PayrollBusinessClock.date_for(signed_at)
    forms = templates(organization, purpose_key.to_s)
    first_own = forms.filter_map(&:effective_at).min
    forms.many? do |template|
      until_at = used_until(template, first_own)
      !too_new?(template, signed_at) && (until_at.nil? || PayrollBusinessClock.date_for(until_at) >= signed_on)
    end
  end

  def used_until(template, first_own)
    template.persisted? ? template.superseded_at : first_own
  end

  # Whether the form came into use only after the (Guam) day it was signed.
  def too_new?(template, signed_at)
    return false unless template.effective_at && signed_at

    PayrollBusinessClock.date_for(template.effective_at) > PayrollBusinessClock.date_for(signed_at)
  end

  def templates(organization, purpose_key)
    published = TaxComplianceTemplate.for_organization(organization).where(template_key: purpose_key).where.not(status: "draft")
      .order(effective_at: :desc, id: :desc).to_a
    in_use, earlier = published.partition(&:active?)
    in_use + earlier + [ TaxComplianceTemplate.builtin_default_for(organization: organization, template_key: purpose_key) ]
  end
end
