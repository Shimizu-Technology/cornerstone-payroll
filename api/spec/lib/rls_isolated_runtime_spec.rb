# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Isolated Tax RLS runtime helpers" do
  describe "TenantScope Tax entry points" do
    it "validates organization, client and submission identifiers before touching a connection" do
      expect(ActiveRecord::Base.connection_pool).not_to receive(:with_connection)
      expect { TenantScope.with_tax_staff(nil) { } }.to raise_error(ArgumentError, /organization ID/)
      expect { TenantScope.with_tax_staff("1 OR true") { } }.to raise_error(ArgumentError, /organization ID/)
      expect { TenantScope.with_tax_portal(1, 0) { } }.to raise_error(ArgumentError, /tax client ID/)
      expect { TenantScope.with_public_tax_intake(1, "not-a-uuid") { } }.to raise_error(ArgumentError, /submission UUID/)
      expect { TenantScope.as_tax_system(reason: " ", actor: "job") { } }.to raise_error(ArgumentError, /reason/)
      [ nil, "", "   " ].each do |actor|
        expect { TenantScope.as_tax_system(reason: "Valid", actor: actor) { } }.to raise_error(ArgumentError, /actor/)
      end
    end

    it "keeps the Payroll Context shape for existing callers" do
      context = TenantScope::Context.new("1", "company")
      expect(context).to have_attributes(company_id: "1", mode: "company", isolated: nil, isolated?: false)
    end

    it "maps every isolated setting to a keyword in connection order" do
      expect(TenantScope::ISOLATED_SETTING_KEYS.values).to eq(RlsConnection::ISOLATED_SETTINGS)
      expect(RlsConnection::ALL_SETTINGS.first(2)).to eq(%w[app.current_company_id app.rls_mode])
    end
  end

  describe "RlsConnection#with_tenant_settings" do
    it "refuses a malformed isolated settings vector" do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        expect { connection.with_tenant_settings(nil, "", [ "1" ]) { } }.to raise_error(ArgumentError, /10 strings/)
      end
    end
  end

  describe "RlsDatabase Tax policies" do
    it "derives the expected policy signatures from the installer options" do
      expect(RlsDatabase.tax_policy_signatures).to eq(%w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive])
      expect(RlsDatabase.tax_policy_signatures(
        staff: :select, portal: { client_column: "tax_client_id", commands: %i[select update] },
        intake: { submission_column: "id", commands: %i[select insert update] }
      )).to eq(%w[
        tax_intake_insert:a:permissive tax_intake_select:r:permissive tax_intake_update:w:permissive
        tax_isolation:*:restrictive tax_portal_select:r:permissive tax_portal_update:w:permissive
        tax_staff_select:r:permissive tax_system:*:permissive
      ])
    end

    it "never unlocks on app.rls_mode alone and never reads the kill switch" do
      sql = RlsDatabase.install_tax_policy_sql("public", "tax_clients", portal: { client_column: "id", visible_column: "portal_visible" })
      expect(sql).to include('ALTER TABLE "public"."tax_clients" FORCE ROW LEVEL SECURITY')
      expect(sql).to include("current_setting('app.rls_mode', true) = 'tax_system' AND \"public\".app_try_tax_scope() = 'system'")
      expect(sql).to include('"portal_visible" = true')
      expect(sql).not_to include("rls_kill_switch")
      expect(sql).not_to include("app_current_company_id")
      expect(sql).not_to include("current_setting('app.rls_mode', true) = 'system'")
    end

    it "pins portal insert and update conditions and supports organization-wide portal reads" do
      sql = RlsDatabase.install_tax_policy_sql("public", "tax_client_account_links",
        portal: { client_column: "tax_client_id", commands: %i[select insert update], insert_condition: "kind = 'portal'",
                  update_condition: "id = app_try_tax_portal_link_id()" })
      lines = sql.lines.to_h { |line| [ line[/CREATE POLICY (\w+)/, 1], line ] }
      expect(lines["tax_portal_select"]).not_to include("kind = 'portal'", "app_try_tax_portal_link_id")
      expect(lines["tax_portal_insert"]).to match(/WITH CHECK \(.*app_try_tax_client_id\(\).*kind = 'portal'.*\)/)
      expect(lines["tax_portal_update"]).to match(/USING \(.*app_try_tax_portal_link_id.*\) WITH CHECK \(.*app_try_tax_portal_link_id.*\)/)

      stages = RlsDatabase.install_tax_policy_sql("public", "tax_workflow_stages",
        portal: { organization_wide: true, condition: "is_active = true" })
      select = stages.lines.find { |line| line.start_with?("CREATE POLICY tax_portal_select") }
      expect(select).to include("app_try_organization_id()", "'portal'", "is_active = true")
      expect(select).not_to include("app_try_tax_client_id")
      expect { RlsDatabase.tax_policy_signatures(portal: { organization_wide: true, client_column: "id" }) }
        .to raise_error(ArgumentError, /organization_wide/)
      # Organization-wide portal rows are read-only: any write command is refused.
      [ %i[select insert], %i[select update], [ :insert ] ].each do |commands|
        expect { RlsDatabase.tax_policy_signatures(portal: { organization_wide: true, commands: commands }) }
          .to raise_error(ArgumentError, /read-only/)
      end
    end

    it "applies an intake condition to every intake command" do
      sql = RlsDatabase.install_tax_policy_sql("public", "tax_return_documents",
        intake: { submission_column: "tax_intake_submission_id", condition: "tax_return_id IS NULL",
                  insert_condition: "scan_status = 'pending'" })
      lines = sql.lines.to_h { |line| [ line[/CREATE POLICY (\w+)/, 1], line ] }
      expect(lines["tax_intake_select"]).to include("tax_return_id IS NULL")
      expect(lines["tax_intake_select"]).not_to include("scan_status")
      expect(lines["tax_intake_insert"]).to include("tax_return_id IS NULL", "scan_status = 'pending'")
    end

    it "installs a registered intake policy only once its submission column exists" do
      connection = instance_double(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter, select_value: "public")
      allow(connection).to receive(:column_exists?).with("tax_return_documents", "tax_intake_submission_id").and_return(false)
      expect(connection).to receive(:execute) do |sql|
        expect(sql).to include("CREATE POLICY tax_portal_select")
        expect(sql).not_to include("CREATE POLICY tax_intake_")
      end
      RlsDatabase.install_tax_policy!(connection, "tax_return_documents")

      allow(connection).to receive(:column_exists?).with("tax_return_documents", "tax_intake_submission_id").and_return(true)
      expect(connection).to receive(:execute) { |sql| expect(sql).to include("CREATE POLICY tax_intake_insert") }
      RlsDatabase.install_tax_policy!(connection, "tax_return_documents")
    end

    it "applies the intake update condition to both USING and WITH CHECK" do
      sql = RlsDatabase.install_tax_policy_sql("public", "tax_intake_submissions",
        intake: { submission_column: "id", commands: %i[select update], update_condition: "status = 'pending_review'" })
      update = sql.lines.find { |line| line.start_with?("CREATE POLICY tax_intake_update") }
      expect(update).to match(/USING \(.*pending_review.*\) WITH CHECK \(.*pending_review.*\)/)
    end

    it "rejects unknown options, commands and missing columns" do
      expect { RlsDatabase.tax_policy_signatures(staff: :write) }.to raise_error(ArgumentError, /staff/)
      expect { RlsDatabase.tax_policy_signatures(portal: {}) }.to raise_error(ArgumentError, /client_column/)
      expect { RlsDatabase.tax_policy_signatures(portal: { client_column: "id", typo: 1 }) }.to raise_error(ArgumentError, /typo/)
      expect { RlsDatabase.tax_policy_signatures(intake: { submission_column: "id", commands: [ :delete ] }) }
        .to raise_error(ArgumentError, /delete/)
    end
  end

  describe "RlsDatabase.verify_isolated_runtime!" do
    after { RlsDatabase.reset_isolated_runtime_cache! }

    it "caches a pass or a failure for the TTL and recomputes after reset" do
      RlsDatabase.reset_isolated_runtime_cache!
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        allow(RlsDatabase).to receive(:isolated_runtime_failures).and_return([], [ "broken" ])
        expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
        expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
        expect(RlsDatabase).to have_received(:isolated_runtime_failures).once
        RlsDatabase.reset_isolated_runtime_cache!
        expect { RlsDatabase.verify_isolated_runtime!(connection) }
          .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /broken/)
      end
    end

    it "passes with the registered Tax and Website tables on an owner-connected test database" do
      RlsDatabase.reset_isolated_runtime_cache!
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
        status = RlsDatabase.isolated_table_status(connection)
        expect(status.pluck("table")).to match_array(RlsTables::RLS_TAX_PROTECTED_TABLES + RlsTables::RLS_WEBSITE_PROTECTED_TABLES)
        expect(status.size).to eq(32)
        expect(status.pluck("table")).to include(*PracticeOperationsGuards::TABLES, *WebsiteModuleGuards::TABLES, TaxIntakeGuards::TABLE,
          LegacyTaxIdMappingGuards::TABLE)
        expect(status).to all(include("installed" => true, "forced" => true, "policy" => true))
        expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(10)
      end
    end
  end
end
