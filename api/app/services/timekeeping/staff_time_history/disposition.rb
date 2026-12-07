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
        StaffTimeHistory.require_available!(company)
        reason = reason.to_s.strip
        raise ValidationError.new("reason_required", "Say why, in a few words.") if reason.empty?
        raise ValidationError.new("reason_too_long", "Keep the reason under 500 characters.") if reason.length > 500

        StaffTimeHistory.with_history_locks(company, authorize: authorize) do |locked_company, latest|
          item = TimekeepingHistoryReconciliationItem.lock.find_by(id: item_id, company_id: locked_company.id)
          raise ValidationError.new("item_not_found", "That item wasn't found.") unless item
          raise ConflictError.new("item_not_open", "Someone already settled this item. Reload to see their decision.") unless item.status == "open"
          unless item.allowed_dispositions.include?(disposition)
            raise ValidationError.new("invalid_disposition", "Choose one of the offered decisions.")
          end

          item.update!(status: "resolved", disposition: disposition, disposition_reason: reason,
                       disposed_by_user: actor, disposed_at: Time.current)
          # The held revision now counts, so mappings and splits are checked against it.
          Reconciliation.new(company: locked_company).refresh!(import: latest, include_counts: false) if disposition == "accept_correction" && latest
          item
        end
      end

      private

      attr_reader :company, :actor, :authorize
    end
  end
end
