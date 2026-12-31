# frozen_string_literal: true

require "rails_helper"

# WISP Platform Security Addendum G-8:
# Verifies database-level append-only enforcement on `audit_logs` across:
# 1. Privilege revocation + trigger defense-in-depth under a restricted
#    non-owner runtime role (mirrors `payroll_app` using a per-example role so
#    parallel CI shards and local dev machines with a persistent `payroll_app`
#    role can always execute the full runtime-role suite).
# 2. Legitimate runtime flows under the restricted role:
#    - `OrganizationCompanyTransfer#transfer!` via `rehome_company_audit_logs`
#    - `User#destroy!` for unused logins (no audit logs) vs retained-history
#      refusal for users with audit logs.
# 3. Literal `payroll_app` role verification (mirrors `company_rls_isolation_spec.rb`,
#    skipping locally when the shared PostgreSQL cluster already defines `payroll_app`).
# 4. Table-owner default refusal and explicit owner-only maintenance escape hatch.
RSpec.describe "AuditLog database-level append-only enforcement", :rls do
  self.use_transactional_tests = false

  let(:pool) { ActiveRecord::Base.connection_pool }

  def grant_runtime_role!(connection, role, tables: nil)
    quoted_role = connection.quote_column_name(role)
    connection.execute("GRANT USAGE ON SCHEMA public, rls_admin TO #{quoted_role}")
    if tables
      tables.each do |table|
        quoted = connection.quote_table_name(table)
        privileges = table == "audit_logs" ? "SELECT, INSERT" : "SELECT, INSERT, UPDATE, DELETE"
        connection.execute("GRANT #{privileges} ON #{quoted} TO #{quoted_role}")
      end
    else
      connection.execute("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO #{quoted_role}")
      connection.execute("REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM #{quoted_role}")
      connection.execute("REVOKE DELETE ON TABLE public.companies FROM #{quoted_role}")
    end
    connection.execute("GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO #{quoted_role}")
    connection.execute("GRANT SELECT ON #{RlsDatabase::SWITCH} TO #{quoted_role}")
    connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::LOGIN_LINK_DECISION} TO #{quoted_role}")
    connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} TO #{quoted_role}")
    # OrganizationCompanyTransfer#blockers asks it, as payroll_app does (#976).
    connection.execute("GRANT EXECUTE ON FUNCTION #{TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE} TO #{quoted_role}")
  end

  context "under a restricted non-owner runtime role (mirrors payroll_app)" do
    it "allows INSERT and refuses UPDATE, DELETE, and TRUNCATE at both privilege and trigger layers" do
      pool.with_connection do |connection|
        connection.transaction do
          role = "audit_g8_app_#{Process.pid}_#{SecureRandom.hex(4)}"
          quoted_role = connection.quote_column_name(role)

          company, actor, existing_log = TenantScope.as_system(reason: "Create G-8 audit fixtures") do
            co = create(:company)
            user = create(:user, company: co, organization: co.organization, role: "admin")
            log = AuditLog.record!(
              user: user,
              company_id: co.id,
              organization_id: co.organization_id,
              action: "employees#update",
              record_type: "employees",
              record_id: 101
            )
            connection.execute("CREATE ROLE #{quoted_role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
            grant_runtime_role!(connection, role)
            connection.execute("ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY")
            [ co, user, log ]
          end

          connection.execute("SET LOCAL ROLE #{quoted_role}")

          # INSERT and SELECT work under the runtime role.
          TenantScope.with_company(company.id) do
            inserted = AuditLog.record!(
              user: actor,
              company_id: company.id,
              organization_id: company.organization_id,
              action: "pay_periods#update",
              record_type: "pay_periods",
              record_id: 202
            )
            expect(AuditLog.where(id: [ existing_log.id, inserted.id ]).count).to eq(2)

            # Privilege layer blocks UPDATE, DELETE, TRUNCATE — even with spoofed GUCs.
            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
                AuditLog.where(id: existing_log.id).update_all(action: "tampered#update")
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_maintenance_op = 'rehome_company_organization'")
                connection.execute("UPDATE audit_logs SET organization_id = #{company.organization_id} WHERE id = #{existing_log.id}")
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }

            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: existing_log.id).delete_all
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("TRUNCATE TABLE audit_logs")
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }
          end

          # Defense-in-depth: even if UPDATE/DELETE/TRUNCATE were accidentally re-granted
          # to the runtime role, the triggers still refuse every mutation and reject spoofed GUCs.
          connection.execute("RESET ROLE")
          TenantScope.as_system(reason: "Temporarily grant mutation privileges to verify trigger defense-in-depth") do
            connection.execute("GRANT UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs TO #{quoted_role}")
            connection.execute("GRANT TRUNCATE ON TABLE public.payroll_filing_events TO #{quoted_role}")
          end
          connection.execute("SET LOCAL ROLE #{quoted_role}")

          TenantScope.with_company(company.id) do
            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
                connection.execute("UPDATE audit_logs SET action = 'tampered#trigger' WHERE id = #{existing_log.id}")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_maintenance_op = 'rehome_company_organization'")
                connection.execute("UPDATE audit_logs SET action = 'tampered#trigger' WHERE id = #{existing_log.id}")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
                connection.execute("DELETE FROM audit_logs WHERE id = #{existing_log.id}")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
                connection.execute("TRUNCATE TABLE audit_logs CASCADE")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect(existing_log.reload.action).to eq("employees#update")
          end

          raise ActiveRecord::Rollback
        end
      end
    end

    it "keeps OrganizationCompanyTransfer#transfer! working and blocks direct misuse of rehome_company_audit_logs" do
      pool.with_connection do |connection|
        connection.transaction do
          role = "audit_g8_transfer_#{Process.pid}_#{SecureRandom.hex(4)}"
          quoted_role = connection.quote_column_name(role)

          source_org, payroll_company, other_org, super_admin, original_audit = TenantScope.as_system(reason: "Create org transfer fixtures") do
            src = create(:organization, name: "Source Org", slug: "src-g8-#{SecureRandom.hex(4)}")
            primary_co = create(:company, organization: src, name: "Primary Co")
            src.update!(primary_company: primary_co)
            moving_co = create(:company, organization: src, name: "Moving Co")
            other = create(:organization, name: "Unrelated Org", slug: "other-g8-#{SecureRandom.hex(4)}")
            admin = create(:user, organization: src, company: primary_co, role: :super_admin)
            audit = AuditLog.record!(
              user: admin,
              organization_id: src.id,
              company_id: moving_co.id,
              action: "payroll#reviewed",
              record_type: "pay_periods",
              record_id: 999,
              subject_name: "Payroll Run 1",
              metadata: { "note" => "immutable" }
            )
            connection.execute("CREATE ROLE #{quoted_role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
            grant_runtime_role!(connection, role)
            connection.execute("ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY")
            [ src, moving_co, other, admin, audit ]
          end

          connection.execute("SET LOCAL ROLE #{quoted_role}")

          # Refused outside system RLS mode.
          TenantScope.with_company(payroll_company.id) do
            expect do
              connection.transaction(requires_new: true) do
                connection.select_value("SELECT rehome_company_audit_logs(#{payroll_company.id}, #{source_org.id}, #{other_org.id})")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /requires system RLS mode/)
          end

          # Refused in system mode when the company does NOT belong to the source org.
          TenantScope.as_system(reason: "Verify rehome preconditions") do
            # Written past record!, which files it under the client's own firm.
            stray_audit = AuditLog.create!(
              user: super_admin,
              organization_id: other_org.id,
              company_id: payroll_company.id,
              action: "payroll#stray",
              record_type: "pay_periods",
              record_id: 1001
            )

            expect do
              connection.transaction(requires_new: true) do
                connection.select_value("SELECT rehome_company_audit_logs(#{payroll_company.id}, #{other_org.id}, #{source_org.id})")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /does not belong to source organization/)

            # A no-op write on companies plus a rehome call can no longer move logs
            # (#943: the definer function performs the source -> dest move itself).
            expect do
              connection.transaction(requires_new: true) do
                connection.execute("UPDATE companies SET updated_at = updated_at WHERE id = #{payroll_company.id}")
                connection.select_value("SELECT rehome_company_audit_logs(#{payroll_company.id}, #{other_org.id}, #{source_org.id})")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /does not belong to source organization/)
            expect(stray_audit.reload.organization_id).to eq(other_org.id)
            expect(AuditLog.where(action: "audit_logs#rehomed", company_id: payroll_company.id)).not_to exist

            # The runtime role can't update companies.organization_id externally at all (#950).
            expect do
              connection.transaction(requires_new: true) do
                payroll_company.update!(organization: other_org)
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /companies\.organization_id can only change through rehome_company_audit_logs/)
            expect(payroll_company.reload.organization_id).to eq(source_org.id)

            original_metadata = original_audit.reload.metadata
            expect(original_metadata).to include("note" => "immutable")
            # Legitimate OrganizationCompanyTransfer#transfer! succeeds as the runtime role.
            destination = OrganizationCompanyTransfer.new(company: payroll_company).transfer!(
              name: "Spun Off Org",
              slug: "spun-off-g8-#{SecureRandom.hex(4)}",
              expected_source_organization_id: source_org.id,
              actor: super_admin
            )

            expect(payroll_company.reload.organization_id).to eq(destination.id)
            original_audit.reload
            expect(original_audit.organization_id).to eq(destination.id)
            expect(original_audit.action).to eq("payroll#reviewed")
            expect(original_audit.subject_name).to eq("Payroll Run 1")
            expect(original_audit.metadata).to eq(original_metadata)
            expect(stray_audit.reload.organization_id).to eq(other_org.id)
            expect(connection.select_value("SELECT COALESCE(current_setting('app.audit_log_maintenance_op', true), '')")).to eq("")

            rehomed_audit = AuditLog.find_by!(organization_id: destination.id, company_id: payroll_company.id, action: "audit_logs#rehomed")
            expect(rehomed_audit).to be_valid
            expect(rehomed_audit.actor_type).to eq("system_job")
            expect(rehomed_audit.actor_name).to eq("rehome_company_audit_logs")
            expect(rehomed_audit.actor_role).to eq("system_job")
            expect(rehomed_audit.record_type).to eq("companies")
            expect(rehomed_audit.record_id).to eq(payroll_company.id)
            expect(rehomed_audit.subject_name).to eq(payroll_company.name)
            expect(rehomed_audit.event_category).to eq("activity")
            expect(rehomed_audit.metadata).to include(
              "company_id" => payroll_company.id,
              "source_organization_id" => source_org.id,
              "destination_organization_id" => destination.id,
              "rehomed_count" => 1
            )
            expect(rehomed_audit.metadata["session_user"]).to be_present

            expect(AuditLog.where(organization_id: source_org.id, action: "organizations#company_transferred_out")).to exist
            expect(AuditLog.where(organization_id: destination.id, action: "organizations#company_transferred_in")).to exist
          end

          raise ActiveRecord::Rollback
        end
      end
    end

    it "deletes an unused user cleanly under the runtime role and refuses deleting a user with audit logs" do
      pool.with_connection do |connection|
        connection.transaction do
          role = "audit_g8_user_#{Process.pid}_#{SecureRandom.hex(4)}"
          quoted_role = connection.quote_column_name(role)

          unused_user, active_user, audit = TenantScope.as_system(reason: "Create user deletion fixtures") do
            co = create(:company)
            unused = create(:user, company: co, organization: co.organization, role: "client")
            used = create(:user, company: co, organization: co.organization, role: "client")
            log = AuditLog.record!(
              user: used,
              company_id: co.id,
              organization_id: co.organization_id,
              action: "employees#update",
              record_type: "employees"
            )
            connection.execute("CREATE ROLE #{quoted_role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
            grant_runtime_role!(connection, role)
            connection.execute("ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY")
            [ unused, used, log ]
          end

          connection.execute("SET LOCAL ROLE #{quoted_role}")

          TenantScope.as_system(reason: "Exercise user deletion as runtime role") do
            expect { unused_user.destroy! }.to change(User, :count).by(-1)
            expect { active_user.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
            expect(User.exists?(active_user.id)).to be(true)
            expect(audit.reload.user_id).to eq(active_user.id)
          end

          raise ActiveRecord::Rollback
        end
      end
    end
  end

  context "under the literal payroll_app runtime role" do
    it "verifies payroll_app privileges, readiness check, INSERT allowance, and UPDATE/DELETE/TRUNCATE refusal" do
      pool.with_connection do |connection|
        connection.transaction do
          if connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app'").present?
            reason = "shared PostgreSQL cluster already defines role payroll_app (never altered by specs)"
            raise "AuditLog payroll_app role test cannot run in CI: #{reason}" if ENV["CI"].present?

            skip "Skipping literal payroll_app test: #{reason}"
          end

          company, actor, existing_log = TenantScope.as_system(reason: "Create literal payroll_app G-8 fixtures") do
            co = create(:company)
            user = create(:user, company: co, organization: co.organization, role: "admin")
            log = AuditLog.record!(
              user: user,
              company_id: co.id,
              organization_id: co.organization_id,
              action: "companies#update",
              record_type: "companies",
              record_id: co.id
            )
            connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
            grant_runtime_role!(connection, "payroll_app")
            connection.execute("ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY")
            connection.execute("ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY")
            [ co, user, log ]
          end

          expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

          # Any mutation privilege granted back to payroll_app fails the readiness check.
          # GRANT/REVOKE name audit_logs, so the spec RLS guard needs an explicit scope.
          TenantScope.as_system(reason: "Toggle literal payroll_app G-8 grants") do
            %w[UPDATE DELETE TRUNCATE].each do |privilege|
              connection.execute("GRANT #{privilege} ON TABLE public.audit_logs TO payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
              connection.execute("REVOKE #{privilege} ON TABLE public.audit_logs FROM payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
            end
          end

          connection.execute("SET LOCAL ROLE payroll_app")
          expect(RlsDatabase.verify_runtime!(connection)).to be(true)
          expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

          TenantScope.with_company(company.id) do
            inserted = AuditLog.record!(
              user: actor,
              company_id: company.id,
              organization_id: company.organization_id,
              action: "companies#show",
              record_type: "companies",
              record_id: company.id
            )
            expect(inserted).to be_persisted

            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: existing_log.id).update_all(action: "tampered")
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }

            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: existing_log.id).delete_all
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("TRUNCATE TABLE audit_logs")
              end
            end.to raise_error(ActiveRecord::StatementInvalid) { |e| expect(e.cause).to be_a(PG::InsufficientPrivilege) }
          end

          # Under literal payroll_app in system mode, a no-op company write +
          # rehome call is rejected, while a real move succeeds and records audit_logs#rehomed.
          TenantScope.as_system(reason: "Verify literal payroll_app rehome behavior") do
            other_org = create(:organization, slug: "g8-literal-rehome-#{SecureRandom.hex(4)}")

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("UPDATE companies SET updated_at = updated_at WHERE id = #{company.id}")
                connection.select_value("SELECT rehome_company_audit_logs(#{company.id}, #{other_org.id}, #{company.organization_id})")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /does not belong to source organization/)

            rehomed = connection.select_value(
              "SELECT rehome_company_audit_logs(#{company.id}, #{company.organization_id}, #{other_org.id})"
            )
            expect(rehomed.to_i).to eq(2)
            expect(company.reload.organization_id).to eq(other_org.id)
            expect(existing_log.reload.organization_id).to eq(other_org.id)
            expect(AuditLog.where(organization_id: other_org.id, company_id: company.id, action: "audit_logs#rehomed")).to exist
          end

          raise ActiveRecord::Rollback
        end
      end
    end
  end

  context "as the table owner" do
    it "refuses UPDATE, DELETE, and TRUNCATE by default and allows them only with the explicit owner escape hatch" do
      pool.with_connection do |connection|
        connection.transaction do
          log = TenantScope.as_system(reason: "Create owner escape-hatch fixture") do
            co = create(:company)
            user = create(:user, company: co, organization: co.organization, role: "admin")
            AuditLog.record!(
              user: user,
              company_id: co.id,
              organization_id: co.organization_id,
              action: "employees#create",
              record_type: "employees"
            )
          end

          TenantScope.as_system(reason: "Verify owner default refusal") do
            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: log.id).update_all(action: "rewritten")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: log.id).delete_all
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            expect do
              connection.transaction(requires_new: true) do
                connection.execute("TRUNCATE TABLE audit_logs CASCADE")
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            # Explicit owner-only maintenance escape hatch succeeds and resets cleanly.
            with_audit_log_owner_escape_hatch(connection) do
              expect(AuditLog.where(id: log.id).update_all(subject_name: "Maintenance note")).to eq(1)
            end
            expect(log.reload.subject_name).to eq("Maintenance note")

            # Rehome maintenance op refuses changing any column other than organization_id (to_jsonb check).
            other_org = create(:organization, slug: "g8-rehome-col-#{SecureRandom.hex(4)}")
            log.company.update!(organization: other_org)
            expect do
              connection.transaction(requires_new: true) do
                connection.execute("SET LOCAL app.audit_log_maintenance_op = 'rehome_company_organization'")
                connection.execute(
                  "UPDATE audit_logs SET organization_id = #{other_org.id}, subject_name = 'Tampered' WHERE id = #{log.id}"
                )
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            # After the block ends, mutations are refused again.
            expect do
              connection.transaction(requires_new: true) do
                AuditLog.where(id: log.id).delete_all
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /audit_logs are append-only/)

            with_audit_log_owner_escape_hatch(connection) do
              expect(AuditLog.where(id: log.id).delete_all).to eq(1)
            end
            expect(AuditLog.exists?(log.id)).to be(false)
          end

          raise ActiveRecord::Rollback
        end
      end
    end
  end

  context "over a real non-owner PostgreSQL session" do
    it "enforces append-only privileges and trigger checks when session_user is non-owner" do
      role_name = "audit_g8_login_#{Process.pid}_#{SecureRandom.hex(4)}"
      password = SecureRandom.hex(16)
      conn = ActiveRecord::Base.connection
      db_config = ActiveRecord::Base.connection_db_config.configuration_hash
      organization = nil
      non_owner_conn = nil

      begin
        organization, company, actor, log = TenantScope.as_system(reason: "Create real-session G-8 fixtures") do
          org = create(:organization, slug: "g8-session-#{SecureRandom.hex(4)}")
          co = create(:company, organization: org, name: "Session G8 Co")
          user = create(:user, organization: org, company: co, role: "admin")
          audit = AuditLog.record!(
            user: user,
            organization_id: org.id,
            company_id: co.id,
            action: "employees#update",
            record_type: "employees"
          )
          conn.execute("CREATE ROLE #{role_name} LOGIN PASSWORD #{conn.quote(password)} NOSUPERUSER NOBYPASSRLS")
          grant_runtime_role!(conn, role_name)
          [ org, co, user, audit ]
        end

        connect_opts = db_config.slice(:host, :port).compact.merge(
          dbname: ActiveRecord::Base.connection_db_config.database,
          user: role_name,
          password: password
        )
        non_owner_conn = PG.connect(connect_opts)
        expect(non_owner_conn.exec("SELECT session_user").getvalue(0, 0)).to eq(role_name)

        # INSERT succeeds as the real non-owner session.
        non_owner_conn.exec_params(
          "INSERT INTO public.audit_logs (action, actor_type, actor_name, company_id, organization_id, user_id, event_category, metadata, created_at) " \
          "VALUES ('session#insert', 'staff_user', 'Session User', $1, $2, $3, 'activity', '{}'::jsonb, NOW())",
          [ company.id, organization.id, actor.id ]
        )

        # Privilege revocation blocks UPDATE, DELETE, TRUNCATE.
        expect { non_owner_conn.exec("UPDATE public.audit_logs SET action = 'tampered' WHERE id = #{log.id}") }
          .to raise_error(PG::InsufficientPrivilege)
        expect { non_owner_conn.exec("DELETE FROM public.audit_logs WHERE id = #{log.id}") }
          .to raise_error(PG::InsufficientPrivilege)
        expect { non_owner_conn.exec("TRUNCATE TABLE public.audit_logs") }
          .to raise_error(PG::InsufficientPrivilege)

        # Even if UPDATE/DELETE/TRUNCATE were granted, triggers still reject spoofed GUCs.
        TenantScope.as_system(reason: "Temporarily grant mutation privileges for real-session trigger test") do
          conn.execute("GRANT UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs TO #{role_name}")
        end

        expect do
          non_owner_conn.transaction do |tx|
            tx.exec("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
            tx.exec("UPDATE public.audit_logs SET action = 'tampered' WHERE id = #{log.id}")
          end
        end.to raise_error(PG::CheckViolation, /audit_logs are append-only/)

        expect do
          non_owner_conn.transaction do |tx|
            tx.exec("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
            tx.exec("DELETE FROM public.audit_logs WHERE id = #{log.id}")
          end
        end.to raise_error(PG::CheckViolation, /audit_logs are append-only/)

        # Rehome requires the company to actually belong to the source org;
        # a no-op write on companies cannot bypass it (#943).
        other_org = TenantScope.as_system(reason: "Create second org for real-session rehome check") do
          create(:organization, slug: "g8-rehome-#{SecureRandom.hex(4)}")
        end
        begin
          expect do
            non_owner_conn.transaction do |tx|
              tx.exec("SET LOCAL app.rls_mode = 'system'")
              tx.exec_params("UPDATE public.companies SET updated_at = updated_at WHERE id = $1::bigint", [ company.id ])
              tx.exec_params("SELECT public.rehome_company_audit_logs($1::bigint, $2::bigint, $3::bigint)",
                [ company.id, other_org.id, organization.id ])
            end
          end.to raise_error(PG::CheckViolation, /does not belong to source organization/)

          # A real move from organization -> other_org moves the company,
          # rehomes its logs, and appends an audit_logs#rehomed row with session_user.
          rehomed_row = nil
          begin
            non_owner_conn.transaction do |tx|
              tx.exec("SET LOCAL app.rls_mode = 'system'")
              moved_count = tx.exec_params(
                "SELECT public.rehome_company_audit_logs($1::bigint, $2::bigint, $3::bigint)",
                [ company.id, organization.id, other_org.id ]
              ).getvalue(0, 0).to_i
              expect(moved_count).to eq(2)
              expect(
                tx.exec_params("SELECT organization_id FROM public.companies WHERE id = $1::bigint", [ company.id ]).getvalue(0, 0).to_i
              ).to eq(other_org.id)
              rehomed_row = tx.exec_params(
                "SELECT actor_type, actor_name, actor_role, metadata::text FROM public.audit_logs " \
                "WHERE company_id = $1::bigint AND organization_id = $2::bigint AND action = 'audit_logs#rehomed'",
                [ company.id, other_org.id ]
              ).first
              raise ActiveRecord::Rollback
            end
          rescue ActiveRecord::Rollback
            # Rolled back intentionally so outer fixture cleanup remains unchanged.
          end
          expect(rehomed_row).to be_present
          expect(rehomed_row.fetch("actor_type")).to eq("system_job")
          expect(rehomed_row.fetch("actor_name")).to eq("rehome_company_audit_logs")
          expect(rehomed_row.fetch("actor_role")).to eq("system_job")
          expect(JSON.parse(rehomed_row.fetch("metadata"))).to eq(
            "company_id" => company.id,
            "source_organization_id" => organization.id,
            "destination_organization_id" => other_org.id,
            "rehomed_count" => 2,
            "session_user" => role_name
          )
        ensure
          TenantScope.as_system(reason: "Clean up real-session rehome check org") do
            FinanceBook.where(organization_id: other_org.id).delete_all
            Organization.where(id: other_org.id).delete_all
          end
        end
      ensure
        non_owner_conn&.close
        TenantScope.as_system(reason: "Clean up real-session G-8 fixtures") do
          conn.execute("REVOKE ALL ON ALL TABLES IN SCHEMA public FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON FUNCTION #{RlsDatabase::LOGIN_LINK_DECISION} FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON FUNCTION #{TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE} FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON #{RlsDatabase::SWITCH} FROM #{role_name}") rescue nil
          conn.execute("REVOKE ALL ON SCHEMA public, rls_admin FROM #{role_name}") rescue nil
          conn.execute("DROP ROLE IF EXISTS #{role_name}") rescue nil
          if organization
            with_audit_log_owner_escape_hatch(conn) do
              AuditLog.where(organization_id: organization.id).delete_all
            end
            Organization.where(id: organization.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: organization.id).delete_all
            User.where(organization_id: organization.id).delete_all
            Company.where(organization_id: organization.id).delete_all
            Organization.where(id: organization.id).delete_all
          end
        end
      end
    end
  end

  describe "RlsDatabase.audit_logs_append_only_ready?" do
    it "verifies payroll_app table privileges, SECURITY DEFINER, pinned search_path, and EXECUTE grants" do
      pool.with_connection do |connection|
        connection.transaction do
          TenantScope.as_system(reason: "Verify audit_logs append-only readiness checks") do
            unless connection.select_value("SELECT 1 FROM pg_roles WHERE rolname = 'payroll_app'").present?
              connection.execute("CREATE ROLE payroll_app NOLOGIN NOSUPERUSER NOBYPASSRLS")
            end
            grant_runtime_role!(connection, "payroll_app")

            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

            %w[UPDATE DELETE TRUNCATE].each do |privilege|
              connection.execute("GRANT #{privilege} ON TABLE public.audit_logs TO payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
              connection.execute("REVOKE #{privilege} ON TABLE public.audit_logs FROM payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
            end

            connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} SECURITY INVOKER")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
            connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} SECURITY DEFINER")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

            connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} RESET search_path")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
            connection.execute("ALTER FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} SET search_path = pg_catalog, pg_temp")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

            connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} TO PUBLIC")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
            connection.execute("REVOKE EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} FROM PUBLIC")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

            connection.execute("REVOKE EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} FROM payroll_app")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
            connection.execute("GRANT EXECUTE ON FUNCTION #{RlsDatabase::REHOME_AUDIT_LOGS} TO payroll_app")
            expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

            # As payroll_app itself, SELECT and INSERT are also required.
            connection.transaction(requires_new: true) do
              connection.execute("SET LOCAL ROLE payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
            ensure
              connection.execute("RESET ROLE")
            end

            connection.execute("REVOKE INSERT ON TABLE public.audit_logs FROM payroll_app")
            connection.transaction(requires_new: true) do
              connection.execute("SET LOCAL ROLE payroll_app")
              expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(false)
            ensure
              connection.execute("RESET ROLE")
            end
          end

          raise ActiveRecord::Rollback
        end
      end
    end
  end
end
