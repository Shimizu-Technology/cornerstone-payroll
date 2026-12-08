# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # Shared helpers. A converter turns one source record (and its children)
      # into native records and returns a Result, or raises Unmatched when a
      # native record could only be made by guessing.
      class Base
        def initialize(ctx)
          @ctx = ctx
        end

        private

        attr_reader :ctx

        def data(record) = ctx.payload(record)

        def child_ok(record, target, facts = {})
          Child.new(record: record, target: target, facts: facts, unmatched: nil)
        end

        def child_unmatched(record, code, message, owner: "operator", details: {})
          Child.new(record: record, target: nil, facts: {}, unmatched: Unmatched.new(code, message, owner: owner, details: details))
        end

        def result(target, facts = {}, children = [])
          Result.new(target: target, facts: facts, children: children)
        end

        # The native record a dependency source record converted to.
        def dependency(record_type, source_id, code:, message:, owner: "operator")
          item = ctx.converted(record_type, source_id)
          target = item&.target
          raise Unmatched.new(code, message, owner: owner) unless target

          [ item, target ]
        end

        def origin(record, extra = {})
          { "source_system" => record.source_system, "record_type" => record.record_type, "source_id" => record.source_id,
            "payload_sha256" => record.payload_sha256, "snapshot_id" => ctx.snapshot.id }.merge(extra)
        end

        def native_key(prefix, record, suffix = nil)
          [ "ext-aire", prefix, record.source_id, suffix ].compact.join("-").first(128)
        end
      end
    end
  end
end
