# frozen_string_literal: true

# What one web request has changed so far, waiting for the activity log entry
# that will carry it. AuditChangeTracking feeds it; AuditLog and TaxAuditLog
# take from it as they are written, inside whatever transaction is open, so an
# entry and the changes it describes are kept or undone together:
#
# - A change that is rolled back, savepoints included, is dropped, whether or
#   not an entry already took it (the entry is rolled back too).
# - An entry that is rolled back on its own gives its changes back, for the
#   next entry to carry.
#
# AuditTrackedModels is the allow-list of what may be kept. A field that isn't
# on it is named, never read. Nothing here runs a query except #take when a
# request changed several clients.
class AuditChanges
  # One entry never grows past these, and says so when it was cut short.
  RECORD_LIMIT = 40
  BYTE_LIMIT = 24.kilobytes
  TEXT_LIMIT = 200
  # A pay run makes a paycheck for everyone. Past this many new ones in one
  # request they are counted, not listed.
  NEW_PAYCHECK_LIMIT = 10
  PAYCHECK = "PayrollItem"
  NAMING_FIELDS = %w[name email legal_name recipient_name preparer_name payable_to payee_name subject title label item_name file_name].freeze
  # A Social Security number or EIN someone typed into an ordinary field, with
  # dashes, spaces or nothing between the digits.
  TYPED_TAX_ID = /(?<!\d)(?:\d{3}[-_ .]?\d{2}[-_ .]?\d{4}|\d{2}-\d{7})(?!\d)/

  Entry = Struct.new(:model, :id, :event, :company_id, :organization_id, :employee_id, :name, :before, :after, :hidden,
    :detail, :dropped, :taken) do
    def waiting? = !dropped && !taken
    def key = [ model, id ]
  end

  def initialize
    @entries = []
    @detailed = Set.new
  end

  # Never raises: the person's save matters more than its description.
  def track(record, event)
    model = record.class.name
    fields = AuditTrackedModels.fields(model)
    return add(record, counted(record, event)) if fields.nil? && AuditTrackedModels.calculated?(model)
    return unless fields

    before, after, hidden = values_for(record, event, fields)
    if before.empty? && after.empty? && hidden.empty? && event == "updated"
      add(record, counted(record, event)) if AuditTrackedModels.results?(model)
      return
    end
    add(record, detailed(record, event, before, after, hidden))
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
  end

  # update_columns, before it writes: only what may be kept is read.
  def column_values(record, names)
    fields = AuditTrackedModels.fields(record.class.name) or return
    names = names.map(&:to_s)
    { values: (names & fields).to_h { |name| [ name, value(record.attribute_in_database(name)) ] },
      hidden: AuditTrackedModels.hidden(record.class, names) }
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
    nil
  end

  def track_columns(record, before)
    return unless before

    after = before[:values].keys.to_h { |name| [ name, value(record.public_send(name)) ] }
    changed = after.keys.reject { |name| after[name] == before[:values][name] }
    return if changed.empty? && before[:hidden].empty?

    add(record, detailed(record, "updated", before[:values].slice(*changed), after.slice(*changed), before[:hidden]))
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
  end

  # The metadata for an entry about this client and firm, and the changes it
  # took. A client's entry never carries another client's change, and Tax
  # records are only ever described in the Tax log.
  def take(company_id:, organization_id:, tax: false)
    entries = @entries.select { |entry| entry.waiting? && (tax || !AuditTrackedModels.tax?(entry.model)) }
    entries = in_scope(entries, company_id, organization_id, tax)
    entries.each { |entry| entry.taken = true }
    @detailed.clear
    [ metadata(entries, tax), entries ]
  end

  # Clients (nil: none in particular) with a change no entry has carried yet.
  # Recalculated results alone don't need an entry of their own.
  def waiting_company_ids(tax: false)
    @entries.select { |entry| entry.waiting? && entry.detail && tax == AuditTrackedModels.tax?(entry.model) }
      .map(&:company_id).uniq
  end

  # The entry that took these may still be undone; then they wait again.
  def give_back_on_rollback(transaction, entries)
    transaction.after_rollback { entries.each { |entry| entry.taken = false } } if entries.any?
  end

  private

  def add(record, entry)
    return unless entry

    @entries << entry
    record.class.current_transaction.after_rollback { entry.dropped = true }
  end

  def detailed(record, event, before, after, hidden)
    key = [ record.class.name, record.id ]
    # Past the limit only the count matters, but a record already listed still
    # needs its last values.
    return counted(record, event, detail: true) if @detailed.size >= RECORD_LIMIT && !@detailed.include?(key)

    @detailed << key
    entry = counted(record, event, detail: true)
    entry.name = AuditTrackedModels.record_name(record)&.then { |name| text(name) }
    entry.employee_id = record.employee_id if record.has_attribute?(:employee_id)
    entry.before = before
    entry.after = after
    entry.hidden = hidden
    entry
  end

  def counted(record, event, detail: false)
    model = record.class.name
    company_id = if model == "Company" then record.id
    elsif model != "User" && record.has_attribute?(:company_id) then record.company_id
    end
    Entry.new(model, record.id, event, company_id, (record.organization_id if record.has_attribute?(:organization_id)),
      nil, nil, nil, nil, nil, detail, false, false)
  end

  def values_for(record, event, fields)
    before = {}
    after = {}
    case event
    when "deleted"
      fields.each { |name| before[name] = value(record.public_send(name)) if record.has_attribute?(name) }
      return [ before.reject { |_, kept| blank?(kept) }, after, [] ]
    when "created"
      fields.each { |name| after[name] = value(record.public_send(name)) if record.saved_change_to_attribute?(name) }
      after.reject! { |_, kept| blank?(kept) }
    else
      fields.each do |name|
        next unless record.saved_change_to_attribute?(name)

        was, now = record.saved_change_to_attribute(name)
        before[name] = value(was)
        after[name] = value(now)
      end
    end
    changed = AuditTrackedModels.hideable(record.class).select { |name| record.saved_change_to_attribute?(name) }
    [ before, after, changed ]
  end

  def blank?(kept) = kept.nil? || kept == "" || kept == [] || kept == {}

  def value(raw)
    case raw
    when nil, true, false, Integer, Float then raw
    when BigDecimal then raw.to_s("F")
    when String then text(raw)
    when ActiveSupport::TimeWithZone, Time, DateTime, Date then raw.iso8601
    when Array, Hash
      json = raw.to_json
      json.bytesize > 2_000 || json.match?(TYPED_TAX_ID) ? "A list that isn't shown here" : raw
    else raw.to_s.truncate(TEXT_LIMIT)
    end
  end

  def text(raw) = raw.gsub(TYPED_TAX_ID, "[number hidden]").truncate(TEXT_LIMIT)

  # An entry for one client takes that client's changes, and those that belong
  # to no client but not to another firm. A firm-wide entry takes its firm's.
  def in_scope(entries, company_id, organization_id, tax)
    if company_id
      return entries.select do |entry|
        entry.company_id ? entry.company_id == company_id : same_firm?(entry, organization_id)
      end
    end

    # A Tax request can't read clients, so there a change must name its firm.
    unknown = tax ? [] : entries.filter_map { |entry| entry.company_id if entry.organization_id.nil? }.uniq
    firm_ids = organization_id && unknown.any? ? Company.where(id: unknown, organization_id: organization_id).pluck(:id) : []
    entries.select do |entry|
      next same_firm?(entry, organization_id) if entry.company_id.nil? || entry.organization_id

      entry.company_id.in?(firm_ids)
    end
  end

  def same_firm?(entry, organization_id)
    entry.organization_id.nil? || organization_id.nil? || entry.organization_id == organization_id
  end

  def metadata(entries, tax)
    return {} if entries.empty?

    records, results = entries.partition(&:detail)
    counts = results.uniq(&:key).group_by(&:model).transform_values(&:size)
    records = merge(records)
    new_paychecks = records.select { |entry| entry.model == PAYCHECK && entry.event == "created" }
    if new_paychecks.size > NEW_PAYCHECK_LIMIT
      records -= new_paychecks
      counts[PAYCHECK] = counts.fetch(PAYCHECK, 0) + new_paychecks.size
    end
    listed = fit(records.select(&:before).first(RECORD_LIMIT).map { |entry| payload(tax ? unnamed(entry) : entry) })
    { "record_changes" => listed.presence, "record_changes_left_out" => (records.size - listed.size).nonzero?,
      "recalculated" => counts.presence }.compact
  end

  # Several saves of one record read as one change, first value to last.
  def merge(entries)
    entries.group_by(&:key).filter_map do |_, saves|
      first, last = saves.first, saves.last
      next first if saves.one? || saves.none?(&:before)
      next if first.event == "created" && last.event == "deleted"

      merged = first.dup
      merged.before = saves.reverse.map { |save| save.before.to_h }.reduce({}, :merge)
      merged.after = saves.map { |save| save.after.to_h }.reduce({}, :merge)
      merged.hidden = saves.flat_map { |save| save.hidden.to_a }.uniq
      merged.name = last.name || first.name
      merged.event = last.event == "deleted" ? "deleted" : first.event
      merged.after = {} if merged.event == "deleted"
      merged.before = {} if merged.event == "created"
      if merged.event == "updated"
        same = merged.after.keys.select { |name| merged.before[name] == merged.after[name] }
        merged.before = merged.before.except(*same)
        merged.after = merged.after.except(*same)
        next if merged.after.empty? && merged.hidden.empty?
      end
      merged
    end
  end

  # The Tax log holds ids, never names or emails: an invoice there is a
  # taxpayer's. The field is still named.
  def unnamed(entry)
    changed = (entry.before.keys | entry.after.keys) & NAMING_FIELDS
    entry.dup.tap do |copy|
      copy.name = copy.employee_id = nil
      copy.before = entry.before.except(*NAMING_FIELDS)
      copy.after = entry.after.except(*NAMING_FIELDS)
      copy.hidden = entry.hidden | changed
    end
  end

  # The same names an entry about one record has always used, once per record.
  def payload(entry)
    { "record_type" => entry.model, "record_id" => entry.id, "name" => entry.name, "employee_id" => entry.employee_id,
      "event" => entry.event, "before_values" => entry.before.presence, "after_values" => entry.after.presence,
      "changed_fields" => (entry.before.keys | entry.after.keys | entry.hidden).sort,
      "redacted_fields" => entry.hidden.sort.presence }.compact
  end

  def fit(payloads)
    size = 0
    payloads.take_while { |payload| (size += payload.to_json.bytesize) <= BYTE_LIMIT }
  end
end
