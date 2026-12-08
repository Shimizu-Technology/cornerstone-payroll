# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # Shared helpers. A converter turns one source record (and its children)
      # into native records and returns a Result, or raises Unmatched when a
      # native record could only be made by guessing.
      class Base
        # A converter that can re-attempt only some children of an already
        # converted record names their record types here and overrides #retry_children.
        def self.retryable_child_types = []

        def self.retries_children? = retryable_child_types.any?

        def initialize(ctx)
          @ctx = ctx
        end

        # Re-attempts `children` (this record's children that did not convert) against the
        # record's existing native target; returns one Child outcome per child it handled.
        def retry_children(_record, _parent_item, _children, _children_by_type) = []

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

        NATIVE_KEY_MAX = 128

        # Always ends with the suffix (in/out/revision/decision number) so two keys
        # for one record never collide. A long source id is shortened with a digest
        # of the whole id, never by cutting the suffix off.
        def native_key(prefix, record, suffix = nil)
          tail = suffix.nil? ? "" : "-#{suffix}"
          head = "ext-aire-#{prefix}-#{record.source_id}"
          head = "#{head.first(NATIVE_KEY_MAX - tail.length - 17)}-#{Digest::SHA256.hexdigest(head).first(16)}" if head.length + tail.length > NATIVE_KEY_MAX
          "#{head}#{tail}"
        end
      end
    end
  end
end
