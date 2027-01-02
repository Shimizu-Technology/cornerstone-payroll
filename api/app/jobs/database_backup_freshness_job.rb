# frozen_string_literal: true

# The nightly database copy runs outside the app (ops/database-backup), so a
# night it doesn't run, or can't finish, says nothing here. This looks for a
# recent copy each morning and sends the error alert when there isn't one.
class DatabaseBackupFreshnessJob < ApplicationJob
  self.rls_mode = :exempt_tables_only

  queue_as :default

  def perform
    DatabaseBackupFreshness.new.call
  end
end
