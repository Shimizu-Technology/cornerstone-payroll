# frozen_string_literal: true

class AddBrandLogoVariantsToCompanies < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :companies, :brand_logo_variants, :jsonb, default: {}, null: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_column :companies, :brand_logo_variants
  end
end
