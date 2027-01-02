# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20270101090000_add_payroll_accounting_entries_module_switch_key")
require Rails.root.join("db/migrate/20270101090100_create_books_accounts")
require Rails.root.join("db/migrate/20270101090200_create_books_signed_entries")
require Rails.root.join("db/migrate/20270103090000_create_books_exports")

RSpec.describe "Books migrations" do
  let(:connection) { ApplicationRecord.connection }
  let(:tables) do
    %w[
      books_accounts books_account_choices books_signed_entries books_signed_entry_events
      books_export_settings books_journal_numbers books_export_batches books_export_batch_entries
    ]
  end
  let(:migrations) { [ AddPayrollAccountingEntriesModuleSwitchKey, CreateBooksAccounts, CreateBooksSignedEntries, CreateBooksExports ].map(&:new) }

  def run(migration, direction)
    ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.public_send(direction) } }
  end

  def key_check
    connection.select_value("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'company_module_switches_key_check'")
  end

  def shape
    connection.select_rows(<<~SQL)
      SELECT tgrelid::regclass::text, tgname, pg_get_triggerdef(oid) FROM pg_trigger WHERE tgrelid::regclass::text LIKE 'books_%' AND NOT tgisinternal
      UNION ALL SELECT 'pg_proc', proname, pg_get_functiondef(oid) FROM pg_proc WHERE proname LIKE 'protect_books%'
      UNION ALL SELECT tablename, policyname, qual || with_check FROM pg_policies WHERE tablename LIKE 'books_%'
      UNION ALL SELECT tablename, indexname, indexdef FROM pg_indexes WHERE tablename LIKE 'books_%'
      UNION ALL SELECT conrelid::regclass::text, conname, contype::text FROM pg_constraint WHERE conrelid::regclass::text LIKE 'books_%'
      ORDER BY 1, 2, 3
    SQL
  end

  it "rolls back and reapplies the switch key and all eight tables" do
    before = shape
    expect(before.map(&:first).uniq - [ "pg_proc" ]).to match_array(tables)
    migrations.reverse_each { |migration| run(migration, :down) }
    expect(connection.tables & tables).to be_empty
    expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname LIKE 'protect_books%'")).to eq(0)
    expect(key_check).not_to include("payroll.accounting_entries")
    expect(key_check).to include("payroll.certified_payroll.portal_exports")

    migrations.each { |migration| run(migration, :up) }
    expect(shape).to eq(before)
    expect(key_check).to include("payroll.accounting_entries")
    expect(key_check).not_to include("NOT VALID")
  end

  it "refuses to roll back over accounts, signed entries or switch history" do
    company = create(:company, demo: true)
    actor = create(:user, company: company)
    period = create(:pay_period, :committed, company: company)
    BooksAccount.create!(company: company, name: "Payroll checking", account_type: "asset", created_by: actor)
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::ACCOUNTING_ENTRIES_KEY, turned_on_by: actor, turned_on_at: Time.current)
    signed = BooksSignedEntry.create!(company: company, pay_period_id: period.id, kind: "payday", source_id: period.id, revision: 1,
      entry_date: period.pay_date, lines: [ {}, {} ], debit_cents: 100, credit_cents: 100, fingerprint: "a" * 64,
      payroll_fingerprint: "b" * 64, signed_by: actor, signed_by_name: actor.name)
    BooksJournalNumber.create!(company: company, signed_entry: signed, sequence_number: 1, journal_number: "PR-0001")

    migrations.each { |migration| expect { run(migration, :down) }.to raise_error(ActiveRecord::IrreversibleMigration, /kept|retained/) }
    expect(connection.tables & tables).to match_array(tables)
  end
end
