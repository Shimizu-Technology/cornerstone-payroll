# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261214064901_create_worker_statement_delivery")

RSpec.describe CreateWorkerStatementDelivery do
  def savepoint(&block)
    ApplicationRecord.transaction(requires_new: true, &block)
  end

  def migrate(direction)
    migration = described_class.new
    migration.suppress_messages { migration.public_send(direction) }
  end

  [ false, true ].each do |enforced|
    it "reverses and reinstalls both tables, their guards and tenant policies with enforcement #{enforced}" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE non_employee_checks ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE non_employee_checks FORCE ROW LEVEL SECURITY")
        end

        migrate(:down)
        expect(connection.table_exists?(:worker_statement_links)).to be(false)
        expect(connection.table_exists?(:worker_statement_requests)).to be(false)

        migrate(:up)
        expect(connection.check_constraints(:worker_statement_requests).map(&:name)).to include(
          "worker_statement_requests_resolution_check", "worker_statement_requests_status_check"
        )
        expect(connection.check_constraints(:worker_statement_links).map(&:name)).to include(
          "worker_statement_links_token_digest_check", "worker_statement_links_uses_check", "worker_statement_links_emailed_check"
        )
        expect(connection.indexes(:worker_statement_requests).find { |index| index.name == "idx_worker_statement_requests_one_open" })
          .to have_attributes(unique: true, where: "((status)::text = 'open'::text)")
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        status = RlsDatabase.table_status(connection).index_by { |row| row.fetch("table") }
        %w[worker_statement_links worker_statement_requests].each do |table|
          expect(status.fetch(table)).to include("policy" => true, "enabled" => enforced, "forced" => enforced)
        end
      end
    end
  end

  it "refuses to roll back while a request or a link is retained" do
    company = create(:company)
    employee = TenantScope.as_system(reason: "Fixture") { create(:employee, company: company) }
    staff = create(:user, role: :admin, company: company, organization: company.organization)

    ApplicationRecord.with_connection do |connection|
      TenantScope.with_company(company.id) do
        WorkerStatementRequest.create!(company: company, employee: employee)
        expect { savepoint { migrate(:down) } }.to raise_error(ActiveRecord::IrreversibleMigration, /delivery history must be retained/)
        expect(connection.table_exists?(:worker_statement_requests)).to be(true)

        WorkerStatementRequest.delete_all
        WorkerStatementLink.create!(
          company_id: company.id, employee_id: employee.id, origin: "self", sent_by_user_id: staff.id,
          statement_ref: "12", pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, token_digest: "d" * 64,
          expires_at: 1.day.from_now, max_uses: 3
        )
        expect { savepoint { migrate(:down) } }.to raise_error(ActiveRecord::IrreversibleMigration, /delivery history must be retained/)
        expect(connection.table_exists?(:worker_statement_links)).to be(true)
      end
    end
  end

  it "holds one open request per worker, a reason on every dismissal and only token digests" do
    company = create(:company)
    employee = TenantScope.as_system(reason: "Fixture") { create(:employee, company: company) }
    other = TenantScope.as_system(reason: "Fixture") { create(:employee, company: company) }
    staff = create(:user, role: :admin, company: company, organization: company.organization)

    TenantScope.with_company(company.id) do
      WorkerStatementRequest.create!(company: company, employee: employee)
      expect { savepoint { WorkerStatementRequest.create!(company: company, employee: employee) } }.to raise_error(ActiveRecord::RecordNotUnique)
      request = WorkerStatementRequest.open.sole
      expect do
        savepoint do
          request.update_columns(status: "dismissed", resolved_by_user_id: staff.id, resolved_at: Time.current, resolution_reason: "  ")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /worker_statement_requests_resolution_check/)
      # A missing reason must not slip through SQL's three-valued logic.
      expect do
        savepoint do
          request.update_columns(status: "dismissed", resolved_by_user_id: staff.id, resolved_at: Time.current, resolution_reason: nil)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /worker_statement_requests_resolution_check/)

      attributes = {
        company_id: company.id, employee_id: employee.id, origin: "staff", sent_by_user_id: staff.id, statement_ref: "12",
        pay_date: Date.new(2026, 11, 27), recipient_digest: "c" * 64, expires_at: 1.day.from_now, max_uses: 3
      }
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "raw-token-value")) } }
        .to raise_error(ActiveRecord::StatementInvalid, /worker_statement_links_token_digest_check/)
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "d" * 64, statement_ref: "1 OR 1=1")) } }
        .to raise_error(ActiveRecord::StatementInvalid, /worker_statement_links_statement_ref_check/)
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "e" * 64, use_count: 4)) } }
        .to raise_error(ActiveRecord::StatementInvalid, /worker_statement_links_uses_check/)
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "f" * 64, origin: "self", request_id: request.id)) } }
        .to raise_error(ActiveRecord::StatementInvalid, /worker_statement_links_self_request_check/)

      # A link can only name a request for its own worker.
      others_request = WorkerStatementRequest.create!(company: company, employee: other)
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "a" * 64, request_id: others_request.id)) } }
        .to raise_error(ActiveRecord::InvalidForeignKey, /fk_worker_statement_links_request/)
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "b" * 64, request_id: request.id)) } }
        .not_to raise_error
      expect { savepoint { WorkerStatementLink.create!(attributes.merge(token_digest: "9" * 64)) } }.not_to raise_error
    end
  end
end
