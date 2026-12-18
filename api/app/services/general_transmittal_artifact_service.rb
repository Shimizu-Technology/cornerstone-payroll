# frozen_string_literal: true

require "digest"

class GeneralTransmittalArtifactService
  MAX_DOWNLOAD_BYTES = 20.megabytes
  Result = Data.define(:artifact, :pdf_bytes)
  UNNUMBERED_DRAFT_MESSAGE = "This check has no number yet, so it can't go on a transmittal. Confirm its check number first."

  # A check the saved packet lists is no longer one that can be handed over.
  class StaleSource < StandardError; end

  def initialize(transmittal:, actor:, storage: R2StorageService.new)
    @transmittal = transmittal
    @actor = actor
    @storage = storage
  end

  def generate!
    storage_key = nil
    result = nil

    GeneralTransmittal.transaction do
      ActiveRecord::Base.uncached do
        locked = lock_with_linked_checks!
        raise ArgumentError, "Include at least one item before generating" if locked.included_items.empty?
        revalidate_linked_checks!(locked)

        generator = GeneralTransmittalPdfGenerator.new(locked)
        pdf_bytes = generator.generate
        version = locked.artifacts.maximum(:version_number).to_i + 1
        token = SecureRandom.uuid
        storage_key = StagingStoragePolicy.new_key("general-transmittals/company-#{locked.company_id}/transmittal-#{locked.id}/#{token}.pdf")
        filename = versioned_filename(generator.filename, version)
        storage.upload(storage_key, StringIO.new(pdf_bytes), content_type: "application/pdf")

        artifact = locked.artifacts.create!(
          company: locked.company,
          created_by: actor,
          version_number: version,
          storage_key: storage_key,
          filename: filename,
          content_type: "application/pdf",
          byte_size: pdf_bytes.bytesize,
          sha256: Digest::SHA256.hexdigest(pdf_bytes),
          template_version: GeneralTransmittalPdfGenerator::TEMPLATE_VERSION,
          snapshot: snapshot_for(locked)
        )
        locked.mark_generated!(actor: actor)
        result = Result.new(artifact:, pdf_bytes:)
      end
    end

    result
  rescue StandardError
    cleanup_storage(storage_key)
    raise
  end

  # The PDF a preview shows, after the same check of linked checks as
  # generate!: a preview never shows a number the check no longer has.
  # Nothing is saved.
  def preview_pdf!
    GeneralTransmittal.transaction do
      ActiveRecord::Base.uncached do
        locked = lock_with_linked_checks!
        revalidate_linked_checks!(locked)
        generator = GeneralTransmittalPdfGenerator.new(locked)
        [ generator.generate, generator.filename ]
      end
    end
  end

  def download!(artifact)
    raise ActiveRecord::RecordNotFound unless artifact.general_transmittal_id == transmittal.id

    bytes = storage.download_with_limit(artifact.storage_key, max_bytes: MAX_DOWNLOAD_BYTES)
    raise R2StorageService::DownloadError, "Generated transmittal version is unavailable" if bytes.nil?
    unless bytes.bytesize == artifact.byte_size && Digest::SHA256.hexdigest(bytes) == artifact.sha256
      raise R2StorageService::DownloadError, "Generated transmittal version failed integrity verification"
    end

    bytes
  end

  private

  attr_reader :transmittal, :actor, :storage

  # Locks in the one transmittal order: company, pay periods (the packet's
  # own and its linked checks'), the transmittal, then its linked checks in
  # ascending id. UnifiedTransmittalBootstrapService (Refresh) takes the same
  # company, period, packet order, so the two wait instead of deadlocking,
  # and no check writer can renumber, clear or void a listed check between
  # this check and the PDF. Returns the locked transmittal.
  #
  # The packet, its items and its checks are read past the query cache: the
  # copy of the items made before the lock (to find its periods) would
  # otherwise stand in for the read under it, and an item removed meanwhile
  # would still be printed. Callers run it, and every read after it, inside
  # ActiveRecord::Base.uncached.
  def lock_with_linked_checks!
    CheckWriteLock.lock!(company_id: transmittal.company_id, pay_period_ids: packet_period_ids(GeneralTransmittal.find(transmittal.id)))
    locked = GeneralTransmittal.lock.includes(:company, :pay_period, :items, :artifacts).find(transmittal.id)
    source_ids = linked_check_ids(locked)
    if source_ids.any?
      checks = NonEmployeeCheck.where(company_id: locked.company_id, id: source_ids)
      # A check linked after the first read can bring a period not yet
      # held. The company row, held exclusively first, already serializes
      # every packet and check writer in the company, so taking it here
      # can't deadlock with them.
      CheckWriteLock.lock!(company_id: locked.company_id, pay_period_ids: checks.distinct.pluck(:pay_period_id).compact)
      checks.order(:id).lock.pluck(:id)
    end
    locked
  end

  def packet_period_ids(packet)
    check_periods = NonEmployeeCheck.where(company_id: packet.company_id, id: linked_check_ids(packet)).distinct.pluck(:pay_period_id)
    ([ packet.pay_period_id ] + check_periods).compact.uniq
  end

  def linked_check_ids(packet)
    packet.included_items.select(&:linked_non_employee_check?).map { |item| item.source_id.to_i }
  end

  # A saved packet can outlive the checks it lists: before a version is
  # generated or previewed, every linked check must still exist, be active
  # and carry the number the packet will print. Otherwise nothing is
  # generated and the message says which.
  def revalidate_linked_checks!(locked)
    items = locked.included_items.select(&:linked_non_employee_check?)
    return if items.empty?

    checks = NonEmployeeCheck.where(company_id: locked.company_id, id: items.map(&:source_id))
      .includes(:non_employee_check_supersession).index_by(&:id)
    items.each do |item|
      check = checks[item.source_id.to_i]
      label = item.title.presence || "A linked check"
      raise StaleSource, "#{label}: the check was deleted. Remove it from this transmittal or refresh it." unless check
      raise StaleSource, "#{label}: the check was voided. Remove it from this transmittal." if check.voided?
      if check.non_employee_check_supersession
        raise StaleSource, "#{label}: the check is linked as a duplicate of a payroll check. Remove it from this transmittal."
      end
      raise StaleSource, "#{label}: #{UNNUMBERED_DRAFT_MESSAGE}" if check.unnumbered_draft?
      if check.caught_up?
        raise StaleSource, "#{label}: the check was recorded as a past paper check. Remove it from this transmittal."
      end
      next if CheckNumberIdentity.normalize(item.check_number) == CheckNumberIdentity.normalize(check.check_number)

      raise StaleSource, "#{label}: #{number_changed_message(item.check_number, check.check_number)}"
    end
  end

  def number_changed_message(saved, current)
    saved_text = saved.present? ? "##{saved.to_s.strip}" : "no check number"
    current_text = current.present? ? "##{current.to_s.strip}" : "none"
    "this transmittal lists #{saved_text}, but the check's number is now #{current_text}. " \
      "Refresh the transmittal or update this item before generating it."
  end

  def versioned_filename(filename, version)
    extension = File.extname(filename)
    base = File.basename(filename, extension)
    "#{base}_v#{version}#{extension}"
  end

  def snapshot_for(record)
    {
      id: record.id,
      company_id: record.company_id,
      pay_period_id: record.pay_period_id,
      source_kind: record.source_kind,
      title: record.title,
      transmittal_date: record.transmittal_date,
      preparer_name: record.preparer_name,
      recipient_name: record.recipient_name,
      notes: record.notes,
      items: record.included_items.map do |item|
        item.attributes.slice("id", "source_key", "item_type", "title", "payable_to", "check_number", "amount", "details", "position", "metadata")
      end
    }
  end

  def cleanup_storage(key)
    storage.delete(key) if key.present?
  rescue StandardError => error
    Rails.logger.warn("Transmittal artifact cleanup failed: #{error.class}: #{error.message}")
  end
end
