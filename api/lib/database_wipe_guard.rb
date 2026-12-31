# frozen_string_literal: true

# The local development and test databases are shared by every checkout on a
# computer. Rails empties both when a command such as db:schema:load runs with
# no RAILS_ENV or DATABASE_URL, which is easy to do by mistake: an export from
# another shell doesn't carry over. So the commands that empty a database
# refuse these two unless the command itself names them:
#
#   WIPE_DATABASE=cornerstone_payroll_development bin/rails db:reset
#
# A database of your own, a new one without tables, and GitHub's throwaway
# ones need nothing. db:test:prepare, which specs run by themselves, isn't
# covered: it only reloads the test database.
class DatabaseWipeGuard
  SHARED = %w[cornerstone_payroll_development cornerstone_payroll_test].freeze

  def initialize(env: ENV, rails_env: ActiveRecord::Tasks::DatabaseTasks.env)
    @env = env
    @rails_env = rails_env.to_s
  end

  def check!
    return unless @rails_env.in?(%w[development test])
    return if @env["GITHUB_ACTIONS"] == "true"

    blocked = databases.select { |config| SHARED.include?(config.database) && !named.include?(config.database) && tables?(config) }
    abort message(blocked.map(&:database).uniq) if blocked.any?
  end

  private

  def named = @env["WIPE_DATABASE"].to_s.split(",").map(&:strip)

  # The databases Rails would change: in development also the test one, unless
  # DATABASE_URL or SKIP_TEST_DATABASE is set (DatabaseTasks#each_current_environment).
  # Always checking both could refuse a command that only touches a private one.
  def databases
    environments = [ @rails_env ]
    environments << "test" if @rails_env == "development" && !@env["SKIP_TEST_DATABASE"] && !@env["DATABASE_URL"]
    environments.flat_map { |name| ActiveRecord::Base.configurations.configs_for(env_name: name) }
  end

  def tables?(config)
    ActiveRecord::Tasks::DatabaseTasks.with_temporary_connection(config) { |connection| connection.tables.any? }
  rescue ActiveRecord::NoDatabaseError
    false
  end

  def message(names)
    <<~TEXT
      Stopped before changing anything. This would empty #{names.to_sentence} on this computer, which every checkout shares.

      To use a database of your own, set it in the same command:
        RAILS_ENV=test TEST_DATABASE_URL=postgres://localhost:5432/<your own name> bin/rails …

      To empty #{names.one? ? "this one" : "these"} on purpose, name #{names.one? ? "it" : "them"} in the command:
        WIPE_DATABASE=#{names.join(",")} bin/rails …
    TEXT
  end
end
