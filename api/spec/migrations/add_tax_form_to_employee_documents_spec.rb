# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261222170000_add_tax_form_to_employee_documents")

# The tax_form column that separates a worker's W-2GU from a contractor's
# 1099-NEC Copy B. Runs inside the example's transaction, with the
# concurrent index steps run plainly (KioskPlainIndexMigration), so the
# schema is untouched afterwards. Fictional people only.
RSpec.describe AddTaxFormToEmployeeDocuments do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:connection) { ApplicationRecord.connection }

  after do
    DdlStatementCache.reset!
    [ EmployeeDocument, EmployeeDocumentNotice ].each(&:reset_column_information)
  end

  def migration = KioskPlainIndexMigration.wrap(described_class.new)

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { migration.migrate(direction) }
    [ EmployeeDocument, EmployeeDocumentNotice ].each(&:reset_column_information)
  end

  TABLES = %w[employee_documents employee_document_notices].freeze
  OWNER = "tax_form_nobypass_owner"

  def force_rls!
    TABLES.each do |table|
      connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
    end
  end

  # The managed-Postgres shape: the tables belong to a role that row
  # security applies to, so an unscoped backfill would see no rows.
  def as_nobypass_owner
    connection.execute(<<~SQL)
      DO $$ BEGIN
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '#{OWNER}') THEN CREATE ROLE #{OWNER} NOLOGIN NOBYPASSRLS; END IF;
      END $$;
    SQL
    connection.execute("GRANT USAGE, CREATE ON SCHEMA public TO #{OWNER}")
    TABLES.each { |table| connection.execute("ALTER TABLE #{table} OWNER TO #{OWNER}") }
    # The schema's owner owns the trigger function too, so its rollback can drop it.
    if connection.select_value("SELECT to_regprocedure('default_employee_document_tax_form()') IS NOT NULL")
      connection.execute("ALTER FUNCTION default_employee_document_tax_form() OWNER TO #{OWNER}")
    end
    connection.execute("SET LOCAL ROLE #{OWNER}")
    yield
  ensure
    connection.execute("RESET ROLE")
    # The migration's system steps set system mode for the transaction; inside
    # this example's one transaction it would carry into the next call.
    connection.execute("SELECT set_config('app.rls_mode', '', true)")
  end

  # A row written before the column existed, in the company's own scope.
  def legacy_row!(tax_year:, payroll_item: nil)
    TenantScope.with_company(company.id) do
      connection.select_value(<<~SQL.squish)
        INSERT INTO employee_documents (company_id, employee_id, payroll_item_id, tax_year, revision, status, storage_key, sha256,
          posted_at, corrected, created_at, updated_at)
        VALUES (#{company.id}, #{tax_year ? employee.id : 'NULL'}, #{payroll_item&.id || 'NULL'}, #{tax_year || 'NULL'}, 1, 'posted',
          'employee_documents/test/#{SecureRandom.hex(4)}.pdf', '#{'a' * 64}', now(), false, now(), now())
        RETURNING id
      SQL
    end
  end

  def form_of(id)
    TenantScope.with_company(company.id) { connection.select_value("SELECT tax_form FROM employee_documents WHERE id = #{id}") }
  end

  def check(table, name)
    connection.select_one(<<~SQL.squish)
      SELECT pg_get_constraintdef(oid) AS definition, convalidated FROM pg_constraint
      WHERE conrelid = '#{table}'::regclass AND conname = '#{name}'
    SQL
  end

  def index?(name) = connection.index_name_exists?(:employee_documents, name)

  def trigger?
    connection.select_value(<<~SQL.squish)
      SELECT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'employee_documents'::regclass
        AND tgname = 'employee_documents_default_tax_form' AND NOT tgisinternal)
    SQL
  end

  def document!(tax_form:)
    TenantScope.with_company(company.id) do
      EmployeeDocument.create!(company: company, employee: employee, tax_year: 2026, tax_form: tax_form, revision: 1,
        storage_key: "employee_documents/test/#{tax_form}.pdf", sha256: "b" * 64, posted_at: Time.current)
    end
  end

  # db:safe_prepare runs migrations with the RLS guard off, where
  # TenantScope.as_system sets nothing.
  def with_guard(mode)
    allow(RlsContextGuard).to receive(:enabled?).and_return(false) if mode == :off
    yield
  ensure
    allow(RlsContextGuard).to receive(:enabled?).and_call_original
  end

  # Forced row security, tables owned by a role it applies to, and the
  # guard on or off: the shape the migration must work in.
  def migrate_restricted(direction, guard:)
    force_rls!
    with_guard(guard) { as_nobypass_owner { migrate(direction) } }
  end

  REFUSED = /1099-NEC copies or 1099-NEC notices/

  %i[on off].each do |guard|
    context "with the RLS guard #{guard}" do
      it "marks existing tax forms W-2GU under forced row security, validates both checks and swaps the index" do
        stub = TenantScope.with_company(company.id) do
          period = create(:pay_period, :committed, company: company)
          create(:payroll_item, company: company, employee: employee, pay_period: period)
        end
        migrate(:down)
        w2 = legacy_row!(tax_year: 2026)
        pay_stub = legacy_row!(tax_year: nil, payroll_item: stub)

        migrate_restricted(:up, guard: guard)

        expect(form_of(w2)).to eq("w2gu")
        expect(form_of(pay_stub)).to be_nil
        expect(check(:employee_documents, "employee_documents_tax_form")).to include("convalidated" => true)
        expect(check(:employee_document_notices, "employee_document_notices_kind"))
          .to include("convalidated" => true, "definition" => a_string_including("form_1099_nec_available"))
        expect(index?("idx_employee_documents_tax_form_revision")).to be(true)
        expect(index?("idx_on_employee_id_tax_year_revision_dbe51f3d5c")).to be(false)

        # A second run finds every step done and changes nothing.
        expect { migrate_restricted(:up, guard: guard) }.not_to raise_error
        expect(form_of(w2)).to eq("w2gu")

        # A W-2GU and a 1099-NEC for the same worker and year can both be revision 1.
        document!(tax_form: "form_1099_nec")
        expect(TenantScope.with_company(company.id) { EmployeeDocument.tax_forms.where(employee_id: employee.id).count }).to eq(2)
      end

      it "rolls back under forced row security when no 1099-NEC exists, and runs again" do
        document!(tax_form: "w2gu")
        migrate_restricted(:down, guard: guard)

        expect(connection.column_exists?(:employee_documents, :tax_form)).to be(false)
        expect(trigger?).to be(false)
        expect(index?("idx_on_employee_id_tax_year_revision_dbe51f3d5c")).to be(true)
        expect(index?("idx_employee_documents_tax_form_revision")).to be(false)
        narrowed = check(:employee_document_notices, "employee_document_notices_kind")
        expect(narrowed["convalidated"]).to be(true)
        expect(narrowed["definition"]).not_to include("form_1099_nec_available")

        migrate_restricted(:up, guard: guard)
        expect(connection.column_exists?(:employee_documents, :tax_form)).to be(true)
      end

      it "keeps the previous app's inserts working: a tax form saved without a form is a W-2GU, a pay stub stays without one" do
        stub = TenantScope.with_company(company.id) do
          period = create(:pay_period, :committed, company: company)
          create(:payroll_item, company: company, employee: employee, pay_period: period)
        end
        migrate(:down)
        expect(trigger?).to be(false)
        migrate_restricted(:up, guard: guard)
        expect(trigger?).to be(true)

        # The INSERT the app before this migration runs: tax_year, no tax_form.
        w2 = legacy_row!(tax_year: 2026)
        pay_stub = legacy_row!(tax_year: nil, payroll_item: stub)
        expect(form_of(w2)).to eq("w2gu")
        expect(form_of(pay_stub)).to be_nil
        # A form the app sets is kept, and the check still refuses anything else.
        expect(document!(tax_form: "form_1099_nec").reload.tax_form).to eq("form_1099_nec")
        expect { connection.transaction(requires_new: true) { document!(tax_form: "w2c") } }.to raise_error(ActiveRecord::RecordInvalid)
        expect do
          connection.transaction(requires_new: true) do
            TenantScope.with_company(company.id) do
              connection.execute(<<~SQL.squish)
                INSERT INTO employee_documents (company_id, employee_id, tax_year, tax_form, revision, status, storage_key, sha256,
                  posted_at, corrected, created_at, updated_at)
                VALUES (#{company.id}, #{employee.id}, 2025, 'w2c', 1, 'posted', 'employee_documents/test/w2c.pdf', '#{'c' * 64}',
                  now(), false, now(), now())
              SQL
            end
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /employee_documents_tax_form/)
        expect(DatabaseIntegrity.verify!).to be(true)
      end

      it "refuses to roll back under forced row security while a 1099-NEC copy or a 1099-NEC notice exists" do
        nec = document!(tax_form: "form_1099_nec")
        expect { migrate_restricted(:down, guard: guard) }.to raise_error(ActiveRecord::IrreversibleMigration, REFUSED)
        expect(connection.column_exists?(:employee_documents, :tax_form)).to be(true)

        w2 = document!(tax_form: "w2gu")
        TenantScope.with_company(company.id) do
          EmployeeDocumentNotice.create!(company: company, employee: employee, employee_document: w2, kind: "form_1099_nec_available")
          nec.notices.delete_all
          EmployeeDocument.where(id: nec.id).delete_all
        end
        expect { migrate_restricted(:down, guard: guard) }.to raise_error(ActiveRecord::IrreversibleMigration, REFUSED)
        expect(check(:employee_document_notices, "employee_document_notices_kind")["definition"]).to include("form_1099_nec_available")
      end
    end
  end
end
