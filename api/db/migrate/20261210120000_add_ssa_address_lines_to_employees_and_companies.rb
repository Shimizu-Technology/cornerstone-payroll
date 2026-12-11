# frozen_string_literal: true

# Optional "Address for SSA filing" street lines. The W-2 e-file (SSA EFW2)
# allows 22 characters per address line; when a stored line still does not fit
# after USPS abbreviation, staff enter a short line here. Only the e-file reads
# them. The stored address and every printed form are unchanged.
#
# Columns on existing tables only. No new table, so the RLS table count is
# unchanged; employees and companies keep their existing policies.
class AddSsaAddressLinesToEmployeesAndCompanies < ActiveRecord::Migration[8.1]
  def change
    add_column :employees, :ssa_address_line1, :string
    add_column :employees, :ssa_address_line2, :string
    add_column :companies, :ssa_address_line1, :string
    add_column :companies, :ssa_address_line2, :string
  end
end
