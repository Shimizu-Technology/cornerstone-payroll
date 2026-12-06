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
  end

  describe ".lock_all!" do
    it "locks unheld IDs in ascending :id order, skips already-held IDs, and fails fast before issuing SQL if any ID would upgrade" do
      ids = [ other_organization.id, organization.id ]

      ApplicationRecord.transaction do
        described_class.acquire!(organization.id, mode: "FOR SHARE")

        # Upgrade on one of the IDs raises before locking the other ID.
        _, upgrade_sql = capture_org_lock_sql do
          expect do
            described_class.lock_all!(ids, mode: "FOR NO KEY UPDATE")
          end.to raise_error(described_class::NestedUpgradeError) { |error|
            expect(error.organization_id).to eq(organization.id)
          }
        end
        expect(upgrade_sql).to be_empty
        expect(described_class.held_mode(other_organization.id)).to be_nil

        # Equal mode locks only the missing org and returns both in ascending :id order.
        rows, lock_sql = capture_org_lock_sql do
          described_class.lock_all!(ids, mode: "FOR SHARE")
        end
        expect(rows.map(&:id)).to eq(ids.sort)
        expect(lock_sql.size).to eq(1)
        expect(described_class.held_mode(other_organization.id)).to eq("FOR SHARE")

        # return_records: false issues zero SQL when all IDs are already held.
        all_queries = []
        sub = ->(*, payload) { all_queries << payload[:sql].to_s unless payload[:name] == "SCHEMA" }
        ActiveSupport::Notifications.subscribed(sub, "sql.active_record") do
          described_class.lock_all!(ids, mode: "FOR KEY SHARE", return_records: false)
        end
        expect(all_queries).to be_empty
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

    def find_unguarded_org_locks(source, rel_path:)
      stripped = source.gsub(/^\s*#.*$/) { |comment| comment.gsub(/[^\n]/, " ") }
      offenders = []
      lines = stripped.lines

      # 1. Direct Organization class/relation lock chains (single-line or multiline):
      #    Organization.lock(...), Organization.where(...).order(:id).lock(...), etc.
      stripped.scan(/\bOrganization\b((?:[\s\n]*&?\.(?:where|order|active|readonly|unscoped|rewhere|select|limit|find|find_by|find_by!|lock|lock!|with_lock)(?:\([^)]*\))?)+)/m) do
        match = Regexp.last_match
        chain = match[1]
        next unless chain.match?(/&?\.(?:lock!|lock\b|with_lock\b)/)

        line_no = stripped[0...match.begin(0)].count("\n") + 1
        offenders << "#{rel_path}:#{line_no}: direct Organization relation lock"
      end

      # 2. Instance receiver named *organization / *org calling .lock!, .lock(...), .with_lock, or .reload(lock: ...),
      #    excluding child-association chains like `organization.users.lock`.
      assoc_pattern = ORGANIZATION_CHILD_ASSOCIATIONS.join("|")
      lines.each_with_index do |line, idx|
        line_no = idx + 1

        if line.match?(/(?:^|[^\w:])(?:@?(?:[a-z_]*organization|locked_org|source_org|dest_org|target_org|parent_org))\s*&?\.(?:lock!|with_lock\b|lock\s*\(|reload\s*\([^)]*\block\s*:)/)
          next if line.match?(/\.(?:#{assoc_pattern})\b/)

          offenders << "#{rel_path}:#{line_no}: #{line.strip}"
        end

        if rel_path == "app/models/organization.rb" &&
            line.match?(/\A\s*(?:self\.)?(?:with_lock\b|lock!|lock\s*\(|reload\s*\([^)]*\block\s*:)/)
          offenders << "#{rel_path}:#{line_no}: #{line.strip}"
        end

        if line.match?(/FROM\s+"?organizations"?\b.*\bFOR\s+(?:KEY\s+SHARE|SHARE|NO\s+KEY\s+UPDATE|UPDATE)\b/i)
          offenders << "#{rel_path}:#{line_no}: raw SQL lock on organizations"
        end
      end

      offenders.uniq
    end

    it "detects single-line, multiline, instance, self, and raw-SQL Organization locks while ignoring safe code" do
      bad_sample = <<~RUBY
        Organization.lock("FOR SHARE").find(id)
        Organization
          .where(id: ids)
          .order(:id)
          .lock("FOR KEY SHARE")
          .load
        organization.lock!
        company.organization.lock!("FOR NO KEY UPDATE")
        @organization.with_lock { :work }
        organization.reload(lock: "FOR SHARE")
        execute("SELECT * FROM organizations WHERE id = 1 FOR UPDATE")
      RUBY
      expect(find_unguarded_org_locks(bad_sample, rel_path: "app/services/example.rb").size).to eq(7)

      model_sample = "  with_lock do\n    self.lock!\n  end\n"
      expect(find_unguarded_org_locks(model_sample, rel_path: "app/models/organization.rb").size).to eq(2)

      safe_sample = <<~RUBY
        # Organization.lock("FOR SHARE").find(id)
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
