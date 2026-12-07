# frozen_string_literal: true

# Cleans an email address pasted from a link or a mail app: surrounding
# spaces, angle brackets, a leading "mailto:" (any case) and a trailing
# "?subject=..." query. Case is kept; compare with DemoOutbound.normalize.
module EmailInput
  module_function

  def clean(value)
    return value unless value.is_a?(String)

    text = unwrap(value)
    if text.match?(/\Amailto:/i)
      # A mailto link escapes characters such as "+" and "@"; only printable
      # ASCII is decoded.
      text = unwrap(text.sub(/\Amailto:/i, "").gsub(/%(\h\h)/) do |escaped|
        code = ::Regexp.last_match(1).hex
        code.between?(0x21, 0x7e) ? code.chr : escaped
      end)
    end
    # The query starts after the domain, so a "?" before the "@" is kept.
    unwrap(text.sub(/(@[^?]*)\?.*\z/m, '\1'))
  end

  def unwrap(text)
    text.strip.delete_prefix("<").delete_suffix(">").strip
  end
end
