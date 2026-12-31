# frozen_string_literal: true

require "rails_helper"
require "rake"
require Rails.root.join("lib/database_wipe_guard")

RSpec.describe DatabaseWipeGuard do
  let(:tables) { true }
  let(:connection) { double(select_value: tables, disconnect!: nil) }

  def config(name)
    instance_double(ActiveRecord::DatabaseConfigurations::HashConfig, database: name, new_connection: connection)
  end

  def check(name, env: {}, commands: [ "db:schema:load" ])
    described_class.check!(config(name), env: env, commands: commands)
  end

  it "refuses to empty either shared database and says how to name it" do
    [ described_class::DEVELOPMENT, described_class::TEST ].each do |name|
      expect { check(name) }.to raise_error(SystemExit)
        .and output(/Stopped before emptying #{name}\..*WIPE_DATABASE=#{name} /m).to_stderr
    end
    expect(connection).to have_received(:disconnect!).twice
  end

  it "allows only the databases the command names" do
    named = { "WIPE_DATABASE" => "other, #{described_class::DEVELOPMENT}" }
    expect { check(described_class::DEVELOPMENT, env: named) }.not_to raise_error
    expect { check(described_class::TEST, env: named) }.to raise_error(SystemExit).and output.to_stderr
  end

  it "lets specs refresh the test database, and only that one" do
    expect { check(described_class::TEST, commands: [ "db:test:prepare" ]) }.not_to raise_error
    expect { check(described_class::DEVELOPMENT, commands: [ "db:test:prepare" ]) }.to raise_error(SystemExit).and output.to_stderr
    [ %w[db:test:purge], %w[db:test:load_schema], %w[db:test:prepare db:drop], [] ].each do |commands|
      expect { check(described_class::TEST, commands: commands) }.to raise_error(SystemExit).and output.to_stderr
    end
  end

  it "asks nothing on GitHub or for a database of your own" do
    expect { check(described_class::TEST, env: { "GITHUB_ACTIONS" => "true" }) }.not_to raise_error
    expect { check("my_payroll_test") }.not_to raise_error
    expect(connection).not_to have_received(:select_value)
  end

  context "with a shared database that has no tables" do
    let(:tables) { false }

    it "lets it be set up" do
      expect { check(described_class::DEVELOPMENT) }.not_to raise_error
    end
  end

  it "lets a database that doesn't exist be created" do
    missing = config(described_class::DEVELOPMENT)
    allow(missing).to receive(:new_connection).and_raise(ActiveRecord::NoDatabaseError)
    expect { described_class.check!(missing, env: {}, commands: [ "db:setup" ]) }.not_to raise_error
  end

  it "sees a table outside the search path on a real connection" do
    settings = ActiveRecord::Base.connection_db_config.configuration_hash.merge(schema_search_path: "pg_temp")
    elsewhere = ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", settings)
    connection = elsewhere.new_connection
    expect(connection.tables).to be_empty
    connection.disconnect!
    allow(elsewhere).to receive(:database).and_return(described_class::DEVELOPMENT)
    expect { described_class.check!(elsewhere, env: {}, commands: [ "db:drop" ]) }.to raise_error(SystemExit).and output.to_stderr
  end

  it "stops each way Rails empties a database before it starts" do
    base = Class.new do
      def drop(*) = raise("emptied")
      def purge(*) = raise("emptied")
      def load_schema(*) = raise("emptied")
      def resolve_configuration(value) = value
      def truncate(config) = truncate_tables(config)

      private

      def truncate_tables(*) = raise("emptied")
    end
    base.prepend(described_class::DatabaseTasks)
    # This spec also runs on GitHub, where the real check asks nothing.
    allow(ENV).to receive(:[]).and_call_original
    %w[GITHUB_ACTIONS WIPE_DATABASE].each { |name| allow(ENV).to receive(:[]).with(name).and_return(nil) }
    %i[drop purge load_schema truncate].each do |method|
      expect { base.new.public_send(method, config(described_class::DEVELOPMENT)) }.to raise_error(SystemExit).and output.to_stderr
    end
  end

  it "is in place for every Rails command, and Rails still has the methods it wraps" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("db:clear_advisory_locks")
    tasks = ActiveRecord::Tasks::DatabaseTasks
    expect(tasks.singleton_class.ancestors).to include(described_class::DatabaseTasks)
    %i[drop purge load_schema truncate_tables].each { |name| expect(tasks.method(name).super_method).to be_present, name.to_s }
  end
end
