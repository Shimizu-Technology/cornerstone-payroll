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

  def install! = described_class.install!(connection: connection, allowed: allowed)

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

    results = described_class.self_test(organization_id: organization.id, company_id: company.id, connection: connection)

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

    results = described_class.self_test(organization_id: organization.id, company_id: company.id, connection: connection)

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

  it "stays out of migrations, db/schema.rb and DatabaseIntegrity's snapshot" do
    sources = [ Rails.root.join("db/schema.rb"), Rails.root.join("db/integrity.sql"), *Dir[Rails.root.join("db/migrate/**/*.rb")] ]
    sources.each do |path|
      text = File.read(path)
      guard_names.each { |name| expect(text).not_to include(name), "#{path} mentions #{name}" }
    end
    snapshot = DatabaseIntegrity.snapshot_sql(connection)
    guard_names.each { |name| expect(snapshot).not_to include(name) }
    expect(Rails.root.join("lib/database_integrity.rb").read).not_to include("DemoGuards")
  end
end
