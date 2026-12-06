# frozen_string_literal: true

module Timekeeping
  module PracticeChoices
    # Refreshes a company's mirror of the Tax work choices. Safe to repeat: an
    # unchanged catalog revision only records the check, and a choice Tax no
    # longer lists is archived here, never deleted, so old attribution holds.
    class Sync
      Result = Data.define(:changed, :catalog_revision, :counts)

      COUNT_KEYS = { "client" => "clients", "category" => "categories", "task" => "tasks" }.freeze

      def initialize(company:, actor: nil, client: TaxWorkHours::ChoicesClient.new)
        @company = company
        @actor = actor
        @client = client
      end

      def call
        apply!(fetch_feed)
      end

      private

      attr_reader :company, :actor, :client

      def fetch_feed
        client.fetch
      rescue TaxWorkHours::Error => error
        record_failure!(error)
        raise
      end

      def apply!(payload)
        now = Time.current
        revision = payload.fetch("catalog_revision")
        TimekeepingPracticeChoiceSync.transaction do
          ledger = lock_ledger!(now)
          existing = TimekeepingPracticeChoice.where(company_id: company.id, source_instance: SOURCE).lock.to_a
          if ledger.status == "succeeded" && ledger.catalog_revision == revision && existing.any?
            ledger.update!(last_attempted_at: now, last_succeeded_at: now, last_error_code: nil, last_error_message: nil, requested_by_user: actor)
            next Result.new(changed: false, catalog_revision: revision, counts: ledger.counts)
          end

          counts = upsert_all!(payload, existing, revision, now)
          ledger.update!(status: "succeeded", catalog_revision: revision, last_attempted_at: now, last_succeeded_at: now,
                         last_error_code: nil, last_error_message: nil, counts: counts, requested_by_user: actor)
          Result.new(changed: true, catalog_revision: revision, counts: counts)
        end
      end

      def upsert_all!(payload, existing, revision, now)
        by_key = existing.index_by { |row| [ row.kind, row.source_id ] }
        seen = {}
        counts = { "clients" => 0, "categories" => 0, "tasks" => 0, "added" => 0, "retired" => 0 }

        payload["clients"].each do |row|
          write!(by_key, seen, counts, "client", row["id"], revision, now,
                 name: row["name"].strip, status: row["status"], internal: row["system_kind"] == "internal", system_kind: row["system_kind"],
                 parent_source_id: nil,
                 merged_into_source_id: row["status"] == "merged" ? row["merged_into_client_id"] : nil,
                 current_source_id: row["current_client_id"], status_effective_at: parse_time(row["status_effective_at"]))
        end
        payload["categories"].each do |row|
          write!(by_key, seen, counts, "category", row["id"], revision, now,
                 name: row["name"].strip, status: row["is_active"] ? "active" : "archived", internal: row["internal"] == true, system_kind: nil,
                 parent_source_id: nil, merged_into_source_id: nil, current_source_id: nil, status_effective_at: nil)
        end
        payload["tasks"].each do |row|
          write!(by_key, seen, counts, "task", row["id"], revision, now,
                 name: row["name"].strip, status: row["is_active"] ? "active" : "archived", internal: false, system_kind: nil,
                 parent_source_id: row["category_id"], merged_into_source_id: nil, current_source_id: nil, status_effective_at: nil)
        end

        existing.each do |row|
          next if seen[[ row.kind, row.source_id ]] || !row.active?

          row.update!(status: "archived", status_effective_at: now, last_synced_at: now)
          counts["retired"] += 1
        end
        counts
      end

      def write!(by_key, seen, counts, kind, source_id, revision, now, attributes)
        seen[[ kind, source_id ]] = true
        counts[COUNT_KEYS.fetch(kind)] += 1
        row = by_key[[ kind, source_id ]]
        if row
          # Keep when a status took effect unless Tax gave a date or it changed.
          effective = attributes[:status_effective_at] || (row.status == attributes[:status] ? row.status_effective_at : now)
          row.update!(attributes.merge(status_effective_at: effective, last_seen_revision: revision, last_synced_at: now))
        else
          TimekeepingPracticeChoice.create!(attributes.merge(
            company_id: company.id, source_instance: SOURCE, kind: kind, source_id: source_id,
            first_seen_revision: revision, last_seen_revision: revision, last_synced_at: now
          ))
          counts["added"] += 1
        end
      end

      def parse_time(value)
        value.present? ? Time.iso8601(value) : nil
      rescue ArgumentError
        nil
      end

      def lock_ledger!(now)
        TimekeepingPracticeChoiceSync.create_or_find_by!(company_id: company.id, source_instance: SOURCE) do |ledger|
          ledger.status = "failed"
          ledger.last_attempted_at = now
        end.tap(&:lock!)
      end

      def record_failure!(error)
        now = Time.current
        TimekeepingPracticeChoiceSync.transaction do
          ledger = lock_ledger!(now)
          ledger.update!(status: "failed", last_attempted_at: now, last_error_code: error.code, last_error_message: error.message.truncate(500),
                         requested_by_user: actor)
        end
      end
    end
  end
end
