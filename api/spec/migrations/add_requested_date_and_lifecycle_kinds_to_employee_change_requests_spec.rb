# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261227160000_add_requested_date_and_lifecycle_kinds_to_employee_change_requests")

RSpec.describe AddRequestedDateAndLifecycleKindsToEmployeeChangeRequests do
  let(:connection) { ActiveRecord::Base.connection }
  let(:company) { create(:company) }
  let(:requester) { create(:user, company: company, role: "client") }

  def migrate(direction)
    described_class.new.migrate(direction)
    EmployeeChangeRequest.reset_column_information
  end

  def row(id)
    connection.select_one("SELECT request_kind, status, proposed_changes::text, original_values::text FROM employee_change_requests WHERE id = #{Integer(id)}")
  end

  def insert_kind(kind, date)
    with_date = connection.column_exists?(:employee_change_requests, :requested_effective_on)
    connection.execute(<<~SQL.squish)
      INSERT INTO employee_change_requests (company_id, employee_id, request_kind, #{'requested_effective_on, ' if with_date}status,
        proposed_changes, original_values, direct_changes_applied, created_at, updated_at)
      VALUES (#{company.id}, #{create(:employee, company: company).id}, #{connection.quote(kind)},
        #{"#{date ? connection.quote(date) : 'NULL'}, " if with_date}3, '{"last_day":"2026-12-28"}', '{}', '{}', NOW(), NOW())
    SQL
  end

  after { EmployeeChangeRequest.reset_column_information }

  it "keeps existing rows unchanged down and up, and refuses to roll back once a new kind is used" do
    update = create(:employee_change_request, company: company, employee: create(:employee, company: company),
      requested_by: requester, proposed_changes: { pay_rate: 18.0 }, original_values: { pay_rate: 15.0 })
    hire = create(:employee_change_request, company: company, employee: create(:employee, company: company),
      requested_by: requester, request_kind: "create", status: :approved,
      proposed_changes: { status: "active" }, original_values: { status: "inactive" })
    before = [ row(update.id), row(hire.id) ]

    migrate(:down)
    expect(connection.column_exists?(:employee_change_requests, :requested_effective_on)).to be(false)
    expect([ row(update.id), row(hire.id) ]).to eq(before)
    expect { connection.transaction(requires_new: true) { insert_kind("termination", nil) } }
      .to raise_error(ActiveRecord::StatementInvalid, /employee_change_requests_kind_check/)

    migrate(:up)
    expect([ row(update.id), row(hire.id) ]).to eq(before)
    expect(EmployeeChangeRequest.where(requested_effective_on: nil).count).to eq(2)
    # A leaving needs its date; a W-4 or new hire never carries one.
    expect { connection.transaction(requires_new: true) { insert_kind("termination", nil) } }
      .to raise_error(ActiveRecord::StatementInvalid, /employee_change_requests_requested_on_check/)
    expect { connection.transaction(requires_new: true) { insert_kind("create", "2026-12-28") } }
      .to raise_error(ActiveRecord::StatementInvalid, /employee_change_requests_requested_on_check/)
    expect { connection.transaction(requires_new: true) { insert_kind("quit", "2026-12-28") } }
      .to raise_error(ActiveRecord::StatementInvalid, /employee_change_requests_kind_check/)

    insert_kind("termination", "2026-12-28")
    expect { described_class.new.migrate(:down) }.to raise_error(ActiveRecord::IrreversibleMigration, /Roll forward instead/)
    expect(connection.column_exists?(:employee_change_requests, :requested_effective_on)).to be(true)
  end
end
