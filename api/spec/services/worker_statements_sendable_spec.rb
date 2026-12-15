# frozen_string_literal: true

require "rails_helper"

# Pay stub links (#880): the sendable list applies its limit after the PDF check.
RSpec.describe WorkerStatements, ".sendable" do
  let(:payroll_statement) { ->(id) { EmployeeStatements::Statement.new(kind: :payroll, document: instance_double(EmployeeDocument, id: id)) } }
  let(:statements) { instance_double(EmployeeStatements) }

  def page(rows, next_page)
    EmployeeStatements::Page.new(statements: rows, years: [], next_page: next_page)
  end

  def entry(id)
    described_class::Entry.new(id: id.to_s, pay_date: Date.new(2026, 11, 27), period_start: nil, period_end: nil)
  end

  before do
    allow(described_class).to receive(:statements_for).and_return(statements)
    rows = ->(range) { range.to_a.reverse.map { |id| payroll_statement.call(id).tap { |row| allow(row).to receive(:withdrawn?).and_return(false) } } }
    # Twenty newest statements have no PDF; the sendable ones are on pages 2 and 3, newest first.
    allow(statements).to receive(:page).with(page: 1).and_return(page(rows.call(100..119), 2))
    allow(statements).to receive(:page).with(page: 2).and_return(page(rows.call(80..99), 3))
    allow(statements).to receive(:page).with(page: 3).and_return(page(rows.call(60..79), nil))
    allow(described_class).to receive(:entry_for) { |_statements, row| entry(row.id) if row.id.to_i < 100 }
  end

  it "keeps reading older pages until it has the limit, so PDF-less newer checks can't hide a sendable stub" do
    ids = described_class.sendable(1, 2, limit: 3).map(&:id)
    expect(ids).to eq(%w[99 98 97])
    expect(statements).to have_received(:page).with(page: 2)
    expect(statements).not_to have_received(:page).with(page: 3)
  end

  it "follows pages to the end when fewer than the limit exist, newest first" do
    allow(described_class).to receive(:entry_for) { |_statements, row| entry(row.id) if [ 85, 61 ].include?(row.id.to_i) }
    expect(described_class.sendable(1, 2, limit: 12).map(&:id)).to eq(%w[85 61])
  end

  it "never reads more than the page cap" do
    allow(statements).to receive(:page) { |**args| page([], args.fetch(:page) + 1) }
    described_class.sendable(1, 2, limit: 12)
    expect(statements).to have_received(:page).exactly(described_class::SENDABLE_MAX_PAGES).times
  end
end
