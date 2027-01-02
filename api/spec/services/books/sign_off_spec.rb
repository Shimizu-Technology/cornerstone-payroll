# frozen_string_literal: true

require "rails_helper"

RSpec.describe Books::SignOff do
  include BooksPayrollHelpers

  let(:company) { create(:company, demo: true, auto_create_fit_check: false) }
  let(:actor) { create(:user, company: company, role: "admin", name: "Sample Signer") }
  let(:period) { simple_books_run }
  let!(:switch) { open_books_switch! }
  let!(:accounts) { match_simple_accounts! }

  def withdraw(copy, reason: "Wrong account")
    token = Books::Exports.summary_for(company, [ copy.id ]).fetch(copy.id).fetch(:seen_token)
    described_class.withdraw!(user: actor, company: company, id: copy.id, reason: reason, seen_token: token)
  end

  it "keeps a full copy that later renames, retirements and answers don't touch" do
    copy = sign_books_entry!(period).reload
    expect(copy).to have_attributes(kind: "payday", source_id: period.id, revision: 1, entry_date: period.pay_date,
      debit_cents: 10_000, credit_cents: 10_000, signed_by: actor, signed_by_name: "Sample Signer")
    expect(copy.lines.map { |row| [ row["account"]["name"], row["account"]["number"], row["side"], row["amount_cents"] ] }).to contain_exactly(
      [ "Payroll:Wages", "6000", "debit", 10_000 ], [ "Guam withholding", nil, "credit", 2_000 ], [ "Payroll checking", nil, "credit", 8_000 ]
    )
    expect(copy.lines).to all(include("source_ids" => include("payroll_item_id")))
    # Anyone can check the copy against its own fingerprint.
    expect(Books::Fingerprint.of(kind: copy.kind, source_id: copy.source_id, date: copy.entry_date, debit_cents: copy.debit_cents,
      credit_cents: copy.credit_cents, lines: copy.lines)).to eq(copy.fingerprint)
    expect(AuditLog.where(action: "books_signed_entry#sign").sole).to have_attributes(user_id: actor.id, company_id: company.id, record_id: copy.id,
      metadata: include("fingerprint" => copy.fingerprint, "pay_period_id" => period.id, "module_switch_id" => switch.id))

    before = copy.attributes
    Books::Accounts.update!(user: actor, company: company, id: accounts[:wages].id, attrs: { name: "Salaries", active: false },
      expected_lock_version: accounts[:wages].lock_version)
    choose_books_account("category:net_pay", books_account("New checking", "asset"))
    expect(copy.reload.attributes).to eq(before)
    expect(books_entries(period).sole.status).to eq("signed")
  end

  it "refuses an entry that isn't ready, changed since it was shown, or was already signed" do
    shown = books_entries(period).sole
    choose_books_account("category:net_pay", books_account("New checking", "asset"))
    expect { sign_books_entry!(period, entry: shown) }.to raise_error(Books::Write::Conflict, described_class::CHANGED)
    expect { sign_books_entry!(period, source_id: 0) }.to raise_error(Books::Write::Conflict, described_class::CHANGED)

    unmatched = books_run(14)
    books_paycheck(unmatched, earnings: { "bonus" => 100 }, bonus: 100)
    post_books_run!(unmatched)
    expect { sign_books_entry!(unmatched) }.to raise_error(Books::Write::Invalid, "Choose an account for Bonus wages.")

    sign_books_entry!(period)
    expect { sign_books_entry!(period) }.to raise_error(Books::Write::Conflict, "Sample Signer already signed this entry.")
    expect(BooksSignedEntry.count).to eq(1)
  end

  it "refuses a payroll that can't make an entry, and one outside the client" do
    draft = create(:pay_period, company: company)
    attrs = { user: actor, company: company, kind: "payday", source_id: draft.id, fingerprint: "x" }
    expect { described_class.sign!(pay_period_id: draft.id, **attrs) }.to raise_error(Books::Write::Invalid, /Only finalized payroll/)
    expect { described_class.sign!(pay_period_id: create(:pay_period, :committed).id, **attrs) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "withdraws with a reason, keeps the old copy, and lets a new one be signed" do
    first = sign_books_entry!(period)
    expect { withdraw(first, reason: "  ") }.to raise_error(Books::Write::Invalid, /Enter a reason/)
    expect(withdraw(first)).to be_withdrawn
    expect(first.reload.event).to have_attributes(reason: "Wrong account", recorded_by: actor)
    expect(AuditLog.where(action: "books_signed_entry#withdraw").sole.metadata).to include("pay_period_id" => period.id, "revision" => 1)
    expect { withdraw(first) }.to raise_error(Books::Write::Conflict, /already withdrawn/)

    expect(books_entries(period).sole.status).to eq("ready")
    expect(sign_books_entry!(period).revision).to eq(2)
    expect(BooksSignedEntry.order(:revision).map(&:withdrawn?)).to eq([ true, false ])
  end

  it "never withdraws or replaces an exported entry" do
    copy = sign_books_entry!(period)
    BooksSignedEntryEvent.create!(company: company, signed_entry: copy, event_type: "exported", recorded_by: actor, recorded_by_name: actor.name)

    expect { withdraw(copy) }.to raise_error(Books::Write::Conflict, "This entry was already exported, so it can't be withdrawn.")
    expect(books_entries(period).sole.status).to eq("signed")
    expect { sign_books_entry!(period) }.to raise_error(Books::Write::Conflict, /already signed/)
  end

  it "says payroll changed after signing and keeps the signed copy" do
    copy = sign_books_entry!(period)
    item = period.payroll_items.sole
    item.payroll_item_earnings.sole.update_columns(category: "overtime")
    choose_books_account("category:wages_overtime", accounts[:wages])

    entry = books_entries(period).sole
    expect(entry).to have_attributes(status: "payroll_changed", signed: copy)
    expect(described_class.signed_message(entry)).to eq("Payroll changed after this was signed. Withdraw the signed entry, then sign the new one.")
    expect { sign_books_entry!(period, entry: entry) }.to raise_error(Books::Write::Conflict, /Payroll changed after this was signed/)

    withdraw(copy, reason: "Payroll changed")
    expect(sign_books_entry!(period)).to have_attributes(revision: 2, payroll_fingerprint: satisfy { |value| value != copy.payroll_fingerprint })
  end

  { register: "Gross pay", liabilities: "Guam income tax withheld" }.each do |name, label|
    it "stops counting as signed while the #{name} tie-out fails, though no line changed" do
      copy = sign_books_entry!(period)
      failing = true
      allow(Books::TieOuts).to receive(:new).and_wrap_original do |original, *args|
        original.call(*args).tap do |ties|
          allow(ties).to receive(name).and_wrap_original { |check| failing ? [ check.call.first.with(payroll_cents: 1) ] : check.call }
        end
      end

      entry = books_entries(period).sole
      expect(entry).to have_attributes(status: "payroll_changed", signed: copy, payroll_fingerprint: copy.payroll_fingerprint)
      expect(entry.missing.pluck(:message)).to eq([ "#{label} in this entry doesn't match the payroll record." ])

      failing = false
      expect(books_entries(period).sole).to have_attributes(status: "signed", missing: [])
    end
  end

  it "still shows the signed copy when payroll can no longer make the entry" do
    copy = sign_books_entry!(period)
    PayPeriodPayDateCorrectionService.call(pay_period: period, new_pay_date: period.pay_date + 1, reason: "Practice date correction", actor: actor)

    entry = books_entries(period).sole
    expect(entry).to have_attributes(status: "payroll_changed", signed: copy, lines: nil, date: copy.entry_date.iso8601)
    expect(withdraw(copy)).to be_withdrawn
  end

  it "signs a void's reversing entry on its own and leaves the payday copy as it was" do
    payday = sign_books_entry!(period)
    void_books_run!(period)
    signed, reversal = books_entries(period)
    expect(signed.status).to eq("signed")

    copy = sign_books_entry!(period, entry: reversal)
    expect(copy).to have_attributes(kind: "payroll_void", revision: 1, debit_cents: 10_000)
    net = [ payday, copy ].flat_map(&:lines).each_with_object(Hash.new(0)) do |row, totals|
      totals[row["account"]["id"]] += row["side"] == "debit" ? row["amount_cents"] : -row["amount_cents"]
    end
    expect(net.values).to all(eq(0))

    expect { withdraw(payday) }.to raise_error(Books::Write::Conflict, "Withdraw the signed reversing entry first.")
    withdraw(copy)
    expect(withdraw(payday)).to be_withdrawn
  end

  it "stops counting a signed reversal while it can't reverse the signed payday, but not for a retired account" do
    sign_books_entry!(period)
    void_books_run!(period)
    sign_books_entry!(period, entry: books_entries(period).last)
    Books::Accounts.update!(user: actor, company: company, id: accounts[:cash].id, attrs: { active: false }, expected_lock_version: accounts[:cash].lock_version)
    expect(books_entries(period).map(&:status)).to eq(%w[signed signed])

    failing = true
    allow(Books::TieOuts).to receive(:new).and_wrap_original do |original, *args|
      original.call(*args).tap do |ties|
        allow(ties).to receive(:register).and_wrap_original { |check| failing ? [ check.call.first.with(payroll_cents: 1) ] : check.call }
      end
    end
    entries = books_entries(period)
    expect(entries.map(&:status)).to eq(%w[payroll_changed payroll_changed])
    expect(entries.last.missing.pluck(:message).sole).to start_with("Withdraw the payday entry and sign it again first.")

    failing = false
    expect(books_entries(period).map(&:status)).to eq(%w[signed signed])
  end

  it "asks for a changed payday to be signed again before its void" do
    sign_books_entry!(period)
    void_books_run!(period)
    period.payroll_items.sole.payroll_item_earnings.sole.update_columns(category: "overtime")

    expect(books_entries(period).last.missing.pluck(:message).sole).to start_with("Withdraw the payday entry and sign it again first.")
  end

  it "stops when the switch is off, or for people without payroll access" do
    entry = books_entries(period).sole
    viewer = books_login("client", client_access_level: "viewer")
    expect { sign_books_entry!(period, entry: entry, user: viewer) }.to raise_error(ActiveRecord::RecordNotFound)
    expect { Books::Accounts.create!(user: viewer, company: company, attrs: { name: "Other", account_type: "asset" }) }
      .to raise_error(Books::Write::Forbidden)

    ModuleSwitch.turn_off!(company, ModuleSwitch::ACCOUNTING_ENTRIES_KEY, actor: actor, expected_id: switch.id, reason: "Practice switch-off")
    expect { sign_books_entry!(period, entry: entry) }.to raise_error(ModuleSwitch::Off)
    expect(BooksSignedEntry.count).to eq(0)
  end
end
