# frozen_string_literal: true

require_relative "../database_wipe_guard"

# Rails runs this check before every command that empties a database: db:drop,
# db:purge, db:truncate_all, db:schema:load, and those built on them (db:reset,
# db:setup, db:migrate:reset, db:seed:replant).
namespace :db do
  task check_protected_environments: :load_config do
    DatabaseWipeGuard.new.check!
  end
end
