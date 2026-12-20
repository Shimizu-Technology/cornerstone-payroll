# frozen_string_literal: true

class SignedFormUploadService
  class Error < StandardError
    attr_reader :field, :code

    def initialize(message, field: :base, code: nil)
      super(message)
      @field = field
      @code = code
    end
  end

  class DuplicateUploadError < Error; end
  class TargetNotFoundError < StandardError; end

  def initialize(
    company:,
    employee:,
    actor:,
    form_kind:,
    file:,
    received_on:,
    legibility_confirmed:,
    employee_w4_election_id: nil,
    employee_change_request_id: nil,
    employee_i9_record_id: nil,
    replaces_upload_id: nil,
    form_year: nil,
    notes: nil,
    extra_required_switches: [],
    storage: R2StorageService.new,
    ip_address: nil,
    user_agent: nil
  )
    @company = company
    @employee = employee
    @actor = actor
    @form_kind = form_kind.to_s.strip.downcase
    @file = file
    @received_on = received_on
    @legibility_confirmed = legibility_confirmed
    @employee_w4_election_id = employee_w4_election_id.presence
    @employee_change_request_id = employee_change_request_id.presence
    @employee_i9_record_id = employee_i9_record_id.presence
    @replaces_upload_id = replaces_upload_id.presence
    @form_year = form_year.presence
    @notes = notes
    @extra_required_switches = Array(extra_required_switches).map(&:to_s).uniq
    @storage = storage
    @ip_address = ip_address
    @user_agent = user_agent
  end

  def call!(after_record: nil, &revalidate_write_access)
    Current.prevent_view_as_side_effects!
    validate_form_kind_and_switches!
    ensure_legibility_confirmed!
    parsed_received_on = parse_received_on!
    normalized_notes = validate_notes!
    parsed_form_year = parse_form_year!

    validated = SignedFormUploadFileValidator.new(@file, form_kind: @form_kind).validate!

    # Fast-fail target & duplicate validation before writing to private storage.
    precheck_targets_and_duplicates!(validated.sha256)

    storage_key = build_storage_key(validated.extension)
    uploaded_key = nil
    upload = nil

    # Private bucket only; discard any URL and never overwrite existing keys.
    @storage.upload_immutable_private(storage_key, validated.bytes, content_type: validated.content_type)
    uploaded_key = storage_key

    EmployeeSignedFormUpload.transaction(requires_new: true) do
      Company.lock.find(@company.id)
      revalidate_write_access&.call
      @employee.lock!

      with_required_switches_open! do
        replaces_upload = resolve_replaces_upload!
        w4_election, i9_record, w4_request = resolve_target_records!(replaces_upload)
        w4_request&.lock!
        resolved_form_year = resolve_form_year(parsed_form_year, w4_election, w4_request)
        check_duplicate!(w4_election: w4_election, i9_record: i9_record, w4_request: w4_request, sha256: validated.sha256)

        upload = EmployeeSignedFormUpload.create!(
          company: @company,
          employee: @employee,
          uploaded_by: @actor,
          form_kind: @form_kind,
          employee_w4_election: w4_election,
          employee_change_request: w4_request,
          employee_i9_record: i9_record,
          replaces_upload: replaces_upload,
          received_on: parsed_received_on,
          form_year: resolved_form_year,
          linked_to_legacy_source: legacy_source_flag(w4_election, w4_request),
          legibility_confirmed_at: Time.current,
          original_filename: validated.original_filename,
          content_type: validated.content_type,
          byte_size: validated.byte_size,
          sha256: validated.sha256,
          storage_key: storage_key,
          scan_status: ClientDocumentScanner.adapter.initial_status,
          notes: normalized_notes
        )

        AuditLog.record!(
          user: @actor,
          company_id: @company.id,
          organization_id: @company.organization_id,
          action: "signed_form_upload#create",
          record_type: "EmployeeSignedFormUpload",
          record_id: upload.id,
          event_category: "compliance",
          ip_address: @ip_address,
          user_agent: @user_agent,
          metadata: {
            form_kind: upload.form_kind,
            employee_id: @employee.id,
            employee_w4_election_id: upload.employee_w4_election_id,
            employee_change_request_id: upload.employee_change_request_id,
            employee_i9_record_id: upload.employee_i9_record_id,
            replaces_upload_id: upload.replaces_upload_id,
            linked_to_legacy_source: upload.linked_to_legacy_source? || nil,
            content_type: upload.content_type,
            byte_size: upload.byte_size,
            sha256: upload.sha256,
            purpose: upload.form_kind == "i9" ? "i9_verification" : "#{upload.form_kind}_record"
          }.compact
        )
        after_record&.call(upload)
      end
    end

    upload
  rescue SignedFormUploadFileValidator::InvalidFile => error
    raise Error.new(error.message, field: :file)
  rescue ActiveRecord::RecordNotUnique => error
    reconcile_failed_upload!(uploaded_key) if uploaded_key
    if error.message.include?("unique_sha256")
      raise DuplicateUploadError.new(duplicate_message, field: :file)
    end
    raise
  rescue StandardError
    reconcile_failed_upload!(uploaded_key) if uploaded_key
    raise
  end

  private

  # A scan on a pending W-4 review is the paper form under review, never one
  # entered before paper entry existed.
  def legacy_source_flag(w4_election, w4_request)
    return w4_election.source.in?(EmployeeSignedFormUpload::LEGACY_PAPER_W4_SOURCES) if w4_election

    false if w4_request
  end

  def form_switch_key
    EmployeeSignedFormUpload::FORM_SWITCH_KEYS[@form_kind]
  end

  def validate_form_kind_and_switches!
    unless EmployeeSignedFormUpload::FORM_KINDS.include?(@form_kind)
      raise Error.new("Unsupported form kind", field: :form_kind)
    end
    if form_switch_key.nil?
      raise ModuleSwitch::Off, "This form module is not enabled for this company"
    end
    unless ModuleSwitch.on?(@company, EmployeeSignedFormUpload::SWITCH_KEY)
      raise ModuleSwitch::Off, "Signed paper form uploads are not enabled for this company"
    end
    unless ModuleSwitch.on?(@company, form_switch_key)
      raise ModuleSwitch::Off, "This form module is not enabled for this company"
    end
    @extra_required_switches.each do |extra_key|
      unless ModuleSwitch.on?(@company, extra_key)
        raise ModuleSwitch::Off, "This form module is not enabled for this company"
      end
    end
  end

  def with_required_switches_open!
    keys = ([ EmployeeSignedFormUpload::SWITCH_KEY, form_switch_key ] + @extra_required_switches).uniq
    open_switches_in_order(keys) { yield }
  end

  def open_switches_in_order(keys, &block)
    return block.call if keys.empty?

    head, *tail = keys
    ModuleSwitch.with_open!(@company, head) do
      open_switches_in_order(tail, &block)
    end
  end

  def ensure_legibility_confirmed!
    confirmed = ActiveModel::Type::Boolean.new.cast(@legibility_confirmed) == true
    return if confirmed

    raise Error.new(
      "Confirm that all pages, entries, and signatures are complete and legible before uploading.",
      field: :legibility_confirmed
    )
  end

  def parse_received_on!
    raw = @received_on.presence
    raise Error.new("Enter the date the signed paper form was received.", field: :received_on) if raw.blank?

    date = raw.is_a?(Date) ? raw : Date.iso8601(raw.to_s.strip)
    if date > PayrollBusinessClock.today
      raise Error.new("Date received can't be in the future.", field: :received_on)
    end
    date
  rescue Date::Error
    raise Error.new("Enter a valid date received in YYYY-MM-DD format.", field: :received_on)
  end

  def validate_notes!
    return nil if @notes.blank?

    value = @notes.to_s.strip
    return nil if value.blank?
    if value.length > EmployeeSignedFormUpload::MAX_NOTES_LENGTH
      raise Error.new("Notes must be 500 characters or fewer.", field: :notes)
    end

    if @form_kind == "w9" && W9Digital.full_tin?(value)
      raise Error.new("Remove taxpayer IDs from the notes.", field: :notes)
    end
    HrTaskEvidence.reject_identifiers!(value)
    value
  rescue HrTaskWriter::Invalid => error
    raise Error.new(error.message, field: :notes)
  end

  def parse_form_year!
    return nil if @form_year.blank?

    unless @form_kind == "w4"
      raise Error.new("Form year applies only to W-4 uploads.", field: :form_year)
    end
    unless @form_year.to_s.match?(/\A\d{4}\z/)
      raise Error.new("Enter a valid four-digit form year.", field: :form_year)
    end

    year = @form_year.to_i
    max_year = Date.current.year + 1
    unless year.between?(1987, max_year)
      raise Error.new("Form year must be between 1987 and #{max_year}.", field: :form_year)
    end
    year
  end

  def precheck_targets_and_duplicates!(sha256)
    replaces_upload = resolve_replaces_upload!
    w4_election, i9_record, w4_request = resolve_target_records!(replaces_upload)
    check_duplicate!(w4_election: w4_election, i9_record: i9_record, w4_request: w4_request, sha256: sha256)
  end

  def resolve_replaces_upload!
    return nil if @replaces_upload_id.blank?

    found = EmployeeSignedFormUpload.where(
      company_id: @company.id,
      employee_id: @employee.id,
      form_kind: @form_kind
    ).find_by(id: @replaces_upload_id)
    raise TargetNotFoundError, "Previous upload not found for this employee and form type" unless found

    found
  end

  def resolve_target_records!(replaces_upload)
    if @employee_change_request_id || replaces_upload&.employee_change_request_id
      return resolve_w4_request_target!(replaces_upload)
    end

    case @form_kind
    when "w4"
      election_id = @employee_w4_election_id || replaces_upload&.employee_w4_election_id
      raise Error.new("Select the paper W-4 election this scan supports.", field: :employee_w4_election_id) if election_id.blank?

      election = EmployeeW4Election.where(company_id: @company.id, employee_id: @employee.id).find_by(id: election_id)
      raise TargetNotFoundError, "W-4 election not found for this employee" unless election
      unless election.source.in?(EmployeeSignedFormUpload::PAPER_ELIGIBLE_W4_SOURCES)
        raise Error.new("Signed paper scans can only attach to a paper or entered W-4 election.", field: :employee_w4_election_id)
      end
      if replaces_upload && replaces_upload.employee_w4_election_id != election.id
        raise Error.new("Replacement scan must match the previous upload's W-4 election.", field: :replaces_upload_id)
      end

      [ election, nil ]
    when "i9"
      record_id = @employee_i9_record_id || replaces_upload&.employee_i9_record_id
      raise Error.new("Select the paper I-9 record this scan supports.", field: :employee_i9_record_id) if record_id.blank?

      record = EmployeeI9Record.where(company_id: @company.id, employee_id: @employee.id).find_by(id: record_id)
      raise TargetNotFoundError, "I-9 record not found for this employee" unless record
      if replaces_upload && replaces_upload.employee_i9_record_id != record.id
        raise Error.new("Replacement scan must match the previous upload's I-9 record.", field: :replaces_upload_id)
      end

      [ nil, record ]
    when "w9"
      unless @employee.contractor?
        raise Error.new("Paper W-9 uploads apply only to 1099 contractors.", field: :employee_id)
      end
      if @employee_w4_election_id || @employee_change_request_id || @employee_i9_record_id
        raise Error.new("Paper W-9 uploads cannot reference W-4 or I-9 records.", field: :form_kind)
      end

      [ nil, nil ]
    else
      raise Error.new("Unsupported form kind", field: :form_kind)
    end
  end

  def resolve_w4_request_target!(replaces_upload)
    if @form_kind != "w4" || @employee_w4_election_id || @employee_i9_record_id
      raise Error.new("Select only one paper W-4 target.", field: :employee_change_request_id)
    end
    request_id = @employee_change_request_id || replaces_upload.employee_change_request_id
    request = EmployeeChangeRequest.w4.find_by(id: request_id, company_id: @company.id, employee_id: @employee.id,
      employee_w4_signature_id: nil, status: %i[pending approved])
    raise TargetNotFoundError, "Paper W-4 request not found for this employee" unless request

    if replaces_upload && replaces_upload.employee_change_request_id != request.id
      raise Error.new("Replacement scan must match the previous upload's W-4 request.", field: :replaces_upload_id)
    end

    [ nil, nil, request ]
  end

  def resolve_form_year(parsed_form_year, w4_election, w4_request)
    return nil unless @form_kind == "w4"

    parsed_form_year || w4_election&.w4_form_version || w4_request&.proposed_changes&.fetch("w4_form_version")
  end

  def check_duplicate!(w4_election:, i9_record:, w4_request:, sha256:)
    scope = EmployeeSignedFormUpload.where(company_id: @company.id, employee_id: @employee.id, sha256: sha256)
    duplicate = if w4_election
      scope.where(id: w4_election.linked_signed_form_uploads.select(:id)).exists?
    elsif w4_request
      scope.where(employee_change_request_id: w4_request.id).exists?
    elsif i9_record
      scope.where(employee_i9_record_id: i9_record.id).exists?
    elsif @form_kind == "w9"
      scope.where(form_kind: "w9").exists?
    else
      false
    end

    raise DuplicateUploadError.new(duplicate_message, field: :file) if duplicate
  end

  def duplicate_message
    "This exact file has already been uploaded for this form record. Choose a clearer or updated scan to upload a replacement."
  end

  def build_storage_key(extension)
    date_segment = Time.current.utc.strftime("%Y/%m")
    StagingStoragePolicy.new_key(
      "signed_forms/company_#{@company.id}/#{@form_kind}/#{date_segment}/#{SecureRandom.uuid}.#{extension}"
    )
  end

  # Reconcile an uncommitted storage object after a failed DB transaction.
  # Never deletes any key referenced by a committed row.
  def reconcile_failed_upload!(storage_key)
    return if storage_key.blank?
    return if EmployeeSignedFormUpload.where(company_id: @company.id, storage_key: storage_key).exists?

    @storage.delete(storage_key)
  rescue StandardError => error
    begin
      PortalUploadCleanup.find_or_create_by!(company_id: @company.id, file_key: storage_key)
    rescue StandardError => persistence_error
      Rails.logger.error("Signed form upload cleanup intent unavailable: #{persistence_error.class.name}")
    end
    Rails.logger.error("Rolled back signed form upload cleanup scheduled: #{error.class.name}")
  end
end
