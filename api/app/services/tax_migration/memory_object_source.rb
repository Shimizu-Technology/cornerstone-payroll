# frozen_string_literal: true

module TaxMigration
  # Objects held in memory, for tests and the synthetic fixture. A value is a
  # String or anything that answers byte_size and each_chunk (a generated
  # stream), so large files needn't be materialized.
  class MemoryObjectSource < ObjectSource
    CHUNK_BYTES = 64.kilobytes

    def initialize(objects)
      super()
      @objects = objects.to_h { |key, value| [ key.to_s.dup.freeze, value.is_a?(String) ? value.b.freeze : value ] }.freeze
    end

    def byte_size(key)
      value = @objects[key.to_s]
      value.is_a?(String) ? value.bytesize : value&.byte_size
    end

    def each_chunk(key, &block)
      value = @objects.fetch(key.to_s) { raise SourceError, "Legacy document object is missing" }
      return value.each_chunk(&block) unless value.is_a?(String)

      (0...value.bytesize).step(CHUNK_BYTES) { |offset| yield value.byteslice(offset, CHUNK_BYTES) }
    end
  end
end
