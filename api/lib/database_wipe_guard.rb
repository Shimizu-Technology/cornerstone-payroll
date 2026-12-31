# frozen_string_literal: true

# The local development and test databases are shared by every checkout on a
# computer. Rails empties both when a command such as db:schema:load runs with
# no RAILS_ENV or DATABASE_URL, which is easy to do by mistake: an export from
# another shell doesn't carry over. So nothing empties these two unless the
# command itself names them:
#
#   WIPE_DATABASE=cornerstone_payroll_development bin/rails db:schema:load
#
# This wraps the methods Rails uses to empty a database, not its commands. It
# sees the exact database about to be emptied, whichever command, environment
# or setting led there.
#
# A database of your own, one without tables, and GitHub's throwaway ones need
# nothing. Specs refresh an outdated test database by themselves
# (db:test:prepare), so that keeps working.
module DatabaseWipeGuard
  DEVELOPMENT = "cornerstone_payroll_development"
  TEST = "cornerstone_payroll_test"
  TEST_REFRESH = /\A(db:test:|spec\b|default\z)/

  module DatabaseTasks
    def drop(configuration, ...)
      DatabaseWipeGuard.check!(resolve_configuration(configuration))
      super
    end

    def purge(configuration)
      DatabaseWipeGuard.check!(resolve_configuration(configuration))
      super
    end

    def load_schema(db_config, ...)
      DatabaseWipeGuard.check!(db_config)
      super
    end

    private

    def truncate_tables(db_config)
      DatabaseWipeGuard.check!(db_config)
      super
    end
  end

  class << self
    def install!
      ActiveRecord::Tasks::DatabaseTasks.singleton_class.prepend(DatabaseTasks)
    end

    def check!(db_config, env: ENV, commands: Rake.application.top_level_tasks)
      name = db_config.database
      return unless [ DEVELOPMENT, TEST ].include?(name)
      return if env["GITHUB_ACTIONS"] == "true"
      return if env["WIPE_DATABASE"].to_s.split(",").map(&:strip).include?(name)
      return if name == TEST && commands.any? && commands.all?(TEST_REFRESH)
      return unless tables?(db_config)

      abort <<~TEXT
        Stopped before emptying #{name}. Every checkout on this computer shares it.

        To use a database of your own, set it in the same command:
          RAILS_ENV=test TEST_DATABASE_URL=postgres://localhost:5432/<your own name> bin/rails …

        To empty this one on purpose, name it in the command:
          WIPE_DATABASE=#{name} bin/rails …
      TEXT
    end

    private

    # Any table, in any schema. Uses its own connection, so the command's stays
    # as it is.
    def tables?(db_config)
      connection = db_config.new_connection
      connection.select_value("SELECT EXISTS (SELECT 1 FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema'))")
    rescue ActiveRecord::NoDatabaseError
      false
    ensure
      connection&.disconnect!
    end
  end
end
