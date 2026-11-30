# frozen_string_literal: true

class AddHrComplianceStatusEventKey < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :employee_status_events, %i[id company_id], unique: true,
      algorithm: :concurrently, name: "idx_employee_status_events_tenant_key"
  end
end
