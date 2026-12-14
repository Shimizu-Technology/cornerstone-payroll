# frozen_string_literal: true

module Timekeeping
  class AireShadowComparator
    module ReadOnly
      # A start subscriber fires before the instrumented adapter is invoked.
      class OutboundFence
        def initialize
          @thread = Thread.current
        end

        def start(*)
          raise Refused if Thread.current == @thread
        end

        def finish(*); end
      end

      OUTBOUND = /\A(?:enqueue(?:_at|_all)?\.active_job|deliver\.action_mailer)\z/

      def self.run(&block)
        Rails.logger.silence(Logger::UNKNOWN) { transaction(&block) }
      end

      def self.transaction
        result = nil
        ActiveRecord::Base.connection_pool.with_connection do |db|
          nested = db.transaction_open?
          # Only the transactional fixture harness can supply an outer write
          # transaction. A real run must own its PostgreSQL snapshot.
          raise Refused if nested && !Rails.env.test?

          db.transaction(requires_new: true) do
            db.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY") unless nested
            raise Refused unless nested || db.select_value("SHOW transaction_read_only") == "on"

            ActiveRecord::Base.while_preventing_writes do
              ActiveSupport::Notifications.subscribed(OutboundFence.new, OUTBOUND) do
                result = yield
              end
            end
            raise ActiveRecord::Rollback
          end
        end
        result || raise(Refused)
      end
    end
  end
end
