# frozen_string_literal: true

# The reviewed-state contract for requests that act on standalone checks:
# a check PDF (one or a batch), a voucher, Mark Printed (one or a batch),
# Confirm Paid, an edit, and a worksheet check-number save.
#
# Each request names, for every check it acts on, the check number the page
# showed and the saved version it showed it at (NonEmployeeCheck#review_version:
# updated_at to the microsecond, since the table has no lock_version column,
# plus a fingerprint of its package preparation and printed date).
# Under the check write lock, and past Rails' query cache, every named check
# is read again. If any one differs, the whole request is refused with 409
# check_changed, listing each changed check's shown and current number, before
# anything is written, rendered or audited. A request that doesn't say what
# was reviewed (a tab opened before this contract) is 422, and the page
# refreshes.
module ReviewedCheckState
  REVIEW_REQUIRED_MESSAGE = "Refresh the page and try again: this action needs the check numbers you reviewed."

  # What the page showed for one check.
  Entry = Data.define(:id, :check_number, :version)

  # The request didn't carry a reviewed number and version for every check.
  class Missing < ArgumentError
    def initialize(message = REVIEW_REQUIRED_MESSAGE)
      super
    end
  end

  # A check changed after the person reviewed it. Nothing was done.
  class Changed < StandardError
    CODE = "check_changed"

    attr_reader :changed

    # changed: [{ id:, shown_number:, current_number: }]
    def initialize(changed)
      @changed = changed
      super(self.class.message_for(changed))
    end

    def payload
      { error: message, code: CODE, changed: changed }
    end

    def self.message_for(changed)
      described = changed.map { |entry| describe(entry) }.uniq
      "#{described.to_sentence} changed after you reviewed #{described.size == 1 ? 'it' : 'them'}. Nothing was done. " \
        "The list now shows what is saved; check it again."
    end

    def self.describe(entry)
      shown = entry[:shown_number].presence
      current = entry[:current_number].presence
      if shown && current && shown != current then "Check ##{shown} (now ##{current})"
      elsif shown && !current then "Check ##{shown} (its number was cleared)"
      elsif shown then "Check ##{shown}"
      elsif current then "Check ##{current}"
      else "A check"
      end
    end
  end

  # The reviewed state of the one check a member route names
  # (expected_check_number, expected_version). Raises Missing without both.
  def self.single(params, id:)
    number = params[:expected_check_number]
    version = params[:expected_version]
    raise Missing unless params.key?(:expected_check_number) && whole?(number, version)

    Entry.new(id: Integer(id), check_number: normalize_number(number), version: version.strip)
  end

  # The reviewed state of every check in a batch: reviewed is a list of
  # { id, check_number, version }. Raises Missing unless every entry is whole
  # and names a different check.
  def self.list(raw)
    raise Missing unless raw.is_a?(Array) && raw.any?

    entries = raw.map do |item|
      item = item.to_unsafe_h if item.respond_to?(:to_unsafe_h)
      raise Missing unless item.is_a?(Hash)

      item = item.stringify_keys
      raise Missing unless item.key?("check_number") && whole?(item["check_number"], item["version"])

      Entry.new(id: Integer(item["id"].to_s, 10), check_number: normalize_number(item["check_number"]), version: item["version"].strip)
    rescue TypeError, ArgumentError => e
      raise e if e.is_a?(Missing)

      raise Missing
    end
    raise Missing unless entries.map(&:id).uniq.size == entries.size

    entries
  end

  def self.whole?(number, version)
    (number.nil? || number.is_a?(String) || number.is_a?(Integer)) && version.is_a?(String) && version.present?
  end
  private_class_method :whole?

  # A check number in the one form both sides are compared in: as text,
  # without surrounding spaces; blank for none.
  def self.normalize_number(number)
    number.to_s.strip
  end

  # Whether a check row still is what the person reviewed: the same number
  # (both sides normalized) and the same saved version
  # (NonEmployeeCheck#review_version?, which normalizes both sides too).
  def self.matches?(check, entry)
    normalize_number(check.check_number) == normalize_number(entry.check_number) && check.review_version?(entry.version)
  end

  # Raises Changed unless this row, read under its lock, matches entry.
  def self.verify_row!(check, entry)
    return if matches?(check, entry)

    raise Changed.new([ { id: entry.id, shown_number: entry.check_number.presence, current_number: check.check_number.presence } ])
  end

  # Reads every reviewed check and every check in the batch again, under the
  # check write lock the caller holds, past the query cache and with their row
  # locks, and raises Changed unless the batch is exactly the reviewed checks,
  # each unchanged. batch_ids: the ids the request acts on, read under the
  # same lock. Returns the locked rows of the batch in id order.
  def self.verify_batch!(entries, batch_ids:, company_id:)
    CheckWriteLock.require_held!(company_id: company_id)
    reviewed = entries.index_by(&:id)
    batch_ids = batch_ids.to_a.uniq
    ActiveRecord::Base.uncached do
      live = NonEmployeeCheck.where(company_id: company_id, id: (reviewed.keys + batch_ids).uniq)
        .includes(:pay_period).order(:id).lock.index_by(&:id)
      changes = entries.filter_map do |entry|
        check = live[entry.id]
        next if check && batch_ids.include?(entry.id) && matches?(check, entry)

        { id: entry.id, shown_number: entry.check_number.presence, current_number: check&.check_number.presence }
      end
      changes += (batch_ids - reviewed.keys).sort.map do |id|
        { id: id, shown_number: nil, current_number: live[id]&.check_number.presence }
      end
      raise Changed.new(changes) if changes.any?

      batch_ids.sort.map { |id| live.fetch(id) }
    end
  end
end
