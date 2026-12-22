# frozen_string_literal: true

# A worker's tax form in the app is a W-2GU or, for a 1099 contractor, a
# 1099-NEC Copy B. Every existing tax form row is a W-2GU. One worker can
# have both in a year (reclassified mid-year), so each form keeps its own
# revisions.
class AddTaxFormToEmployeeDocuments < ActiveRecord::Migration[8.1]
  OLD_INDEX = "idx_on_employee_id_tax_year_revision_dbe51f3d5c"
  NEW_INDEX = "idx_employee_documents_tax_form_revision"

  def up
    add_column :employee_documents, :tax_form, :string
    execute "UPDATE employee_documents SET tax_form = 'w2gu' WHERE tax_year IS NOT NULL"
    add_check_constraint :employee_documents,
      "(tax_year IS NULL) = (tax_form IS NULL) AND (tax_form IS NULL OR tax_form IN ('w2gu', 'form_1099_nec'))",
      name: "employee_documents_tax_form"
    add_index :employee_documents, %i[employee_id tax_year tax_form revision], unique: true,
      where: "tax_year IS NOT NULL", name: NEW_INDEX
    remove_index :employee_documents, name: OLD_INDEX

    remove_check_constraint :employee_document_notices, name: "employee_document_notices_kind"
    add_check_constraint :employee_document_notices,
      "kind IN ('w2gu_available', 'pay_stub_corrected', 'form_1099_nec_available')", name: "employee_document_notices_kind"
  end

  def down
    remove_check_constraint :employee_document_notices, name: "employee_document_notices_kind"
    add_check_constraint :employee_document_notices,
      "kind IN ('w2gu_available', 'pay_stub_corrected')", name: "employee_document_notices_kind"

    add_index :employee_documents, %i[employee_id tax_year revision], unique: true, where: "tax_year IS NOT NULL", name: OLD_INDEX
    remove_index :employee_documents, name: NEW_INDEX
    remove_check_constraint :employee_documents, name: "employee_documents_tax_form"
    remove_column :employee_documents, :tax_form
  end
end
