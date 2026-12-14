# frozen_string_literal: true

module Timekeeping
  module PracticeChoices
    # Refreshes the practice company's mirror of the Tax work choices. Safe to
    # repeat: an unchanged catalog revision only records the check, and a
    # choice Tax no longer lists is archived here, never deleted, so old
    # attribution holds.
    #
    # The feed is fetched before any lock or transaction opens, so a slow Tax
    # never holds a connection or a row lock. Writing then takes the canonical
    # chain, in this order and no other:
    #   Organization (FOR SHARE) -> Company (FOR SHARE)
    #   -> Phone clock switch (FOR SHARE) + practice-company check + authorize
    #   -> refresh ledger (FOR UPDATE) -> choices (FOR UPDATE, ascending id)
    # which is the order a clock-in takes, so the two never deadlock.
    #
    # source: which list this refresh mirrors, SOURCE (Cornerstone Tax's
    # feed) or NATIVE_SOURCE (the organization's Tax Practice records, from
    # NativeFeed, p4.05). Under the locks it must still be the list the
    # company reads (PracticeChoices.source_for), so Cornerstone Tax's feed
    # never writes over a company whose Tax Practice timekeeping master is
    # on, and the reverse; otherwise SourceChanged and nothing is written.
    class Sync
      Result = Data.define(:changed, :catalog_revision, :counts)

      COUNT_KEYS = { "client" => "clients", "category" => "categories", "task" => "tasks" }.freeze

      # authorize: called with the locked company once the chain is held, for an
      # operator-triggered refresh to re-check the operator's access under it.
      # after_write: called inside the reconciliation transaction with the sync
      # result and locked ledger so an operator audit row commits atomically.
      def initialize(company:, actor: nil, client: TaxWorkHours::ChoicesClient.new, authorize: nil, after_write: nil, source: SOURCE)
        @company = company
        @source = source
        @actor = actor
        @client = client
        @authorize = authorize
        @after_write = after_write
      end

      # payload: a feed already fetched (the scheduled job fetches once for every
      # company); otherwise it is fetched here, outside every lock.
      def call(payload: nil)
        Current.prevent_view_as_side_effects!
        # Cheap refusal before Tax is asked anything; checked again under the locks.
        raise NotPracticeCompany unless PracticeChoices.practice_company?(company)
        raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, SWITCH_KEY)

        apply!(payload || fetch_feed)
      end

      private

      attr_reader :company, :actor, :client, :authorize, :after_write, :source

      def fetch_feed
        client.fetch
      rescue TaxWorkHours::Error => error
        record_failure!(error)
        raise
      end

      # Yields the locked company once the chain above is held, or raises
      # ModuleSwitch::Off / NotPracticeCompany when it no longer applies.
      def with_company_locks
        TimekeepingPracticeChoiceSync.transaction do
          organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR SHARE").find(company.id)
          unless locked_company.organization_id == organization.id && organization.active? && locked_company.active? &&
              locked_company.operating? && !locked_company.practice_copy?
            raise NotPracticeCompany
          end

          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            raise NotPracticeCompany unless PracticeChoices.practice_company?(locked_company)
            # Turning the Tax Practice timekeeping master on or off takes the
            # organization row lock this chain already holds.
            raise SourceChanged unless PracticeChoices.source_for(locked_company) == source

            authorize&.call(locked_company)
            yield locked_company
          end
        end
      end

      def apply!(payload)
        now = Time.current
        revision = payload.fetch("catalog_revision")
        with_company_locks do |locked_company|
          ledger = lock_ledger!(locked_company, now)
          existing = TimekeepingPracticeChoice.where(company_id: locked_company.id, source_instance: source).order(:id).lock.to_a
          result = if ledger.status == "succeeded" && ledger.catalog_revision == revision && existing.any?
            ledger.update!(last_attempted_at: now, last_succeeded_at: now, last_error_code: nil, last_error_message: nil, requested_by_user: actor)
            Result.new(changed: false, catalog_revision: revision, counts: ledger.counts)
          else
            counts = upsert_all!(locked_company, payload, existing, revision, now)
            ledger.update!(status: "succeeded", catalog_revision: revision, last_attempted_at: now, last_succeeded_at: now,
                           last_error_code: nil, last_error_message: nil, counts: counts, requested_by_user: actor)
            Result.new(changed: true, catalog_revision: revision, counts: counts)
          end
          after_write&.call(result, ledger)
          result
        end
      end

      def upsert_all!(locked_company, payload, existing, revision, now)
        counts = { "clients" => 0, "categories" => 0, "tasks" => 0, "added" => 0, "retired" => 0 }
        context = { company: locked_company, by_key: existing.index_by { |row| [ row.kind, row.source_id ] }, seen: {},
                    counts: counts, revision: revision, now: now }

        payload["clients"].each do |row|
          write!(context, "client", row["id"],
                 name: row["name"].strip, status: row["status"], internal: row["system_kind"] == "internal", system_kind: row["system_kind"],
                 parent_source_id: nil, position: nil,
                 merged_into_source_id: row["status"] == "merged" ? row["merged_into_client_id"] : nil,
                 current_source_id: row["current_client_id"], status_effective_at: parse_time(row["status_effective_at"]))
        end
        payload["categories"].each do |row|
          write!(context, "category", row["id"],
                 name: row["name"].strip, status: row["is_active"] ? "active" : "archived", internal: row["internal"] == true, system_kind: nil,
                 parent_source_id: nil, position: position_of(row), merged_into_source_id: nil, current_source_id: nil, status_effective_at: nil)
        end
        payload["tasks"].each do |row|
          write!(context, "task", row["id"],
                 name: row["name"].strip, status: row["is_active"] ? "active" : "archived", internal: false, system_kind: nil,
                 parent_source_id: row["category_id"], position: position_of(row), merged_into_source_id: nil, current_source_id: nil, status_effective_at: nil)
        end

        existing.each do |row|
          next if context[:seen][[ row.kind, row.source_id ]] || !row.active?

          row.update!(status: "archived", status_effective_at: now, last_synced_at: now)
          counts["retired"] += 1
        end
        counts
      end

      def write!(context, kind, source_id, attributes)
        counts = context[:counts]
        now = context[:now]
        context[:seen][[ kind, source_id ]] = true
        counts[COUNT_KEYS.fetch(kind)] += 1
        row = context[:by_key][[ kind, source_id ]]
        if row
          # A choice that was active and now comes back archived or merged is retired by this refresh.
          counts["retired"] += 1 if row.active? && attributes[:status] != "active"
          # Keep when a status took effect unless Tax gave a date or it changed.
          effective = attributes[:status_effective_at] || (row.status == attributes[:status] ? row.status_effective_at : now)
          row.update!(attributes.merge(status_effective_at: effective, last_seen_revision: context[:revision], last_synced_at: now))
        else
          TimekeepingPracticeChoice.create!(attributes.merge(
            company_id: context[:company].id, source_instance: source, kind: kind, source_id: source_id,
            first_seen_revision: context[:revision], last_seen_revision: context[:revision], last_synced_at: now
          ))
          counts["added"] += 1
        end
      end

      def position_of(row)
        row["position"].is_a?(Integer) ? row["position"] : nil
      end

      def parse_time(value)
        value.present? ? Time.iso8601(value) : nil
      rescue ArgumentError
        nil
      end

      # Locks the company's ledger row, creating it first when this is the
      # first refresh. Called inside the lock chain.
      def lock_ledger!(locked_company, now)
        existing = TimekeepingPracticeChoiceSync.where(company_id: locked_company.id, source_instance: source).lock.first
        return existing if existing

        TimekeepingPracticeChoiceSync.create_or_find_by!(company_id: locked_company.id, source_instance: source) do |ledger|
          ledger.status = "failed"
          ledger.last_attempted_at = now
        end.tap(&:lock!)
      end

      # Records the failed attempt for the staff console, under the same lock
      # chain. If the company has stopped being eligible meanwhile there is no
      # ledger to write, and the Tax error is still what the caller sees.
      def record_failure!(error)
        now = Time.current
        with_company_locks do |locked_company|
          ledger = lock_ledger!(locked_company, now)
          ledger.update!(status: "failed", last_attempted_at: now, last_error_code: error.code, last_error_message: error.message.truncate(500),
                         requested_by_user: actor)
        end
      rescue ModuleSwitch::Off, NotPracticeCompany, SourceChanged
        nil
      end
    end
  end
end
