# frozen_string_literal: true

require "rails_helper"
require "rake"
require Rails.root.join("lib/database_wipe_guard")

RSpec.describe DatabaseWipeGuard do
  before { Rails.application.load_tasks unless Rake::Task.task_defined?("db:check_protected_environments") }

  let(:configurations) do
    ActiveRecord::DatabaseConfigurations.new(
      "development" => { "adapter" => "postgresql", "database" => development },
      "test" => { "adapter" => "postgresql", "database" => test }
    )
  end
  let(:development) { "cornerstone_payroll_development" }
  let(:test) { "cornerstone_payroll_test" }
  let(:filled) { [ development, test ] }

  # No real database is opened: which ones hold tables is given.
  def check(rails_env, env = {})
    allow(ActiveRecord::Base).to receive(:configurations).and_return(configurations)
    allow(ActiveRecord::Tasks::DatabaseTasks).to receive(:with_temporary_connection) do |config, &block|
      raise ActiveRecord::NoDatabaseError if filled.nil?

      block.call(double(tables: filled.include?(config.database) ? [ "companies" ] : []))
    end
    described_class.new(env: env, rails_env: rails_env).check!
  end

  it "refuses a command with no settings, which would empty both shared databases" do
    expect { check("development") }.to raise_error(SystemExit).and output(
      /would empty cornerstone_payroll_development and cornerstone_payroll_test.*WIPE_DATABASE=cornerstone_payroll_development,cornerstone_payroll_test/m
    ).to_stderr
  end

  it "refuses the shared test database on its own" do
    expect { check("test") }.to raise_error(SystemExit).and output(/would empty cornerstone_payroll_test on/).to_stderr
  end

  it "needs every database it would empty to be named" do
    expect { check("development", "WIPE_DATABASE" => development) }.to raise_error(SystemExit).and output(/would empty #{test} on/).to_stderr
    expect { check("development", "WIPE_DATABASE" => "#{development}, #{test}") }.not_to raise_error
  end

  it "checks development only when Rails would leave the test database alone" do
    expect { check("development", "DATABASE_URL" => "postgres:///x", "WIPE_DATABASE" => development) }.not_to raise_error
    expect { check("development", "SKIP_TEST_DATABASE" => "1", "WIPE_DATABASE" => development) }.not_to raise_error
  end

  it "keeps GitHub's throwaway databases and other environments as they were" do
    expect { check("development", "GITHUB_ACTIONS" => "true") }.not_to raise_error
    expect { check("production") }.not_to raise_error
  end

  context "with databases of your own" do
    let(:development) { "my_payroll" }
    let(:test) { "my_payroll_test" }

    it "asks for nothing" do
      expect { check("development") }.not_to raise_error
      expect { check("test") }.not_to raise_error
    end
  end

  context "when the shared databases are new" do
    it "lets an empty one be set up" do
      filled.clear
      expect { check("development") }.not_to raise_error
    end
  end

  context "when they don't exist yet" do
    let(:filled) { nil }

    it "lets them be created" do
      expect { check("development") }.not_to raise_error
    end
  end

  it "runs before every Rails command that empties a database" do
    prerequisites = ->(name) { Rake::Task[name].all_prerequisite_tasks.map(&:name) }
    %w[db:drop db:drop:all db:purge db:purge:all db:truncate_all db:schema:load db:setup db:reset db:migrate:reset db:seed:replant].each do |name|
      expect(prerequisites.call(name)).to include("db:check_protected_environments"), name
    end
    guard = instance_double(described_class, check!: nil)
    allow(described_class).to receive(:new).and_return(guard)
    task = Rake::Task["db:check_protected_environments"]
    task.reenable
    allow(ActiveRecord::Tasks::DatabaseTasks).to receive(:check_protected_environments!)
    task.invoke
    expect(guard).to have_received(:check!)
  end
end
