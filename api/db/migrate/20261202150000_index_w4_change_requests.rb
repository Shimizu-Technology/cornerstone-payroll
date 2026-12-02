# frozen_string_literal: true

require_relative "support/w4_concurrent_indexes"

class IndexW4ChangeRequests < ActiveRecord::Migration[8.1]
  include W4ConcurrentIndexes

  disable_ddl_transaction!

  def up
    install_w4_index(:employee_change_requests, :idx_change_requests_tenant_key, %i[id company_id])
    install_w4_index(:employee_change_requests, :idx_change_requests_same_worker_key, %i[id company_id employee_id])
    install_w4_index(:employee_change_requests, :idx_employee_change_requests_pending_other, :employee_id, where: "status = 0 AND request_kind <> 'w4'")
    install_w4_index(:employee_change_requests, :idx_employee_change_requests_one_pending_w4, :employee_id, where: "status = 0 AND request_kind = 'w4'")
  end

  def down
    %i[
      idx_employee_change_requests_one_pending_w4 idx_employee_change_requests_pending_other
      idx_change_requests_same_worker_key idx_change_requests_tenant_key
    ].each do |name|
      remove_index :employee_change_requests, name: name, if_exists: true, algorithm: :concurrently
    end
  end
end
