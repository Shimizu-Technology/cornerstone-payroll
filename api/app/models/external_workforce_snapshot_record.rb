# frozen_string_literal: true

# Append-only original evidence: one external source record's exact canonical
# JSON bytes. The database refuses a row whose SHA-256 does not match them.
class ExternalWorkforceSnapshotRecord < ApplicationRecord
  belongs_to :company
  belongs_to :snapshot, class_name: "ExternalWorkforceSnapshot", inverse_of: :records

  validates :record_type, :source_id, :canonical_payload, :payload_sha256, presence: true

  def readonly?
    persisted?
  end

  def payload
    JSON.parse(canonical_payload)
  end

  def computed_sha256
    Digest::SHA256.hexdigest(canonical_payload.b)
  end

  def checksum_verified?
    ActiveSupport::SecurityUtils.secure_compare(computed_sha256, payload_sha256) &&
      canonical_payload.bytesize == payload_bytesize
  end
end
