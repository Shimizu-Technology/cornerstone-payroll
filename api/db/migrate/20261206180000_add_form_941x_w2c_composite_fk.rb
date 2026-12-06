# frozen_string_literal: true

# M4.5 p1.08: Enforce same-company tenant isolation and referential integrity
# for Form 941-X Part 2 Line 3 CAWR links to W-2c correction batches.
class AddForm941xW2cCompositeFk < ActiveRecord::Migration[8.1]
  INDEX_NAME = :idx_form_941x_corrections_linked_w2c_batch
  FK_NAME = :fk_form_941x_corrections_linked_w2c_batch_tenant

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_foreign_key :form_941x_corrections, name: FK_NAME if foreign_key_exists?(:form_941x_corrections, name: FK_NAME)
    remove_index :form_941x_corrections, name: INDEX_NAME if index_exists?(:form_941x_corrections, name: INDEX_NAME)
  end

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    unless index_exists?(:form_941x_corrections, name: INDEX_NAME)
      add_index :form_941x_corrections, %i[company_id linked_w2c_batch_id],
        where: "linked_w2c_batch_id IS NOT NULL",
        name: INDEX_NAME
    end
    unless foreign_key_exists?(:form_941x_corrections, name: FK_NAME)
      add_foreign_key :form_941x_corrections, :w2c_correction_batches,
        column: %i[linked_w2c_batch_id company_id],
        primary_key: %i[id company_id],
        name: FK_NAME,
        on_delete: :restrict
    end
  end
end
