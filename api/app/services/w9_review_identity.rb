# frozen_string_literal: true

module W9ReviewIdentity
  NAME_FIELDS = %i[first_name middle_name last_name name_suffix].freeze
  PAPER_PROFILE_PURPOSE = "w9-paper-profile-confirmation"
  SUFFIXES = %w[JR SR II III IV V VI].freeze

  module_function

  def proposed_name(employee, submission)
    return unless submission.tin_type.in?(%w[ssn itin ein]) && submission.payload["line3a_tax_classification"] == "individual_sole_proprietor"
    return if normalize(employee.legal_name) == normalize(submission.payload["line1_name"])

    employee.slice(*NAME_FIELDS)
  end

  def confirmed_name!(values, line1)
    name = values.to_h.symbolize_keys.slice(*NAME_FIELDS).transform_values { |value| value.to_s.squish.presence }
    name[:name_suffix] = name[:name_suffix].to_s.upcase.delete(".").presence
    if name[:first_name].blank? || name[:last_name].blank? ||
        (name[:name_suffix] && !SUFFIXES.include?(name[:name_suffix])) ||
        SUFFIXES.include?(name[:last_name].split.last.upcase.delete("."))
      raise W9ReviewDecision::Invalid, "Confirm the first and last names, and put any suffix in its own field."
    end
    unless normalize(NAME_FIELDS.map { |field| name[field] }.compact.join(" ")) == normalize(line1)
      raise W9ReviewDecision::Invalid, "The confirmed name fields must match Line 1 of the signed W-9."
    end

    name
  end

  def normalize(name)
    name.to_s.squish.downcase.sub(/[\s,]+(#{SUFFIXES.join('|')})\.?\z/i, ' \1')
  end

  def paper_profile(employee)
    tin = employee.form_1099_tin
    payee = (employee.business_contractor? && employee.business_name.presence) || employee.legal_name
    address = employee.full_address
    key = Rails.application.key_generator.generate_key(PAPER_PROFILE_PURPOSE, 32)
    {
      name: payee,
      masked_tin: tin && W9TinFingerprint.mask_tin(tin[:type].downcase, tin[:digits].last(4)),
      address: address,
      version: OpenSSL::HMAC.hexdigest("SHA256", key, JSON.generate([ employee.id, payee, address, tin ]))
    }
  end
end
