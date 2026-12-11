# frozen_string_literal: true

module TaxPortal
  # What an acting Tax Client Portal link may do (#984). Form 8821 and §7216
  # disclosure-consent links are view and download only: they never upload
  # documents or change preferences.
  module LinkPermissions
    VIEW_ONLY_AUTHORIZATION_BASES = %w[form_8821 sec_7216_disclosure_consent].freeze
    VIEW_ONLY_CODE = "portal_view_only_link"
    VIEW_ONLY_ERROR = "This access is view and download only."

    module_function

    def view_only?(link)
      VIEW_ONLY_AUTHORIZATION_BASES.include?(link.authorization_basis)
    end
  end
end
