# frozen_string_literal: true

class AddAssistedSessionFenceGenerationToUsers < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :users, :assisted_session_fence_generation, :bigint, default: 0, null: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :users, :assisted_session_fence_generation
  end
end
