# frozen_string_literal: true

# Fails any request spec whose employee answer carries a full Social Security
# number or EIN. Only POST .../reveal_tax_id, which records who looked, may send
# one. It reads every JSON answer under /employees in the staff and client APIs,
# so a new field or action is covered without its own example.
module FullTaxIdGuard
  EMPLOYEE_PATH = %r{\A/api/v1/(?:admin|client)/employees(?:/|\z)}
  TAX_ID_KEY = /(?:\A|_)(?:ssn|ein|tin|tax_id)(?:_|\z)/
  FORMATTED = /(?<!\d)(?:\d{3}-\d{2}-\d{4}|\d{2}-\d{7})(?!\d)/
  # Staff can type anything in an address line, including an old identifier that isn't a saved tax ID.
  TYPED_TEXT_KEY = /\A(?:ssa_)?address_line[12]\z/

  # The places ("data.ssn") a full number appears, never the number itself.
  def self.leaks(value, key: nil, at: [])
    case value
    when Hash then value.flat_map { |name, child| leaks(child, key: name.to_s, at: at + [ name ]) }
    when Array then value.each_with_index.flat_map { |child, index| leaks(child, key: key, at: at + [ index ]) }
    when String, Integer then full_number?(key.to_s, value.to_s) ? [ at.join(".") ] : []
    else []
    end
  end

  def self.full_number?(key, text)
    return true if key.match?(TAX_ID_KEY) && (text.gsub(/\D/, "").length == 9 || text.match?(/(?<!\d)\d{9}(?!\d)/))

    text.match?(FORMATTED) && !key.match?(TYPED_TEXT_KEY)
  end

  def process(...)
    super.tap do
      path = request&.path.to_s
      next unless path.match?(EMPLOYEE_PATH) && !(request.post? && path.end_with?("/reveal_tax_id")) && response&.media_type == "application/json"

      found = FullTaxIdGuard.leaks(JSON.parse(response.body.presence || "{}"))
      next if found.empty?

      RSpec::Expectations.fail_with("#{request.request_method} #{path} sent a full tax ID at #{found.uniq.join(', ')}. " \
        "Employee answers carry the last four only; staff see the rest through POST employees/:id/reveal_tax_id.")
    end
  end
end

ActionDispatch::Integration::Session.prepend(FullTaxIdGuard)
