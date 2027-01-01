# frozen_string_literal: true

class AddLetterDetailsToTaxReturns < ActiveRecord::Migration[8.1]
  def change
    reversible do |direction|
      direction.up { execute "SET LOCAL lock_timeout = '5s'" }
      direction.down { execute "SET LOCAL lock_timeout = '5s'" }
    end
    add_column :tax_returns, :letter_subject, :string, limit: 200
    add_column :tax_returns, :letter_printed_on, :date
    add_column :tax_returns, :letter_agency, :string, limit: 8
    add_check_constraint :tax_returns,
      "letter_agency IN ('guam_drt', 'irs', 'ssa', 'other', 'both')", name: "tax_returns_letter_agency_check"
    add_check_constraint :tax_returns,
      "letter_subject IS NULL OR char_length(btrim(letter_subject)) > 0", name: "tax_returns_letter_subject_check"
    add_check_constraint :tax_returns,
      "letter_printed_on BETWEEN DATE '1990-01-01' AND DATE '2100-12-31'", name: "tax_returns_letter_printed_on_check"
    add_check_constraint :tax_returns,
      "return_type = 'notice' OR (letter_subject IS NULL AND letter_printed_on IS NULL AND letter_agency IS NULL)",
      name: "tax_returns_letter_details_only_on_notices"
  end
end
