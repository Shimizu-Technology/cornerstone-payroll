# frozen_string_literal: true

module TaxMigration
  # Names a cornerstone-tax user for historical attribution (#994), read from
  # the source users table. The importers copy it into legacy_*_name columns
  # whether or not LegacyUsers bound the user to a Payroll login (#995).
  class LegacyActors
    NAME_LIMIT = 200
    EMAIL_LIMIT = 320

    def initialize(source)
      @source = source
    end

    # "First Last", else the email, else "Former user #id"; nil without a user.
    def name(user_id)
      user = @source.find("users", user_id)
      return nil unless user

      [ user["first_name"], user["last_name"] ].map { |part| part.to_s.squish }.compact_blank.join(" ").presence&.first(NAME_LIMIT) ||
        email(user_id)&.first(NAME_LIMIT) || "Former user ##{Integer(user['id'])}"
    end

    def email(user_id)
      @source.find("users", user_id)&.dig("email").to_s.strip.presence&.first(EMAIL_LIMIT)
    end

    def staff?(user_id)
      %w[admin employee].include?(@source.find("users", user_id)&.dig("role"))
    end
  end
end
