# frozen_string_literal: true

class StorageBackupJob < ApplicationJob
  self.rls_mode = :exempt_tables_only

  queue_as :default

  def perform
    StorageBackupService.new.call
  end
end
