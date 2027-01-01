# frozen_string_literal: true

class AddLetterDetailsToTaxReturns < ActiveRecord::Migration[8.1]
  CHECKS = {
    "tax_returns_letter_agency_check" => "letter_agency IN ('guam_drt', 'irs', 'ssa', 'other', 'both')",
    "tax_returns_letter_subject_check" => "letter_subject IS NULL OR char_length(btrim(letter_subject)) > 0",
    "tax_returns_letter_printed_on_check" => "letter_printed_on BETWEEN DATE '1990-01-01' AND DATE '2100-12-31'",
    "tax_returns_letter_details_only_on_notices" =>
      "return_type = 'notice' OR (letter_subject IS NULL AND letter_printed_on IS NULL AND letter_agency IS NULL)"
  }.freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :tax_returns, :letter_subject, :string, limit: 200
    add_column :tax_returns, :letter_printed_on, :date
    add_column :tax_returns, :letter_agency, :string, limit: 8
    CHECKS.each do |name, condition|
      add_check_constraint :tax_returns, condition, name: name, validate: false
    end
    CHECKS.each_key { |name| validate_check_constraint :tax_returns, name: name }
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    CHECKS.each_key { |name| remove_check_constraint :tax_returns, name: name }
    remove_columns :tax_returns, :letter_subject, :letter_printed_on, :letter_agency
  end
end
