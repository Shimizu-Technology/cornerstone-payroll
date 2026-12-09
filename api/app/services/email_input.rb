# frozen_string_literal: true

# Cleans an email address pasted from a link or a mail app: surrounding
# spaces, angle brackets, a leading "mailto:" (any case) and a trailing
# "?subject=..." query. A "mailto:?to=..." link gives its "to" address.
# Anything that isn't one plain address is left for validation to reject.
# Case is kept; compare with DemoOutbound.normalize.
module EmailInput
  module_function

  def clean(value)
    return value unless value.is_a?(String)

    text = unwrap(value)
    return mailto_address(text.sub(/\Amailto:/i, "")) if text.match?(/\Amailto:/i)

    # The query starts after the domain, so a "?" before the "@" is kept.
    unwrap(text.sub(/(@[^?]*)\?.*\z/m, '\1'))
  end

  # The address part of a mailto link, or its "to" field when the address
  # part is empty ("mailto:?to=name@example.com").
  def mailto_address(body)
    address, query = body.split("?", 2)
    if address.to_s.strip.empty? && query
      field = query.split("&").map { |pair| pair.split("=", 2) }.find { |key, _| key.to_s.casecmp?("to") }
      address = field&.last.to_s
    end
    unwrap(decode(address.to_s))
  end

  # A mailto link escapes characters such as "+" and "@"; only printable
  # ASCII is decoded.
  def decode(text)
    text.gsub(/%(\h\h)/) do |escaped|
      code = ::Regexp.last_match(1).hex
      code.between?(0x21, 0x7e) ? code.chr : escaped
    end
  end

  def unwrap(text)
    text.strip.delete_prefix("<").delete_suffix(">").strip
  end
end
