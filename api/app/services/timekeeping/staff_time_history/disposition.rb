# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # Records an authorized person's decision on an open reconciliation item,
    # with a reason. The item stays listed with its disposition. Accepting a
    # held correction makes that revision the one that counts; every earlier
    # revision stays as evidence either way.
    class Disposition
      BULK_ALLOWED_KIND = "unassigned_time"
      BULK_ALLOWED_DISPOSITION = "accept_as_is"

      def initialize(company:, actor:, authorize: nil)
        @company = company
        @actor = actor
        @authorize = authorize
      end

      def record!(item_id:, disposition:, reason:)
        Current.prevent_view_as_side_effects!
        StaffTimeHistory.require_available!(company)
        reason = validate_reason!(reason)

        id = StaffTimeHistory.positive_id(item_id)
        StaffTimeHistory.with_history_locks(company, authorize: authorize) do |locked_company, latest|
          item = id && TimekeepingHistoryReconciliationItem.lock.find_by(id: id, company_id: locked_company.id)
          raise NotFoundError.new("item_not_found", "That item wasn't found.") unless item
          raise ConflictError.new("item_not_open", "Someone already settled this item. Reload to see their decision.") unless item.status == "open"
          unless item.allowed_dispositions.include?(disposition)
            raise ValidationError.new("invalid_disposition", "Choose one of the offered decisions.")
          end

          item.update!(status: "resolved", disposition: disposition, disposition_reason: reason,
                       disposed_by_user: actor, disposed_at: Time.current)
          refresh!(locked_company, latest) if disposition == "accept_correction" && latest
          StaffTimeHistory.audit!(actor: actor, company: locked_company, action: "timekeeping_staff_time_history#dispose_item",
                                  record: item, kind: item.kind, disposition: item.disposition, reason: reason)
          item
        end
      end

      def bulk_accept_unassigned!(reason:, expected_count:, item_ids: nil)
        Current.prevent_view_as_side_effects!
        StaffTimeHistory.require_available!(company)
        raise ValidationError.new("actor_required", "An operator is required.") unless actor.is_a?(User) && actor.id.present?

        reason = validate_reason!(reason)
        expected = positive_count(expected_count)
        unless expected
          raise ValidationError.new("invalid_expected_count", "Confirm the exact number of open \"Time with no client\" items to accept.")
        end
        parsed_ids = parse_item_ids!(item_ids)

        StaffTimeHistory.with_history_locks(company, authorize: authorize) do |locked_company, latest|
          items = lock_bulk_items!(locked_company, expected: expected, parsed_ids: parsed_ids)
          verify_bulk_items!(items, locked_company)

          sorted_ids = items.map(&:id)
          now = Time.current
          updated = TimekeepingHistoryReconciliationItem
                      .where(id: sorted_ids, company_id: locked_company.id, source_instance: SOURCE,
                             kind: BULK_ALLOWED_KIND, status: "open")
                      .update_all(
                        status: "resolved",
                        disposition: BULK_ALLOWED_DISPOSITION,
                        disposition_reason: reason,
                        disposed_by_user_id: actor.id,
                        disposed_at: now,
                        updated_at: now
                      )
          unless updated == items.length
            raise ConflictError.new(
              "unassigned_count_changed",
              "The number of open \"Time with no client\" items changed while saving. Reload and try again.",
              details: { expected_count: expected, actual_count: updated }
            )
          end

          item_ids_sha256 = Digest::SHA256.hexdigest(sorted_ids.join(","))
          StaffTimeHistory.audit!(
            actor: actor,
            company: locked_company,
            action: "timekeeping_staff_time_history#bulk_accept_unassigned",
            record: latest || items.first,
            kind: BULK_ALLOWED_KIND,
            disposition: BULK_ALLOWED_DISPOSITION,
            resolved_count: items.length,
            expected_count: expected,
            item_ids_sha256: item_ids_sha256,
            first_item_id: sorted_ids.first,
            last_item_id: sorted_ids.last,
            reason_sha256: Digest::SHA256.hexdigest(reason),
            reason_length: reason.length
          )

          {
            resolved_count: items.length,
            item_ids_sha256: item_ids_sha256,
            disposition: BULK_ALLOWED_DISPOSITION,
            kind: BULK_ALLOWED_KIND,
            reason: reason
          }
        end
      end

      private

      attr_reader :company, :actor, :authorize

      def validate_reason!(value)
        reason = StaffTimeHistory.reason_text(value).gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
        raise ValidationError.new("reason_required", "Say why, in a few words.") if reason.blank?
        raise ValidationError.new("reason_too_long", "Keep the reason under 500 characters.") if reason.length > 500

        reason
      end

      def positive_count(value)
        count = case value
        when Integer then value
        when String then value.match?(/\A[1-9]\d{0,9}\z/) ? value.to_i : nil
        end
        count if count&.between?(1, MAX_INTEGER)
      end

      def parse_item_ids!(item_ids)
        return nil if item_ids.nil?

        unless item_ids.is_a?(Array) && item_ids.any?
          raise ValidationError.new("invalid_item_ids", "Choose one or more open \"Time with no client\" items.")
        end

        parsed = item_ids.map { |raw| StaffTimeHistory.positive_id(raw) }
        if parsed.any?(&:nil?)
          raise ValidationError.new("invalid_item_ids", "One or more selected item IDs are invalid.")
        end
        if parsed.uniq.length != parsed.length
          raise ValidationError.new("invalid_item_ids", "Each selected item may only be listed once.")
        end

        parsed.sort
      end

      def lock_bulk_items!(locked_company, expected:, parsed_ids:)
        base_scope = TimekeepingHistoryReconciliationItem.where(company_id: locked_company.id, source_instance: SOURCE)

        if parsed_ids.nil?
          items = base_scope.where(kind: BULK_ALLOWED_KIND, status: "open").order(:id).lock.to_a
          unless items.length == expected
            raise ConflictError.new(
              "unassigned_count_changed",
              "The number of open \"Time with no client\" items changed (expected #{expected}, found #{items.length}). Reload and try again.",
              details: { expected_count: expected, actual_count: items.length }
            )
          end
          return items
        end

        found = base_scope.where(id: parsed_ids).order(:id).lock.to_a
        if found.length != parsed_ids.length
          raise NotFoundError.new("item_not_found", "One or more selected items weren't found.")
        end
        if found.any? { |item| item.kind != BULK_ALLOWED_KIND }
          raise ValidationError.new("invalid_item_kind", "Only \"Time with no client\" items can be bulk accepted.")
        end
        if found.any? { |item| item.status != "open" }
          raise ConflictError.new("item_not_open", "One or more selected items were already settled or cleared. Reload to see current items.")
        end
        unless found.length == expected
          raise ConflictError.new(
            "unassigned_count_changed",
            "The number of selected open \"Time with no client\" items didn't match the expected count (expected #{expected}, found #{found.length}). Reload and try again.",
            details: { expected_count: expected, actual_count: found.length }
          )
        end

        found
      end

      def verify_bulk_items!(items, locked_company)
        valid = items.any? && items.all? do |item|
          item.company_id == locked_company.id &&
            item.source_instance == SOURCE &&
            item.kind == BULK_ALLOWED_KIND &&
            item.status == "open" &&
            item.allowed_dispositions.include?(BULK_ALLOWED_DISPOSITION)
        end
        return if valid

        raise ValidationError.new("invalid_bulk_target", "Only open \"Time with no client\" items can be bulk accepted.")
      end

      # The held revision now counts, so mappings and splits are checked against
      # it. An import that hasn't finished (or was stopped) only has part of the
      # export staged, so what it hasn't brought yet isn't reported as missing.
      def refresh!(locked_company, latest)
        Reconciliation.new(company: locked_company).refresh!(import: latest, include_counts: false, include_missing: latest.completed?)
      end
    end
  end
end
