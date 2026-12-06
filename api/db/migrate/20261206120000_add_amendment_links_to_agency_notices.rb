# frozen_string_literal: true

# M4.5 p1.11: optional same-company linkage from Employer Payroll Agency Notices
# to W-2c correction batches and Form 941-X corrections via composite tenant FKs.
class AddAmendmentLinksToAgencyNotices < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :agency_notices, :linked_w2c_batch_id, :bigint
    add_column :agency_notices, :linked_form_941x_id, :bigint

    add_index :agency_notices, %i[company_id linked_w2c_batch_id],
      where: "linked_w2c_batch_id IS NOT NULL",
      name: :idx_agency_notices_company_w2c_batch
    add_index :agency_notices, %i[company_id linked_form_941x_id],
      where: "linked_form_941x_id IS NOT NULL",
      name: :idx_agency_notices_company_form_941x

    add_foreign_key :agency_notices, :w2c_correction_batches,
      column: %i[linked_w2c_batch_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notices_w2c_batch_tenant,
      on_delete: :restrict
    add_foreign_key :agency_notices, :form_941x_corrections,
      column: %i[linked_form_941x_id company_id],
      primary_key: %i[id company_id],
      name: :fk_agency_notices_form_941x_tenant,
      on_delete: :restrict
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE agency_notices IN ACCESS EXCLUSIVE MODE"

    if connection.select_value("SELECT EXISTS (SELECT 1 FROM agency_notices WHERE linked_w2c_batch_id IS NOT NULL OR linked_form_941x_id IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Agency notice amendment links must be retained. Turn off the module switch and roll back application code instead."
    end

    remove_foreign_key :agency_notices, name: :fk_agency_notices_form_941x_tenant
    remove_foreign_key :agency_notices, name: :fk_agency_notices_w2c_batch_tenant
    remove_index :agency_notices, name: :idx_agency_notices_company_form_941x
    remove_index :agency_notices, name: :idx_agency_notices_company_w2c_batch
    remove_column :agency_notices, :linked_form_941x_id
    remove_column :agency_notices, :linked_w2c_batch_id
  end
end
