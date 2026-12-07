# frozen_string_literal: true

module Timekeeping
  module StaffTimeHistory
    # Records an authorized person's decision on an open reconciliation item,
    # with a reason. The item stays listed with its disposition. Accepting a
    # held correction makes that revision the one that counts; every earlier
    # revision stays as evidence either way.
    class Disposition
      def initialize(company:, actor:, authorize: nil)
        @company = company
        @actor = actor
        @authorize = authorize
      end

      def record!(item_id:, disposition:, reason:)
        Current.prevent_view_as_side_effects!
        StaffTimeHistory.require_available!(company)
        reason = StaffTimeHistory.reason_text(reason)
        raise ValidationError.new("reason_required", "Say why, in a few words.") if reason.empty?
        raise ValidationError.new("reason_too_long", "Keep the reason under 500 characters.") if reason.length > 500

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

      private

      attr_reader :company, :actor, :authorize

      # The held revision now counts, so mappings and splits are checked against
      # it. An import that hasn't finished (or was stopped) only has part of the
      # export staged, so what it hasn't brought yet isn't reported as missing.
      def refresh!(locked_company, latest)
        Reconciliation.new(company: locked_company).refresh!(import: latest, include_counts: false, include_missing: latest.completed?)
      end
    end
  end
end
