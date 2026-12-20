# frozen_string_literal: true

require "rails_helper"

# The local production copy's demo-shape triggers (ops/local-prod, M1.3).
# Installed here inside each example's rolled-back transaction, never by a
# migration, and checked as the test database's owner and as a role shaped
# like payroll_app (NOBYPASSRLS, no EXECUTE on the guard functions).
RSpec.describe LocalProd::DemoGuards do
  let(:connection) { ActiveRecord::Base.connection }
  let(:organization) { create(:organization, demo: true) }
  let!(:company) { create_live_demo_company(organization: organization, name: "Harbor Finch Kitchen", fixture_key: "harbor-finch-kitchen") }
  let(:allowed) { -> { true } }

  def install! = described_class.install!(connection: connection, allowed: allowed, identity: -> { true })

  def guard_names
    described_class::TRIGGERS.flat_map { |trigger| [ trigger.name, trigger.function ] } + [ described_class::SCHEMA ]
  end

  # Everything a guard install or a write would change: the catalog objects
  # it creates and the rows of the two guarded tables.
  def checksum
    connection.select_rows(<<~SQL).inspect
      SELECT (SELECT count(*) FROM pg_namespace WHERE nspname = '#{described_class::SCHEMA}'),
             (SELECT count(*) FROM pg_trigger WHERE tgname LIKE 'local_prod_%'),
             (SELECT md5(string_agg(o::text, ',' ORDER BY o.id)) FROM organizations o),
             (SELECT md5(string_agg(c::text, ',' ORDER BY c.id)) FROM companies c)
    SQL
  end

  def statements_during
    seen = []
    callback = ->(*, payload) { seen << payload[:sql] unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    seen
  end

  it "installs both triggers and reads back every property readiness checks" do
    install!

    checks = described_class.status(connection: connection)
    expect(checks.reject { |check| check[:ok] }).to be_empty
    names = checks.map { |check| check[:name] }
    described_class::TRIGGERS.each do |trigger|
      expect(names).to include(
        "#{trigger.name} fires on INSERT and UPDATE only", "#{trigger.name} fires BEFORE", "#{trigger.name} fires for each row",
        "#{trigger.name} calls #{trigger.qualified_function}", "#{trigger.name} is enabled always",
        a_string_starting_with("#{trigger.name} its function body has SHA-256")
      )
    end
    # Reinstalling is idempotent.
    expect { install! }.not_to raise_error
  end

  it "fails readback when a trigger is rewired, narrowed, disabled or its function changed" do
    install!
    organizations, companies = described_class::TRIGGERS
    connection.execute("DROP TRIGGER #{organizations.name} ON organizations")
    connection.execute("CREATE TRIGGER #{organizations.name} BEFORE INSERT ON organizations FOR EACH ROW EXECUTE FUNCTION #{organizations.qualified_function}()")
    connection.execute("ALTER TABLE companies DISABLE TRIGGER #{companies.name}")
    connection.execute(<<~SQL)
      CREATE OR REPLACE FUNCTION #{companies.qualified_function}() RETURNS trigger LANGUAGE plpgsql
        SET search_path = pg_catalog, pg_temp AS $$BEGIN RETURN NEW; END;$$
    SQL

    failed = described_class.status(connection: connection).reject { |check| check[:ok] }.map { |check| check[:name] }
    expect(failed).to include(
      "#{organizations.name} fires on INSERT and UPDATE only",
      "#{companies.name} is enabled always",
      a_string_starting_with("#{companies.name} its function body has SHA-256")
    )
    connection.execute("DROP TRIGGER #{companies.name} ON companies")
    expect(described_class.status(connection: connection)).to include(name: "#{companies.name} exists", ok: false)
  end

  it "refuses every invalid shape and accepts both valid shapes and the conversion, as the owner" do
    install!

    results = described_class.self_test(organization_id: organization.id, company_id: company.id, connection: connection, identity: -> { true })

    expect(results.reject { |row| row[:ok] }).to be_empty
    expect(results.select { |row| row[:expected] == :accepted }.map { |row| row[:outcome] }.uniq).to eq([ :accepted ])
    expect(results.count { |row| row[:expected] == :refused }).to eq(4 + (2 * described_class::SelfTest::COMPANY_INVALID.size))
    expect(results.map { |row| row[:case] }).to include(
      "organization update demo = false", "company insert, live non-demo company", "company update, sandbox",
      "company update, backup snapshot", "company insert, demo NULL", "company update, every shape column NULL",
      "company update, test-workspace demo shape to converted (ConvertToFlag)"
    )
  end

  it "refuses and accepts the same way as a NOBYPASSRLS runtime role that can't execute the guard functions" do
    install!
    role = "lp_guard_probe_#{SecureRandom.hex(4)}"
    connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
    connection.execute("GRANT USAGE ON SCHEMA public TO #{role}")
    connection.execute("GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO #{role}")
    connection.execute("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO #{role}")
    described_class::TRIGGERS.each do |trigger|
      expect(connection.select_value("SELECT has_function_privilege('#{role}', '#{trigger.qualified_function}()', 'EXECUTE')")).to be(false)
    end
    connection.execute("SET LOCAL ROLE #{role}")

    results = described_class.self_test(organization_id: organization.id, company_id: company.id, connection: connection, identity: -> { true })

    connection.execute("RESET ROLE")
    expect(results.reject { |row| row[:ok] }).to be_empty
    # Only the owner may convert (companies_demo_shape_immutable); this guard lets it through.
    conversion = results.find { |row| row[:case].include?("ConvertToFlag") }
    expect(conversion[:outcome]).to eq("passed guard, then PG::CheckViolation")
    expect(results.select { |row| row[:expected] == :accepted } - [ conversion ]).to all(include(outcome: :accepted))
  end

  [ nil, "production", "staging", "development", "local" ].each do |deployment|
    it "refuses before any statement when DEPLOYMENT_ENV is #{deployment.inspect} outside RAILS_ENV=production" do
      stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => deployment).compact)
      before = checksum

      statements = statements_during do
        expect { described_class.install!(connection: connection) }.to raise_error(described_class::Refused, /local production copy/)
      end

      expect(statements).to be_empty
      expect(checksum).to eq(before)
    end
  end

  describe "cluster identity, inside the installer" do
    # A marked home with a data directory, postmaster.pid and a live process
    # whose command line is postgres -D on it, as lib.sh's tests fake one.
    let(:home) { Dir.mktmpdir("lpg").then { |dir| File.realpath(dir) } }
    let(:data) { File.join(home, "pg", "data") }
    let(:env) { { "LOCAL_MAIL_CAPTURE_DIR" => File.join(home, "mail"), "LOCAL_STORAGE_ROOT" => File.join(home, "storage") } }
    let!(:postgres) do
      FileUtils.mkdir_p([ data, File.join(home, "pg", "run") ])
      File.write(File.join(home, ".cornerstone-local-prod"), "test home\n")
      File.write(File.join(data, "postgresql.conf"), "port = 55432\n")
      # Spawn sleep directly with postgres -D <data> as argv[0] rather than via
      # `bash -c "exec -a ..."`, which races stage1!'s `ps` check while bash is
      # mid-execve (ps falls back to `(bash)`/`[bash]` or `(sleep)`/`[sleep]`).
      @postgres_pid = Process.spawn([ "sleep", "postgres -D #{data}" ], "60", out: File::NULL, err: File::NULL)
      pidfile = File.join(data, "postmaster.pid")
      File.write(pidfile, "#{@postgres_pid}\n#{data}\n0\n55432\n")
      wait_for_fake_postgres!(@postgres_pid, pidfile)
      @postgres_pid
    end

    after do
      if @postgres_pid
        begin
          Process.kill("TERM", @postgres_pid)
        rescue Errno::ESRCH
          # Already exited before teardown.
        end
        begin
          Process.wait(@postgres_pid)
        rescue Errno::ECHILD
          # Already reaped during startup readiness check.
        end
      end
      FileUtils.rm_rf(home)
    end

    def wait_for_fake_postgres!(pid, pidfile, timeout: 5.0)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      last_command = nil
      loop do
        if Process.waitpid(pid, Process::WNOHANG)
          @postgres_pid = nil
          raise "fake postgres pid #{pid} exited before becoming ready"
        end
        lines = File.readlines(pidfile, chomp: true)
        last_command = LocalProd::ClusterIdentity.command_of(pid)
        if lines[0].to_s.strip == pid.to_s && lines[1] == data &&
            lines[3].to_s.strip == LocalProd::ClusterIdentity::PORT.to_s &&
            LocalProd::ClusterIdentity.alive?(pid) &&
            last_command.include?("postgres") && last_command.include?("-D #{data}")
          return
        end
        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise "fake postgres pid #{pid} never reported `postgres -D #{data}` (last command: #{last_command.inspect})"
        end
        sleep 0.01
      end
    end

    # A connection that answers the identity queries and records everything
    # else it is asked to run.
    def database_double(settings:, connection_row:)
      double("connection").tap do |db|
        allow(db).to receive(:select_rows) { |sql| [ sql.include?("current_database()") ? connection_row : settings ] }
        %i[execute exec_query select_value select_all transaction update insert].each { |name| allow(db).to receive(name) }
      end
    end

    def mirror_row = [ "cornerstone_payroll", "127.0.0.1", "55432", "cornerstone_owner", "cornerstone_owner", data ]
    def mirror_settings = [ data, "55432", File.join(home, "pg", "run") ]

    def install_with(db, environment = env)
      described_class.install!(connection: db, allowed: -> { true },
        identity: -> { LocalProd::ClusterIdentity.verify!(connection: db, env: environment) })
    end

    def expect_no_writes(db)
      %i[execute exec_query select_value select_all transaction update insert].each { |name| expect(db).not_to have_received(name) }
    end

    it "accepts the mirror's own cluster" do
      db = database_double(settings: mirror_settings, connection_row: mirror_row)
      expect(LocalProd::ClusterIdentity.verify!(connection: db, env: env)).to be(true)
    end

    {
      "another cluster's server settings" => { settings: ->(t) { [ "/other/pg/data", "55432", "/other/pg/run" ] }, row: ->(t) { t.mirror_row },
        error: /the server is another cluster/ },
      "a different database on 55432" => { settings: ->(t) { t.mirror_settings },
        row: ->(t) { [ "cornerstone_decoy", "127.0.0.1", "55432", "cornerstone_owner", "cornerstone_owner", t.send(:data) ] },
        error: /is not this mirror's cornerstone_payroll/ },
      "another owner" => { settings: ->(t) { t.mirror_settings },
        row: ->(t) { [ "cornerstone_payroll", "127.0.0.1", "55432", "cornerstone_owner", "postgres", t.send(:data) ] },
        error: /is not this mirror's cornerstone_payroll/ },
      "another host or port" => { settings: ->(t) { t.mirror_settings },
        row: ->(t) { [ "cornerstone_payroll", "10.0.0.5", "5432", "cornerstone_owner", "cornerstone_owner", t.send(:data) ] },
        error: /is not this mirror's cornerstone_payroll/ }
    }.each do |label, answers|
      it "issues no DDL and no write for #{label}" do
        db = database_double(settings: answers[:settings].call(self), connection_row: answers[:row].call(self))
        expect { install_with(db) }.to raise_error(described_class::Refused, answers[:error])
        expect_no_writes(db)
      end
    end

    it "refuses before any query without the marker, with another postmaster.pid, port or home" do
      db = database_double(settings: mirror_settings, connection_row: mirror_row)
      File.delete(File.join(home, ".cornerstone-local-prod"))
      expect { install_with(db) }.to raise_error(described_class::Refused, /no .cornerstone-local-prod marker/)
      File.write(File.join(home, ".cornerstone-local-prod"), "test home\n")
      File.write(File.join(data, "postgresql.conf"), "port = 55433\n")
      expect { install_with(db) }.to raise_error(described_class::Refused, /does not set port = 55432/)
      File.write(File.join(data, "postgresql.conf"), "port = 55432\n")
      File.write(File.join(data, "postmaster.pid"), "#{postgres}\n/other/pg/data\n0\n55432\n")
      expect { install_with(db) }.to raise_error(described_class::Refused, /postmaster.pid names another data directory/)
      expect { install_with(db, {}) }.to raise_error(described_class::Refused, /LOCAL_MAIL_CAPTURE_DIR/)
      expect(db).not_to have_received(:select_rows)
      expect_no_writes(db)
    end

    it "makes the rake task itself refuse a database that isn't the mirror's, with only reads" do
      Rails.application.load_tasks unless Rake::Task.task_defined?("local_prod:synthetic:install_guards")
      allow(LocalProd::SyntheticSeed).to receive(:local_production?).and_return(true)
      stub_const("ENV", ENV.to_h.merge(env))
      before = checksum

      statements = statements_during do
        expect { Rake::Task["local_prod:synthetic:install_guards"].execute }.to raise_error(SystemExit)
      end

      expect(statements.grep_v(/\A\s*SELECT\b/i)).to be_empty
      expect(checksum).to eq(before)
    end
  end

  it "stays out of migrations, db/schema.rb and DatabaseIntegrity's snapshot" do
    sources = [ Rails.root.join("db/schema.rb"), Rails.root.join("db/integrity.sql"), *Dir[Rails.root.join("db/migrate/**/*.rb")] ]
    sources.each do |path|
      text = File.read(path)
      guard_names.each { |name| expect(text).not_to include(name), "#{path} mentions #{name}" }
    end
    snapshot = DatabaseIntegrity.snapshot_sql(connection)
    guard_names.each { |name| expect(snapshot).not_to include(name) }
    expect(Rails.root.join("lib/database_integrity.rb").read).not_to include("ClusterIdentity")
    expect(Rails.root.join("lib/database_integrity.rb").read).not_to include("DemoGuards")
  end
end
