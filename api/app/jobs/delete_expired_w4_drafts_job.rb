# frozen_string_literal: true

class DeleteExpiredW4DraftsJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  def perform
    EmployeeW4Draft.where(expires_at: ..Time.current).in_batches.delete_all
  end
end
