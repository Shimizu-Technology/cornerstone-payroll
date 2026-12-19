# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationLock do
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }

  def capture_org_lock_sql
    queries = []
    callback = lambda do |_name, _start, _finish, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name] == "SCHEMA"
      next unless sql.include?('"organizations"') && sql.match?(/\bFOR\s+(KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/)

      queries << sql
    end
    result = ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    [ result, queries ]
  end

  describe ".normalize_mode and strength lattice" do
    it "orders FOR KEY SHARE < FOR SHARE < FOR NO KEY UPDATE < FOR UPDATE" do
      expect(described_class::STRENGTHS).to eq(
        "FOR KEY SHARE" => 1,
        "FOR SHARE" => 2,
        "FOR NO KEY UPDATE" => 3,
        "FOR UPDATE" => 4
      )
      expect(described_class.normalize_mode("  for   share ")).to eq("FOR SHARE")
      expect(described_class.normalize_mode("for no key update")).to eq("FOR NO KEY UPDATE")
    end

    it "rejects unsupported lock modes" do
      [ nil, true, "", "FOR SHARE SKIP LOCKED", "EXCLUSIVE", :for_update ].each do |bad_mode|
        expect { described_class.normalize_mode(bad_mode) }.to raise_error(ArgumentError, /Unsupported organization lock mode/)
      end
    end
  end

  describe "strength lattice enforcement inside a transaction" do
    it "satisfies equal and weaker nested requests without issuing redundant lock queries" do
      ApplicationRecord.transaction do
        _first, first_sql = capture_org_lock_sql do
          described_class.acquire!(organization.id, mode: "FOR UPDATE")
        end
        expect(first_sql.size).to eq(1)
        expect(first_sql.first).to include("FOR UPDATE")
        expect(described_class.held_mode(organization.id)).to eq("FOR UPDATE")

        %w[FOR\ UPDATE FOR\ NO\ KEY\ UPDATE FOR\ SHARE FOR\ KEY\ SHARE].each do |weaker_or_equal|
          locked, nested_sql = capture_org_lock_sql do
            described_class.acquire!(organization.id, mode: weaker_or_equal)
          end
          expect(locked.id).to eq(organization.id)
          expect(nested_sql).to be_empty
          expect(described_class.held_mode(organization.id)).to eq("FOR UPDATE")
        end
      end
    end

    it "raises NestedUpgradeError immediately on every weaker-to-stronger nested transition without issuing SQL" do
      organization # materialize before savepoint rollbacks
      upgrades = [
        [ "FOR KEY SHARE", "FOR SHARE" ],
        [ "FOR KEY SHARE", "FOR NO KEY UPDATE" ],
        [ "FOR KEY SHARE", "FOR UPDATE" ],
        [ "FOR SHARE", "FOR NO KEY UPDATE" ],
        [ "FOR SHARE", "FOR UPDATE" ],
        [ "FOR NO KEY UPDATE", "FOR UPDATE" ]
      ]

      upgrades.each do |initial_mode, stronger_mode|
        ApplicationRecord.transaction(requires_new: true) do
          described_class.acquire!(organization.id, mode: initial_mode)

          _, upgrade_sql = capture_org_lock_sql do
            expect do
              described_class.acquire!(organization.id.to_s, mode: stronger_mode)
            end.to raise_error(described_class::NestedUpgradeError) { |error|
              expect(error.organization_id).to eq(organization.id)
              expect(error.held_mode).to eq(initial_mode)
              expect(error.requested_mode).to eq(stronger_mode)
            }
          end
          expect(upgrade_sql).to be_empty
          expect(described_class.held_mode(organization.id)).to eq(initial_mode)
          raise ActiveRecord::Rollback
        end
      end
    end

    it "tracks lock strength independently per organization_id" do
      ApplicationRecord.transaction do
        described_class.acquire!(organization.id, mode: "FOR KEY SHARE")
        locked_other = described_class.acquire!(other_organization.id, mode: "FOR UPDATE")

        expect(locked_other.id).to eq(other_organization.id)
        expect(described_class.held_mode(organization.id)).to eq("FOR KEY SHARE")
        expect(described_class.held_mode(other_organization.id)).to eq("FOR UPDATE")
      end
    end

    it "reloads an Organization instance via .with_lock and fails fast on nested upgrades" do
      organization.update_columns(name: "Before Reload")
      stale = Organization.find(organization.id)
      Organization.where(id: organization.id).update_all(name: "Updated In DB")

      described_class.with_lock(stale, mode: "FOR UPDATE") do |locked|
        expect(locked).to equal(stale)
        expect(stale.name).to eq("Updated In DB")
        expect(described_class.held_mode(organization.id)).to eq("FOR UPDATE")
      end

      ApplicationRecord.transaction do
        described_class.acquire!(organization.id, mode: "FOR SHARE")
        expect do
          described_class.with_lock(organization, mode: "FOR UPDATE", requires_new: true) { :never }
        end.to raise_error(described_class::NestedUpgradeError, /FOR SHARE to FOR UPDATE/)
      end
    end

    it "handles .acquire (optional) without recording missing rows" do
      ApplicationRecord.transaction do
        expect(described_class.acquire(-999_999, mode: "FOR SHARE")).to be_nil
        expect(described_class.held_mode(-999_999)).to be_nil
        expect(described_class.acquire(nil, mode: "FOR SHARE")).to be_nil
      end
    end

    it "raises before reloading or locking when given a dirty Organization record" do
      original_name = organization.name
      organization.name = "Unsaved Rename"

      ApplicationRecord.transaction do
        _, acquire_sql = capture_org_lock_sql do
          expect do
            described_class.acquire!(organization, mode: "FOR SHARE")
          end.to raise_error(RuntimeError, /Locking a record with unpersisted changes is not supported/)
        end
        expect(acquire_sql).to be_empty
        expect(described_class.held_mode(organization.id)).to be_nil
        expect(organization.name).to eq("Unsaved Rename")

        expect do
          described_class.acquire(organization, mode: "FOR SHARE")
        end.to raise_error(RuntimeError, /Locking a record with unpersisted changes is not supported/)

        expect do
          described_class.with_lock(organization, mode: "FOR UPDATE", requires_new: true) { :never }
        end.to raise_error(RuntimeError, /Locking a record with unpersisted changes is not supported/)

        # Even when the lock is already held in the current transaction (re-entrant reload path),
        # passing a dirty record raises instead of silently discarding in-memory changes.
        described_class.acquire!(organization.id, mode: "FOR UPDATE")
        expect do
          described_class.acquire!(organization, mode: "FOR SHARE")
        end.to raise_error(RuntimeError, /Locking a record with unpersisted changes is not supported/)
        expect(organization.name).to eq("Unsaved Rename")
      end

      expect(organization.reload.name).to eq(original_name)
    end
  end

  describe ".lock_all!" do
    it "locks unheld IDs in ascending :id order, skips already-held IDs, and fails fast before issuing SQL if any ID would upgrade" do
      low_org, high_org = [ organization, other_organization ].sort_by(&:id)
      ids = [ high_org.id, low_org.id ]

      ApplicationRecord.transaction do
        described_class.acquire!(low_org.id, mode: "FOR SHARE")

        # Upgrade on one of the IDs raises before locking the other ID.
        _, upgrade_sql = capture_org_lock_sql do
          expect do
            described_class.lock_all!(ids, mode: "FOR NO KEY UPDATE")
          end.to raise_error(described_class::NestedUpgradeError) { |error|
            expect(error.organization_id).to eq(low_org.id)
          }
        end
        expect(upgrade_sql).to be_empty
        expect(described_class.held_mode(high_org.id)).to be_nil

        # Equal mode locks only the missing higher org and returns both in ascending :id order.
        rows, lock_sql = capture_org_lock_sql do
          described_class.lock_all!(ids, mode: "FOR SHARE")
        end
        expect(rows.map(&:id)).to eq([ low_org.id, high_org.id ])
        expect(lock_sql.size).to eq(1)
        expect(described_class.held_mode(high_org.id)).to eq("FOR SHARE")

        # return_records: false issues zero SQL when all IDs are already held.
        all_queries = []
        sub = ->(*, payload) { all_queries << payload[:sql].to_s unless payload[:name] == "SCHEMA" }
        ActiveSupport::Notifications.subscribed(sub, "sql.active_record") do
          described_class.lock_all!(ids, mode: "FOR KEY SHARE", return_records: false)
        end
        expect(all_queries).to be_empty
      end
    end

    it "raises OutOfOrderLockError before issuing SQL when acquiring a lower unheld ID while a higher ID is held" do
      low_org, high_org = [ organization, other_organization ].sort_by(&:id)

      ApplicationRecord.transaction do
        described_class.acquire!(high_org.id, mode: "FOR SHARE")

        _, lock_sql = capture_org_lock_sql do
          expect do
            described_class.lock_all!([ low_org.id, high_org.id ], mode: "FOR SHARE")
          end.to raise_error(described_class::OutOfOrderLockError) { |error|
            expect(error.requested_organization_ids).to eq([ low_org.id ])
            expect(error.held_organization_ids).to eq([ high_org.id ])
          }
        end
        expect(lock_sql).to be_empty
        expect(described_class.held_mode(low_org.id)).to be_nil

        # Blocking single-row acquire! on a lower unheld ID also fails fast without SQL.
        _, single_sql = capture_org_lock_sql do
          expect do
            described_class.acquire!(low_org.id, mode: "FOR SHARE")
          end.to raise_error(described_class::OutOfOrderLockError)
        end
        expect(single_sql).to be_empty

        # Re-entering the already-held higher ID at <= mode succeeds without error.
        expect(described_class.lock_all!([ high_org.id ], mode: "FOR KEY SHARE").map(&:id)).to eq([ high_org.id ])

        # Non-blocking SKIP LOCKED cannot deadlock and remains permitted.
        expect(described_class.acquire(low_org.id, mode: "FOR KEY SHARE", skip_locked: true).id).to eq(low_org.id)
      end

      # Acquiring a higher unheld ID when only a lower ID is held is allowed, as is re-entering both at <= mode.
      ApplicationRecord.transaction do
        described_class.acquire!(low_org.id, mode: "FOR SHARE")
        rows = described_class.lock_all!([ low_org.id, high_org.id ], mode: "FOR SHARE")
        expect(rows.map(&:id)).to eq([ low_org.id, high_org.id ])

        reentered, reenter_sql = capture_org_lock_sql do
          described_class.lock_all!([ low_org.id ], mode: "FOR KEY SHARE")
        end
        expect(reentered.map(&:id)).to eq([ low_org.id ])
        expect(reenter_sql).to be_empty
      end
    end
  end

  describe "transaction commit, rollback, and savepoint lifecycle cleanup" do
    it "clears held state on commit and rollback and handles savepoint rollback vs savepoint commit accurately" do
      # 1. Commit clears registry.
      ApplicationRecord.transaction do
        described_class.acquire!(organization.id, mode: "FOR KEY SHARE")
        expect(described_class.held_mode(organization.id)).to eq("FOR KEY SHARE")
      end
      expect(described_class.held_mode(organization.id)).to be_nil

      # 2. Rollback clears registry.
      ApplicationRecord.transaction do
        described_class.acquire!(organization.id, mode: "FOR KEY SHARE")
        expect(described_class.held_mode(organization.id)).to eq("FOR KEY SHARE")
        raise ActiveRecord::Rollback
      end
      expect(described_class.held_mode(organization.id)).to be_nil

      # 3. Savepoint rollback clears ONLY the savepoint's lock, allowing the parent to take a stronger lock.
      ApplicationRecord.transaction do
        ApplicationRecord.connection.select_value("SELECT 1")
        ApplicationRecord.transaction(requires_new: true) do
          described_class.acquire!(organization.id, mode: "FOR KEY SHARE")
          expect(described_class.held_mode(organization.id)).to eq("FOR KEY SHARE")
          raise ActiveRecord::Rollback
        end
        expect(described_class.held_mode(organization.id)).to be_nil
        expect { described_class.acquire!(organization.id, mode: "FOR UPDATE") }.not_to raise_error
        expect(described_class.held_mode(organization.id)).to eq("FOR UPDATE")
      end
      expect(described_class.held_mode(organization.id)).to be_nil

      # 4. Savepoint commit retains the lock until the parent transaction commits or rolls back.
      ApplicationRecord.transaction do
        ApplicationRecord.connection.select_value("SELECT 1")
        ApplicationRecord.transaction(requires_new: true) do
          described_class.acquire!(organization.id, mode: "FOR KEY SHARE")
        end
        expect(described_class.held_mode(organization.id)).to eq("FOR KEY SHARE")
        expect do
          described_class.acquire!(organization.id, mode: "FOR SHARE")
        end.to raise_error(described_class::NestedUpgradeError)
        raise ActiveRecord::Rollback
      end
      expect(described_class.held_mode(organization.id)).to be_nil

      # Next transaction starts clean and can acquire FOR UPDATE.
      ApplicationRecord.transaction do
        expect { described_class.acquire!(organization.id, mode: "FOR UPDATE") }.not_to raise_error
      end
      expect(described_class.held_mode(organization.id)).to be_nil
    end

    it "does not leak a released savepoint lock into the next transaction when an outer after_commit callback raises" do
      after_commit_boom = Class.new(StandardError)
      inner_tx = nil

      expect do
        Organization.transaction do
          # Register an earlier after_commit callback on the outer transaction so it raises
          # before callbacks forwarded from the released savepoint can execute.
          Organization.connection.current_transaction.after_commit { raise after_commit_boom, "outer after_commit failed" }
          Organization.connection.select_value("SELECT 1")

          Organization.transaction(requires_new: true) do
            inner_tx = Organization.connection.current_transaction
            described_class.acquire!(organization, mode: "FOR SHARE")
          end

          # Lock remains active in the outer transaction until it commits.
          expect(described_class.held_mode(organization.id)).to eq("FOR SHARE")
        end
      end.to raise_error(after_commit_boom, "outer after_commit failed")

      expect(inner_tx.state).to be_committed
      expect(inner_tx.state).not_to be_fully_committed

      # Next transaction on the same pooled connection starts completely clean.
      Organization.transaction do
        expect(described_class.held_mode(organization.id)).to be_nil

        _, share_sql = capture_org_lock_sql do
          described_class.acquire!(organization, mode: "FOR SHARE")
        end
        expect(share_sql.size).to eq(1)
        expect(share_sql.first).to include("FOR SHARE")
      end

      Organization.transaction do
        expect(described_class.held_mode(organization.id)).to be_nil
        expect { described_class.acquire!(organization, mode: "FOR UPDATE") }.not_to raise_error
      end
    end
  end

  context "with non-transactional RealTransaction lifecycle", :postgres_concurrency do
    self.use_transactional_tests = false

    it "evicts a released SavepointTransaction lock across RealTransactions when an outer after_commit raises" do
      after_commit_boom = Class.new(StandardError)
      org = nil
      TenantScope.as_system(reason: "Create non-transactional OrganizationLock spec fixture") do
        org = create(:organization, slug: "org-lock-real-tx-#{SecureRandom.hex(6)}")
      end
      outer_tx = nil
      inner_tx = nil

      begin
        expect(Organization.connection.open_transactions).to eq(0)

        expect do
          Organization.transaction do
            outer_tx = Organization.connection.current_transaction
            stack = Organization.connection.transaction_manager.instance_variable_get(:@stack)
            expect(stack).to be_an(Array)
            expect(stack.first).to equal(outer_tx)
            expect(outer_tx).to be_a(ActiveRecord::ConnectionAdapters::RealTransaction)

            outer_tx.after_commit { raise after_commit_boom, "real tx after_commit failed" }
            Organization.connection.select_value("SELECT 1")

            Organization.transaction(requires_new: true) do
              inner_tx = Organization.connection.current_transaction
              expect(inner_tx).to be_a(ActiveRecord::ConnectionAdapters::SavepointTransaction)
              described_class.acquire!(org, mode: "FOR SHARE")
            end

            expect(described_class.held_mode(org.id)).to eq("FOR SHARE")
          end
        end.to raise_error(after_commit_boom, "real tx after_commit failed")

        expect(outer_tx.state).to be_fully_committed
        expect(inner_tx.state).to be_committed
        expect(inner_tx.state).not_to be_fully_committed
        expect(Organization.connection.open_transactions).to eq(0)

        # Immediately open the next RealTransaction on the same pooled connection without
        # calling held_mode while open_transactions == 0, matching real connection reuse.
        Organization.transaction do
          expect(described_class.held_mode(org.id)).to be_nil

          _, share_sql = capture_org_lock_sql do
            described_class.acquire!(org, mode: "FOR SHARE")
          end
          expect(share_sql.size).to eq(1)
          expect(share_sql.first).to include("FOR SHARE")
        end

        Organization.transaction do
          expect(described_class.held_mode(org.id)).to be_nil

          _, update_sql = capture_org_lock_sql do
            described_class.acquire!(org, mode: "FOR UPDATE")
          end
          expect(update_sql.size).to eq(1)
          expect(update_sql.first).to include("FOR UPDATE")
        end
      ensure
        if org
          TenantScope.as_system(reason: "Clean up non-transactional OrganizationLock spec fixture") do
            Organization.where(id: org.id).update_all(primary_company_id: nil)
            FinanceBook.where(organization_id: org.id).delete_all
            Organization.where(id: org.id).delete_all
          end
        end
      end
    end
  end

  context "with resolve_transaction_owners against the live TransactionManager stack", :postgres_concurrency do
    self.use_transactional_tests = false

    def owners_for(tx)
      described_class.send(:resolve_transaction_owners, Organization.connection, tx)
    end

    # Fails if lookup silently falls back to walking @parent_transaction.
    before { allow(described_class).to receive(:parent_transaction_for).and_raise("stack lookup missed the transaction") }

    it "finds a top-level RealTransaction in @stack as its own commit owner and root" do
      expect(Organization.connection.open_transactions).to eq(0)

      Organization.transaction do
        real_tx = Organization.connection.current_transaction
        expect(real_tx).to be_a(ActiveRecord::ConnectionAdapters::RealTransaction)
        expect(Organization.connection.transaction_manager.instance_variable_get(:@stack)).to eq([ real_tx ])

        commit_owner, root_tx = owners_for(real_tx)
        expect(commit_owner).to equal(real_tx)
        expect(root_tx).to equal(real_tx)
      end
    end

    it "resolves a nested SavepointTransaction to the RealTransaction that commits it, or to itself under a non-joinable parent" do
      Organization.transaction do
        real_tx = Organization.connection.current_transaction
        # Materialize the parent so requires_new opens a savepoint, not a RestartParentTransaction.
        Organization.connection.select_value("SELECT 1")

        Organization.transaction(requires_new: true) do
          savepoint_tx = Organization.connection.current_transaction
          expect(savepoint_tx).to be_a(ActiveRecord::ConnectionAdapters::SavepointTransaction)
          expect(Organization.connection.transaction_manager.instance_variable_get(:@stack)).to eq([ real_tx, savepoint_tx ])

          commit_owner, root_tx = owners_for(savepoint_tx)
          expect(commit_owner).to equal(real_tx)
          expect(root_tx).to equal(real_tx)
        end
      end

      Organization.transaction(joinable: false) do
        real_tx = Organization.connection.current_transaction
        Organization.connection.select_value("SELECT 1")

        Organization.transaction(requires_new: true) do
          savepoint_tx = Organization.connection.current_transaction
          expect(savepoint_tx).to be_a(ActiveRecord::ConnectionAdapters::SavepointTransaction)

          commit_owner, root_tx = owners_for(savepoint_tx)
          expect(commit_owner).to equal(savepoint_tx)
          expect(root_tx).to equal(real_tx)
        end
      end
    end
  end

  describe "PayPeriod#with_financial_lock" do
    it "raises PayPeriod::OrganizationChanged when the company's organization changes before locking" do
      company = create(:company, organization: organization)
      pay_period = create(:pay_period, company: company)
      yielded = false

      allow(described_class).to receive(:acquire!).and_wrap_original do |original, org_id, **kwargs|
        Company.where(id: company.id).update_all(organization_id: other_organization.id)
        original.call(org_id, **kwargs)
      end

      expect do
        pay_period.with_financial_lock { yielded = true }
      end.to raise_error(
        PayPeriod::OrganizationChanged,
        /Company ##{company.id} organization changed from #{organization.id} to #{other_organization.id}/
      )
      expect(yielded).to be(false)
    end
  end

  describe "static guard against unguarded raw Organization row locks" do
    # Associations on Organization whose `.lock` locks child rows, not organizations.
    ORGANIZATION_CHILD_ASSOCIATIONS = %w[
      companies
      company_assignments
      employee_placeholder_emails
      expense_artifacts
      expense_payments
      expense_vendors
      expenses
      finance_books
      invoice_artifacts
      invoice_billing_profiles
      invoice_chat_sessions
      invoice_credit_notes
      invoice_deliveries
      invoice_events
      invoice_number_sequences
      invoice_payments
      invoice_recipients
      invoice_recurrences
      invoice_send_schedules
      invoices
      printer_profiles
      tax_staff_access_grants
      user_printer_profile_selections
      users
    ].freeze

    def collapse_ruby_statements(source)
      statements = []
      current_line = nil
      current_text = +""
      previous_continued = false

      source.each_line.with_index(1) do |raw_line, line_no|
        code = raw_line.sub(/(?:\A|\s)#.*$/, "").strip
        if code.empty?
          if current_line && !previous_continued
            statements << [ current_line, current_text ]
            current_line = nil
            current_text = +""
          end
          next
        end

        starts_continuation = code.start_with?(".", "&.", ")")
        if current_line && (previous_continued || starts_continuation)
          current_text << " " << code
        else
          statements << [ current_line, current_text ] if current_line
          current_line = line_no
          current_text = +code
        end

        previous_continued = code.end_with?(".", "&.", "(", ",", "\\")
      end

      statements << [ current_line, current_text ] if current_line

      statements.flat_map do |line_no, text|
        text.split(";").map { |part| [ line_no, part.strip ] }.reject { |_, part| part.empty? }
      end
    end

    def find_unguarded_org_locks(source, rel_path:)
      offenders = []
      assoc_pattern = ORGANIZATION_CHILD_ASSOCIATIONS.join("|")

      collapse_ruby_statements(source).each do |line_no, stmt|
        # 1. Direct Organization class/relation lock chains (single-line or multiline,
        #    including nested parentheses like Organization.where(id: Array(ids)).lock(...)):
        if stmt.match?(/\bOrganization\b\s*&?\.(?:[^\n;]*?&?\.)?(?:lock!?|with_lock)\b/)
          offenders << "#{rel_path}:#{line_no}: direct Organization relation lock"
        end

        # 2. Joins to organization/organizations combined with .lock / .lock! / .with_lock:
        if stmt.match?(/&?\.(?:joins|left_joins|left_outer_joins)\s*\([^;]*?(?::organizations?\b|["']organizations?["'])/) &&
            stmt.match?(/&?\.(?:lock!?|with_lock)\b/)
          offenders << "#{rel_path}:#{line_no}: joined Organization relation lock"
        end

        # 3. Instance receiver named *organization / *org calling .lock!, .lock(...), .with_lock, or .reload(lock: ...),
        #    excluding child-association chains like `organization.users.lock`.
        if stmt.match?(/(?:^|[^\w:])(?:@?(?:[a-z_]*organization|locked_org|source_org|dest_org|target_org|parent_org))\s*&?\.(?:lock!|with_lock\b|lock\s*\(|reload\s*\([^;]*\block\s*:)/)
          unless stmt.match?(/\.(?:#{assoc_pattern})\b/)
            offenders << "#{rel_path}:#{line_no}: #{stmt}"
          end
        end

        # 4. Bare self-lock calls inside Organization model:
        if rel_path == "app/models/organization.rb" &&
            stmt.match?(/\A\s*(?:self\.)?(?:with_lock\b|lock!|lock\s*\(|reload\s*\([^;]*\block\s*:)/)
          offenders << "#{rel_path}:#{line_no}: #{stmt}"
        end

        # 5. Raw SQL row locks on organizations table:
        if stmt.match?(/FROM\s+"?organizations"?\b.*\bFOR\s+(?:KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/i)
          offenders << "#{rel_path}:#{line_no}: raw SQL lock on organizations"
        end
      end

      offenders.uniq
    end

    it "detects single-line, nested-paren, relation, join, multiline, instance, self, and raw-SQL Organization locks while ignoring safe code" do
      bad_samples = [
        'Organization.lock("FOR SHARE").find(id)',
        'Organization.where(id: Array(ids)).lock("FOR SHARE")',
        "Organization.where(id: ids.map(&:to_i)).order(:id).lock",
        "Organization.includes(:companies).lock.find(id)",
        "Organization.all.lock.find(id)",
        "Organization\n  .where(id: Array(ids))\n  .order(:id)\n  .lock(\"FOR KEY SHARE\")\n  .load",
        "Organization.where(\n  id: Array(ids)\n).lock(\"FOR SHARE\")",
        "Company.joins(:organization).lock",
        'User.joins(:organizations).where(active: true).lock("FOR SHARE")',
        "Company\n  .joins(:organization)\n  .where(id: id)\n  .with_lock { :work }",
        "organization.lock!",
        'company.organization.lock!("FOR NO KEY UPDATE")',
        "@organization.with_lock { :work }",
        'organization.reload(lock: "FOR SHARE")',
        'execute("SELECT * FROM organizations WHERE id = 1 FOR UPDATE")'
      ]

      bad_samples.each do |snippet|
        expect(find_unguarded_org_locks(snippet, rel_path: "app/services/example.rb")).not_to be_empty,
          "Expected static guard to flag:\n#{snippet}"
      end

      model_sample = "  with_lock do\n    self.lock!\n  end\n"
      expect(find_unguarded_org_locks(model_sample, rel_path: "app/models/organization.rb").size).to eq(2)

      safe_sample = <<~RUBY
        # Organization.lock("FOR SHARE").find(id)
        # Company.joins(:organization).lock
        OrganizationLock.acquire!(organization.id, mode: "FOR SHARE")
        OrganizationLock.lock_all!(org_ids, mode: "FOR KEY SHARE", return_records: false)
        organization.users.active.lock.index_by(&:id)
        current_company.organization.printer_profiles.active.lock.find(id)
      RUBY
      expect(find_unguarded_org_locks(safe_sample, rel_path: "app/services/example.rb")).to be_empty
    end

    it "flags zero unguarded raw Organization row locks across app/ and lib/ outside OrganizationLock" do
      offenders = []

      Dir.glob(Rails.root.join("{app,lib}/**/*.rb")).sort.each do |file|
        rel_path = Pathname.new(file).relative_path_from(Rails.root).to_s
        next if rel_path == "app/services/organization_lock.rb"

        offenders.concat(find_unguarded_org_locks(File.read(file, encoding: "UTF-8"), rel_path: rel_path))
      end

      expect(offenders).to be_empty,
        "Found unguarded raw Organization row locks outside OrganizationLock:\n#{offenders.join("\n")}"
    end
  end
end
