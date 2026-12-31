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
# on it is named, never read.
#
# Every change belongs to one firm, and maybe one client of it (#counted), and
# only an entry filed under them may carry it. When the owner isn't known the
# values are left out; they never fall back to the firm of whoever made them.
# The only query here looks up which firm the changed clients belong to.
class AuditChanges
  # One entry never grows past these, and says so when it was cut short.
  # Paychecks have a limit of their own, so they can't crowd out the rest.
  RECORD_LIMIT = 40
  BYTE_LIMIT = 24.kilobytes
  TEXT_LIMIT = 200
  # A pay run makes a paycheck for everyone. Past this many new ones in one
  # request they are counted, not listed.
  NEW_PAYCHECK_LIMIT = 10
  PAYCHECK = "PayrollItem"
  # A Social Security number or EIN someone typed into an ordinary field, with
  # dashes, spaces or nothing between the digits.
  TYPED_TAX_ID = /(?<!\d)(?:\d{3}[-_ .]?\d{2}[-_ .]?\d{4}|\d{2}-\d{7})(?!\d)/

  Entry = Struct.new(:model, :id, :event, :company_id, :organization_id, :employee_id, :name, :before, :after, :hidden,
    :detail, :for_tax, :dropped, :taken, :was, :now) do
    def waiting? = !dropped && !taken
    def key = [ model, id ]
  end

  def initialize
    @entries = []
    clear_slots
  end

  # Never raises: the person's save matters more than its description.
  def track(record, event)
    model = record.class.name
    fields = AuditTrackedModels.fields(model)
    return add(record, counted(record, event)) if fields.nil? && AuditTrackedModels.calculated?(model)
    return unless fields

    record_values(record, event, *values_for(record, event, fields))
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
  end

  # update_columns, before it writes: only what may be kept is read.
  def column_values(record, names)
    fields = AuditTrackedModels.fields(record.class.name) or return
    names = names.map(&:to_s)
    { values: (names & fields).to_h { |name| [ name, record.attribute_in_database(name).deep_dup ] },
      hidden: AuditTrackedModels.hideable(record.class) & names }
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
    nil
  end

  def track_columns(record, before)
    return unless before

    after = before[:values].keys.to_h { |name| [ name, record.public_send(name) ] }
    changed = after.keys.reject { |name| after[name] == before[:values][name] }
    record_values(record, "updated", before[:values].slice(*changed), after.slice(*changed), before[:hidden])
  rescue StandardError => error
    AuditLogFailure.report(error, doing: "Collecting changes for the activity log")
  end

  # The metadata for an entry filed under this firm, and this client if it has
  # one, with the changes it took. The caller must know the client is that
  # firm's. Tax records, and invoices for taxpayers, are only ever described in
  # the Tax log.
  def take(company_id:, organization_id:, tax: false)
    entries = owned_by(company_id, organization_id, waiting(tax: tax), tax: tax)
    details = metadata(entries, tax)
    entries.each { |entry| entry.taken = true }
    clear_slots
    [ details, entries ]
  end

  # Who still has a change no entry carried, as [ client, firm ], clients
  # first (nil: the firm itself). Recalculated results alone don't need an
  # entry of their own.
  def waiting_owners
    owners(waiting.select(&:detail)).map(&:last).uniq.sort_by { |company_id, _| company_id ? 0 : 1 }
  end

  def waiting_for?(company_id, organization_id)
    owned_by(company_id, organization_id, waiting).any?(&:detail)
  end

  # The same for the Tax log. A controller that also writes the Payroll log
  # leaves Payroll records to it.
  def waiting_in_tax?(organization_id, payroll_too:)
    entries = waiting(tax: true).select { |entry| entry.detail && (payroll_too || entry.for_tax) }
    owned_by(nil, organization_id, entries, tax: true).any?
  end

  # The entry that took these may still be undone; then they wait again.
  def give_back_on_rollback(transaction, entries)
    transaction.after_rollback { entries.each { |entry| entry.taken = false } } if entries.any?
  end

  private

  def clear_slots
    @slots = Hash.new { |hash, kind| hash[kind] = Set.new }
  end

  def add(record, entry)
    @entries << entry
    slots = @slots
    record.class.current_transaction.after_rollback do
      entry.dropped = true
      # An earlier change to the same record still needs its place.
      kept = @entries.any? { |other| other.waiting? && other.before && other.key == entry.key }
      slots.each_value { |keys| keys.delete(entry.key) } unless kept
    end
  end

  def record_values(record, event, before, after, hidden)
    if event == "updated"
      hidden += before.flat_map { |name, was| AuditPrivateText.changed_inside(name, was, after[name]) }
      same = before.keys.select { |name| AuditPrivateText.without(before[name]) == AuditPrivateText.without(after[name]) }
      before, after = before.except(*same), after.except(*same)
    end
    if before.empty? && after.empty? && hidden.empty? && event == "updated"
      add(record, counted(record, event)) if AuditTrackedModels.results?(record.class.name)
    else
      add(record, detailed(record, event, before, after, hidden))
    end
  end

  def detailed(record, event, before, after, hidden)
    entry = counted(record, event, detail: true)
    return entry unless slot?(entry)

    entry.name = AuditTrackedModels.record_name(record)&.then { |name| text(name) }
    entry.employee_id = record.employee_id if record.has_attribute?(:employee_id)
    entry.before = before.transform_values { |raw| value(raw) }
    entry.after = after.transform_values { |raw| value(raw) }
    # What each value really was, so two that read the same once shortened or
    # hidden are still told apart. Kept in memory only.
    entry.was = before.transform_values { |raw| AuditPrivateText.without(raw).hash }
    entry.now = after.transform_values { |raw| AuditPrivateText.without(raw).hash }
    entry.hidden = hidden
    entry
  end

  # Past the limit only the count matters, but a record already listed still
  # needs its last values.
  def slot?(entry)
    kind, limit = if entry.model != PAYCHECK then [ :other, RECORD_LIMIT ]
    elsif entry.event == "created" || @slots[:new_paychecks].include?(entry.key) then [ :new_paychecks, NEW_PAYCHECK_LIMIT ]
    else [ :paychecks, RECORD_LIMIT ]
    end
    slots = @slots[kind]
    return slots.include?(entry.key) if slots.size >= limit

    slots << entry.key
    true
  end

  def counted(record, event, detail: false)
    Entry.new(record.class.name, record.id, event, *owner(record), nil, nil, nil, nil, nil, detail,
      AuditTrackedModels.for_tax?(record), false, false)
  end

  # [ client, firm ], as far as the record itself says.
  def owner(record)
    model = record.class.name
    return [ nil, record.id ] if model == "Organization"
    return [ record.id, record.organization_id ] if model == "Company"

    through = AuditTrackedModels::OWNED_THROUGH[model]
    return (parent = record.public_send(through)) ? owner(parent) : [ nil, nil ] if through

    [ (record.company_id if model != "User" && record.has_attribute?(:company_id)),
      (record.organization_id if record.has_attribute?(:organization_id)) ]
  end

  def values_for(record, event, fields)
    before = {}
    after = {}
    case event
    when "deleted"
      fields.each { |name| before[name] = record.public_send(name) if record.has_attribute?(name) }
      return [ before.reject { |_, kept| blank?(kept) }, after, [] ]
    when "created"
      fields.each { |name| after[name] = record.public_send(name) if record.saved_change_to_attribute?(name) }
      after.reject! { |_, kept| blank?(kept) }
    else
      fields.each do |name|
        next unless record.saved_change_to_attribute?(name)

        before[name], after[name] = record.saved_change_to_attribute(name)
      end
    end
    [ before, after, AuditTrackedModels.hideable(record.class).select { |name| record.saved_change_to_attribute?(name) } ]
  end

  def blank?(kept) = kept.nil? || kept == "" || kept == [] || kept == {}

  def value(raw)
    case raw
    when nil, true, false, Integer, Float then raw
    when BigDecimal then raw.to_s("F")
    when String then text(raw)
    when ActiveSupport::TimeWithZone, Time, DateTime, Date then raw.iso8601
    when Array, Hash
      shown = AuditPrivateText.without(raw)
      json = shown.to_json
      json.bytesize > 2_000 || json.match?(TYPED_TAX_ID) ? "A list that isn't shown here" : shown
    else raw.to_s.truncate(TEXT_LIMIT)
    end
  end

  def text(raw) = raw.gsub(TYPED_TAX_ID, "[number hidden]").truncate(TEXT_LIMIT)

  def waiting(tax: false)
    @entries.select { |entry| entry.waiting? && (tax || !entry.for_tax) }
  end

  # A client's entry carries that client's changes and its firm's own. A
  # firm-wide entry carries anything of its firm's.
  def owned_by(company_id, organization_id, entries, tax: false)
    return [] if organization_id.nil?
    return owners(entries, tax: tax).filter_map { |entry, (_, firm_id)| entry if firm_id == organization_id } if company_id.nil?

    entries.select do |entry|
      entry.company_id ? entry.company_id == company_id && [ nil, organization_id ].include?(entry.organization_id) : entry.organization_id == organization_id
    end
  end

  # Each entry with its [ client, firm ]. One whose firm isn't known, or whose
  # record and client name different firms, is left out.
  def owners(entries, tax: false)
    # A Tax request can't read clients, so there a record must name its firm.
    company_ids = tax ? [] : entries.filter_map(&:company_id).uniq
    firms = company_ids.any? ? Company.where(id: company_ids).pluck(:id, :organization_id).to_h : {}
    entries.filter_map do |entry|
      firm_id = firms.fetch(entry.company_id, entry.organization_id)
      next if firm_id.nil? || (entry.organization_id && entry.organization_id != firm_id)

      # A client deleted in this request can't have entries of its own.
      [ entry, [ (entry.company_id if firms.key?(entry.company_id)), firm_id ] ]
    end
  end

  def metadata(entries, tax)
    return {} if entries.empty?

    records, results = entries.partition(&:detail)
    records = merge(records)
    new_paychecks = records.select { |entry| entry.model == PAYCHECK && entry.event == "created" }
    if new_paychecks.size > NEW_PAYCHECK_LIMIT
      records -= new_paychecks
      results += new_paychecks
    end
    counts = results.uniq(&:key).group_by(&:model).transform_values(&:size)
    records = records.partition { |entry| entry.model != PAYCHECK }.flatten
    listed = fit(records.select(&:before).first(RECORD_LIMIT).map { |entry| payload(tax ? without_values(entry) : entry) })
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
      merged.was = saves.reverse.map { |save| save.was.to_h }.reduce({}, :merge)
      merged.now = saves.map { |save| save.now.to_h }.reduce({}, :merge)
      merged.hidden = saves.flat_map { |save| save.hidden.to_a }.uniq
      merged.name = last.name || first.name
      merged.event = last.event == "deleted" ? "deleted" : first.event
      merged.after = {} if merged.event == "deleted"
      merged.before = {} if merged.event == "created"
      if merged.event == "updated"
        same = merged.after.keys.select { |name| merged.was[name] == merged.now[name] }
        merged.before = merged.before.except(*same)
        merged.after = merged.after.except(*same)
        next if merged.after.empty? && merged.hidden.empty?
      end
      merged
    end
  end

  # In the Tax log a Payroll record, such as an invoice, may be about a
  # taxpayer: its id and the fields that changed are all it says.
  def without_values(entry)
    return entry if AuditTrackedModels.tax?(entry.model)

    entry.dup.tap do |copy|
      copy.name = copy.employee_id = nil
      copy.hidden = entry.hidden | entry.before.keys | entry.after.keys
      copy.before = copy.after = {}
    end
  end

  # The same names an entry about one record has always used, once per record.
  # A value that reads the same before and after, though it changed, is named.
  def payload(entry)
    alike = entry.before.keys.select { |name| entry.after.key?(name) && entry.before[name] == entry.after[name] }
    entry = entry.dup.tap do |copy|
      copy.before, copy.after = entry.before.except(*alike), entry.after.except(*alike)
      copy.hidden = entry.hidden | alike
    end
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
