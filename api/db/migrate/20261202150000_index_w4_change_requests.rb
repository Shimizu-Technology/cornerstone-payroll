# frozen_string_literal: true

class IndexW4ChangeRequests < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    index(:idx_change_requests_tenant_key, %i[id company_id])
    index(:idx_change_requests_same_worker_key, %i[id company_id employee_id])
    index(:idx_employee_change_requests_pending_other, :employee_id, where: "status = 0 AND request_kind <> 'w4'")
    index(:idx_employee_change_requests_one_pending_w4, :employee_id, where: "status = 0 AND request_kind = 'w4'")
  end

  def down
    %i[
      idx_employee_change_requests_one_pending_w4 idx_employee_change_requests_pending_other
      idx_change_requests_same_worker_key idx_change_requests_tenant_key
    ].each do |name|
      remove_index :employee_change_requests, name: name, if_exists: true, algorithm: :concurrently
    end
  end

  private

  def index(name, columns, **options)
    invalid = connection.select_value(<<~SQL)
      SELECT NOT indisvalid FROM pg_index WHERE indexrelid = to_regclass(#{connection.quote(name.to_s)})
    SQL
    remove_index :employee_change_requests, name: name, algorithm: :concurrently if invalid
    add_index :employee_change_requests, columns, **options,
      name: name, unique: true, if_not_exists: true, algorithm: :concurrently
  end
end
