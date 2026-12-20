# frozen_string_literal: true

# A view-only client user can't edit an employee, so nothing they open needs a
# date of birth. Client managers still get it where they edit it.
module ClientBirthDatePrivacy
  BIRTH_DATE_KEY = "date_of_birth"
  HIDDEN_BIRTH_DATE = "[REDACTED]"

  private

  def birth_dates_hidden? = current_user.client_viewer?

  # Hides birth dates anywhere inside a saved change. A blank stays blank, so
  # "added a date" still reads as a change.
  def hide_birth_dates(value)
    return value unless birth_dates_hidden?

    case value
    when Hash
      value.to_h { |key, nested| [ key, key.to_s == BIRTH_DATE_KEY ? nested.presence && HIDDEN_BIRTH_DATE : hide_birth_dates(nested) ] }
    when Array
      value.map { |nested| hide_birth_dates(nested) }
    else
      value
    end
  end
end
