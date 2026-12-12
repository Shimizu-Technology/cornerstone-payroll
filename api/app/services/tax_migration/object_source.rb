# frozen_string_literal: true

module TaxMigration
  # The read-only view of the legacy document bucket (#994): an object's size,
  # and its bytes streamed in chunks so a 50 MB file never sits in memory. An
  # adapter has no write or delete method.
  class ObjectSource
    # The object's byte size, or nil when it's missing.
    def byte_size(_key)
      raise NotImplementedError
    end

    def each_chunk(_key)
      raise NotImplementedError
    end
  end
end
