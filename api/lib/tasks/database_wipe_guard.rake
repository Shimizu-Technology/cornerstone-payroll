# frozen_string_literal: true

require_relative "../database_wipe_guard"

# Rails loads every task file before it runs a database command.
DatabaseWipeGuard.install!
