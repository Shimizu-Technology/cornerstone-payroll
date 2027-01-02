# frozen_string_literal: true

require "rails_helper"

# Books step 1: accounts, choices and signed entries are company-protected
# under the runtime role, and the database itself keeps the history.
RSpec.describe "Books RLS isolation and guards", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:models) do
    [
      BooksAccount, BooksAccountChoice, BooksSignedEntry, BooksSignedEntryEvent,
      BooksExportSetting, BooksJournalNumber, BooksExportBatch, BooksExportBatchEntry
    ]
  end
  let(:tables) { models.map(&:table_name) }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company) }
  let!(:company_b) { create(:company) }

  def rows_for(company, actor, period)
    account = BooksAccount.create!(company: company, name: "Payroll checking", account_type: "asset", created_by: actor)
    choice = BooksAccountChoice.create!(company: company, choice_key: "category:net_pay", treatment: "use_account", account: account, chosen_by: actor)
    entry = BooksSignedEntry.create!(company: company, pay_period_id: period.id, kind: "payday", source_id: period.id, revision: 1,
      entry_date: period.pay_date, lines: [ { side: "debit" }, { side: "credit" } ], debit_cents: 100, credit_cents: 100,
      fingerprint: "a" * 64, payroll_fingerprint: "b" * 64, signed_by: actor, signed_by_name: "Sample Signer")
    event = BooksSignedEntryEvent.create!(company: company, signed_entry: entry, event_type: "withdrawn", reason: "Practice", recorded_by: actor,
      recorded_by_name: "Sample Signer")
    setting = BooksExportSetting.create!(company: company, edition: "quickbooks_online", updated_by: actor)
    journal_no = BooksJournalNumber.create!(company: company, signed_entry: entry, sequence_number: 1, journal_number: "PR-0001")
    batch = BooksExportBatch.create!(company: company, edition: "quickbooks_online", filename: "qbo.csv", file_count: 1, row_count: 2,
      entry_count: 1, debit_cents: 100, credit_cents: 100, file_fingerprint: "c" * 64,
      file_fingerprints: [ { "filename" => "qbo.csv", "sha256" => "c" * 64, "rows" => 2, "journal_numbers" => [ "PR-0001" ] } ],
      downloaded_by: actor, downloaded_by_name: "Sample Signer")
    batch_entry = BooksExportBatchEntry.create!(company: company, export_batch: batch, signed_entry: entry, journal_number: "PR-0001",
      part_index: 1, row_count: 2, debit_cents: 100, credit_cents: 100, re_export: false, import_status: "downloaded")
    [ account, choice, entry, event, setting, journal_no, batch, batch_entry ]
  end

  def fixture_for(company)
    TenantScope.as_system(reason: "Fixture") do
      actor = create(:user, company: company)
      period = create(:pay_period, :committed, company: company)
      { actor: actor, period: period, rows: rows_for(company, actor, period) }
    end
  end

  def refused(message = /books_\w+_kept/)
    expect { ActiveRecord::Base.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, message)
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    @a = fixture_for(company_a)
    @b = fixture_for(company_b)
  end

  it "registers every table as directly company-protected" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include(*tables)
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES.keys & tables).to be_empty
  end

  it "shows each company only its own rows under payroll_app, and refuses writes into the other" do
    enforce_as_runtime_role!
    expect(connection.select_value("SELECT current_user")).to eq("payroll_app")
    TenantScope.with_company(company_a.id) do
      models.zip(@a[:rows], @b[:rows]).each do |model, own, other|
        expect(model.pluck(:id)).to eq([ own.id ])
        expect(connection.select_value("UPDATE #{model.table_name} SET company_id = company_id WHERE id = #{other.id} RETURNING id")).to be_nil
        expect(connection.select_value("DELETE FROM #{model.table_name} WHERE id = #{other.id} RETURNING id")).to be_nil
      end
      refused(/row-level security/) { BooksAccount.create!(company: company_b, name: "Theirs", account_type: "asset", created_by: @b[:actor]) }
      second = create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 7), pay_date: Date.new(2026, 3, 10))
      expect { rows_for_second(second) }.not_to raise_error
    end
  end

  def rows_for_second(period)
    BooksSignedEntry.create!(company: company_a, pay_period_id: period.id, kind: "payday", source_id: period.id, revision: 1,
      entry_date: period.pay_date, lines: [ {}, {} ], debit_cents: 1, credit_cents: 1, fingerprint: "a" * 64, payroll_fingerprint: "b" * 64,
      signed_by: @a[:actor], signed_by_name: "Sample Signer")
  end

  it "never lets an account be deleted, or a choice, signed entry, event or export history be changed, deleted or truncated" do
    TenantScope.as_system(reason: "Spec") do
      account, choice, entry, event, setting, journal_no, batch, batch_entry = @a[:rows]
      refused { connection.execute("DELETE FROM books_accounts WHERE id = #{account.id}") }
      refused { connection.execute("DELETE FROM books_export_settings WHERE id = #{setting.id}") }
      refused { connection.execute("DELETE FROM books_export_batch_entries WHERE id = #{batch_entry.id}") }
      refused { connection.execute("UPDATE books_export_batch_entries SET journal_number = 'PR-9999' WHERE id = #{batch_entry.id}") }
      [ choice, entry, event, journal_no, batch ].each do |row|
        refused { connection.execute("UPDATE #{row.class.table_name} SET created_at = now() WHERE id = #{row.id}") }
        refused { connection.execute("DELETE FROM #{row.class.table_name} WHERE id = #{row.id}") }
      end
      tables.each { |table| refused { connection.execute("TRUNCATE #{table} CASCADE") } }
    end
  end

  it "enforces allowed import_status transitions in the database trigger" do
    TenantScope.as_system(reason: "Spec") do
      _account, _choice, entry, _event, _setting, _journal_no, batch, batch_entry = @a[:rows]
      actor_id = @a[:actor].id

      # Allowed: downloaded -> never_arrived
      expect do
        connection.execute(<<~SQL)
          UPDATE books_export_batch_entries
          SET import_status = 'never_arrived', import_status_updated_by_user_id = #{actor_id},
              import_status_updated_by_name = 'Sample Signer', import_status_updated_at = now()
          WHERE id = #{batch_entry.id}
        SQL
      end.not_to raise_error

      # Refused from never_arrived: back to downloaded, to never_arrived again, or to not_sent.
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute(<<~SQL)
          UPDATE books_export_batch_entries
          SET import_status = 'downloaded', import_status_updated_by_user_id = NULL,
              import_status_updated_by_name = NULL, import_status_updated_at = NULL
          WHERE id = #{batch_entry.id}
        SQL
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'never_arrived' WHERE id = #{batch_entry.id}")
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'not_sent' WHERE id = #{batch_entry.id}")
      end

      # Allowed: never_arrived -> imported
      expect { connection.execute("UPDATE books_export_batch_entries SET import_status = 'imported' WHERE id = #{batch_entry.id}") }.not_to raise_error

      # Refused from imported: to never_arrived or to not_sent.
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'never_arrived' WHERE id = #{batch_entry.id}")
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'not_sent' WHERE id = #{batch_entry.id}")
      end

      # Allowed: imported -> refused
      expect { connection.execute("UPDATE books_export_batch_entries SET import_status = 'refused', import_note = 'Typo' WHERE id = #{batch_entry.id}") }.not_to raise_error

      # Refused from refused: to never_arrived or to not_sent.
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'never_arrived' WHERE id = #{batch_entry.id}")
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_status = 'not_sent' WHERE id = #{batch_entry.id}")
      end

      # Allowed: refused -> downloaded -> not_sent
      expect do
        connection.execute(<<~SQL)
          UPDATE books_export_batch_entries
          SET import_status = 'downloaded', import_note = NULL, import_status_updated_by_user_id = NULL,
              import_status_updated_by_name = NULL, import_status_updated_at = NULL
          WHERE id = #{batch_entry.id}
        SQL
      end.not_to raise_error
      expect do
        connection.execute(<<~SQL)
          UPDATE books_export_batch_entries
          SET import_status = 'not_sent', import_status_updated_by_user_id = #{actor_id},
              import_status_updated_by_name = 'Sample Signer', import_status_updated_at = now()
          WHERE id = #{batch_entry.id}
        SQL
      end.not_to raise_error

      # Refused from not_sent: final (cannot move to any status or change note).
      %w[imported refused never_arrived].each do |status|
        refused(/books_export_batch_entry_status_transition/) do
          connection.execute("UPDATE books_export_batch_entries SET import_status = '#{status}' WHERE id = #{batch_entry.id}")
        end
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute(<<~SQL)
          UPDATE books_export_batch_entries
          SET import_status = 'downloaded', import_status_updated_by_user_id = NULL,
              import_status_updated_by_name = NULL, import_status_updated_at = NULL
          WHERE id = #{batch_entry.id}
        SQL
      end
      refused(/books_export_batch_entry_status_transition/) do
        connection.execute("UPDATE books_export_batch_entries SET import_note = 'Changed' WHERE id = #{batch_entry.id}")
      end
    end
  end

  it "refuses a second open copy, a copy of another company's payroll, an unbalanced one and a bad chain" do
    TenantScope.as_system(reason: "Spec") do
      _account, choice, entry, event = @a[:rows]
      copy = entry.attributes.except("id").merge("revision" => 2)
      second = BooksSignedEntry.create!(copy)
      refused(/books_signed_entry_open/) { BooksSignedEntry.create!(copy.merge("revision" => 3)) }
      refused(/idx_books_signed_entries_revision/) { BooksSignedEntry.create!(copy) }
      refused(/books_signed_entry_payroll/) { BooksSignedEntry.create!(copy.merge("revision" => 1, "pay_period_id" => @b[:period].id)) }
      refused(/balance_check/) { BooksSignedEntry.create!(copy.merge("revision" => 1, "kind" => "payroll_void", "debit_cents" => 99)) }
      refused(/idx_books_signed_entry_events_entry/) { BooksSignedEntryEvent.create!(event.attributes.except("id").merge("event_type" => "exported")) }
      refused(/reason_check/) { BooksSignedEntryEvent.create!(event.attributes.except("id").merge("signed_entry_id" => second.id, "reason" => " ")) }

      other = choice.attributes.except("id").merge("replaces_choice_id" => choice.id)
      refused(/fk_books_account_choices_replaces/) { BooksAccountChoice.create!(other.merge("choice_key" => "category:insurance")) }
      refused(/fk_books_account_choices_account/) { BooksAccountChoice.create!(other.merge("account_id" => @b[:rows].first.id)) }
      refused(/idx_books_account_choices_first/) { BooksAccountChoice.create!(other.merge("replaces_choice_id" => nil)) }
      expect { BooksAccountChoice.create!(other) }.not_to raise_error
      refused(/idx_books_account_choices_replaces/) { BooksAccountChoice.create!(other) }
    end
  end
end
