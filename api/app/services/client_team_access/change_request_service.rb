# frozen_string_literal: true

module ClientTeamAccess
  class ChangeRequestService
    class ValidationError < StandardError
      attr_reader :details

      def initialize(message, details: {})
        @details = details
        super(message)
      end
    end

    class IdempotencyConflict < StandardError; end

    Result = Struct.new(:thread, :message, :request, :replayed, keyword_init: true)

    REQUEST_TYPES = %w[add_user remove_user change_role].freeze
    REQUEST_TYPE_LABELS = {
      "add_user" => "Add a team member",
      "remove_user" => "Remove access",
      "change_role" => "Change role"
    }.freeze
    ROLE_LABELS = DirectoryQuery::ACCESS_LEVEL_LABELS

    MAX_NAME_LENGTH = 160
    MAX_EMAIL_LENGTH = 254
    MAX_NOTES_LENGTH = 1000
    MAX_IDEMPOTENCY_KEY_LENGTH = 128

    def initialize(company:, actor:, params:, expected_organization_id: nil, request_context: {})
      @company = company
      @actor = actor
      @params = params
      @expected_organization_id = expected_organization_id || company&.organization_id
      @request_context = request_context || {}
    end

    def call!
      Current.prevent_view_as_side_effects!
      parsed = parse_and_validate_input!

      thread = nil
      message = nil
      request_summary = nil
      replayed = false

      ModuleSwitch.with_open_locks(
        @company,
        [ ModuleSwitch::FIRM_OPS_KEY ],
        expected_organization_id: @expected_organization_id,
        organization_lock: "FOR SHARE"
      ) do |locked|
        locked_company = locked.fetch(:company)
        PlatformEntitlements.require_module!(locked_company, ClientPortalAccess::CLIENT_PORTAL_MODULE)
        unless locked.fetch(:activations).key?(ModuleSwitch::FIRM_OPS_KEY)
          raise ModuleSwitch::Off, "Team access is not enabled for this company."
        end

        actor = revalidate_manager!(locked_company)

        if parsed[:idempotency_key].present?
          existing = ClientPortalThread.find_by(
            company_id: locked_company.id,
            created_by_id: actor.id,
            idempotency_key: parsed[:idempotency_key]
          )
          if existing
            unless matching_idempotency_payload?(existing, parsed)
              raise IdempotencyConflict, "This retry key was used for a different team access request."
            end

            thread = existing
            message = existing.messages.chronological.first
            request_summary = saved_request_summary(existing)
            replayed = true
            next
          end
        end

        target_user = resolve_target_user!(locked_company, parsed)
        request_summary = finalize_request!(parsed, target_user)
        subject = build_subject(request_summary)
        body = build_body(request_summary, actor)
        creation_payload = build_creation_payload(parsed, request_summary, subject, body)

        thread = ClientPortalThread.create!(
          company_id: locked_company.id,
          created_by: actor,
          idempotency_key: parsed[:idempotency_key],
          creation_payload: creation_payload,
          subject: subject
        )
        message = ClientPortalMessage.create!(
          client_portal_thread: thread,
          company_id: locked_company.id,
          author: actor,
          body: body
        )

        record_audit_entries!(actor: actor, company: locked_company, thread: thread, message: message,
          request_summary: request_summary)
        PortalNotifications.message_created!(message)
      end

      thread.reload
      ClientPortalThreadChannel.broadcast_thread(thread, event: "thread_created") unless replayed

      Result.new(thread: thread, message: message, request: request_summary, replayed: replayed)
    end

    private

    def parse_and_validate_input!
      errors = {}

      request_type = clean_single_line(@params[:request_type]).downcase
      unless REQUEST_TYPES.include?(request_type)
        errors[:request_type] = [ "must be add_user, remove_user, or change_role" ]
      end

      target_user_id = parse_target_user_id(@params[:target_user_id], errors)
      target_name = clean_single_line(@params[:target_name])
      target_email = clean_single_line(@params[:target_email]).downcase
      requested_role = clean_single_line(@params[:requested_role]).downcase.presence
      notes = clean_multiline(@params[:notes])
      idempotency_key = clean_single_line(@params[:idempotency_key]).presence

      errors[:target_name] = [ "is too long (maximum is #{MAX_NAME_LENGTH} characters)" ] if target_name.length > MAX_NAME_LENGTH
      errors[:target_email] = [ "is too long (maximum is #{MAX_EMAIL_LENGTH} characters)" ] if target_email.length > MAX_EMAIL_LENGTH
      errors[:notes] = [ "is too long (maximum is #{MAX_NOTES_LENGTH} characters)" ] if notes.length > MAX_NOTES_LENGTH
      if idempotency_key && idempotency_key.length > MAX_IDEMPOTENCY_KEY_LENGTH
        errors[:idempotency_key] = [ "is too long (maximum is #{MAX_IDEMPOTENCY_KEY_LENGTH} characters)" ]
      end

      if request_type == "add_user"
        errors[:target_name] = [ "is required" ] if target_name.blank?
        validate_required_email!(target_email, errors)
        validate_requested_role!(requested_role, errors)
        target_user_id = nil
      elsif request_type == "change_role"
        validate_requested_role!(requested_role, errors)
        validate_target_identity!(target_user_id, target_name, target_email, errors)
      elsif request_type == "remove_user"
        requested_role = nil
        validate_target_identity!(target_user_id, target_name, target_email, errors)
      end

      raise_validation!(errors) if errors.any?

      {
        request_type: request_type,
        target_user_id: target_user_id,
        target_name: target_name.presence,
        target_email: target_email.presence,
        requested_role: requested_role,
        notes: notes.presence,
        idempotency_key: idempotency_key
      }
    end

    def parse_target_user_id(raw_value, errors)
      return nil if raw_value.nil? || raw_value.to_s.strip.empty?

      parsed = Integer(raw_value.to_s.strip, 10)
      return parsed if parsed.positive?

      errors[:target_user_id] = [ "must be a valid team member" ]
      nil
    rescue ArgumentError
      errors[:target_user_id] = [ "must be a valid team member" ]
      nil
    end

    def validate_required_email!(email, errors)
      if email.blank?
        errors[:target_email] = [ "is required" ]
      elsif !email.match?(URI::MailTo::EMAIL_REGEXP)
        errors[:target_email] = [ "must be a valid email address" ]
      end
    end

    def validate_requested_role!(role, errors)
      return if User::CLIENT_ACCESS_LEVELS.include?(role)

      errors[:requested_role] = [ "must be manager or viewer" ]
    end

    def validate_target_identity!(target_user_id, target_name, target_email, errors)
      return if target_user_id.present? || errors[:target_user_id].present?

      errors[:target_name] = [ "is required when no team member is selected" ] if target_name.blank?
      validate_required_email!(target_email, errors)
    end

    def revalidate_manager!(locked_company)
      actor = User.lock.find_by(id: @actor.id)
      locked_company.company_assignments.where(user_id: @actor.id).lock.load
      allowed = actor&.client? &&
        actor.client_access_level == "manager" &&
        !actor.client_viewer? &&
        actor.practice_company_id.nil? &&
        actor.payroll_access_allowed?(deactivate_closed_practice: false) &&
        actor.can_access_company?(locked_company.id) &&
        !locked_company.practice_copy? &&
        !locked_company.test_workspace_read_only?

      raise ClientPortalAccess::CompanyWriteAccessChanged unless allowed

      actor
    end

    def resolve_target_user!(locked_company, parsed)
      return nil unless parsed[:target_user_id].present?

      user = DirectoryQuery.new(company: locked_company).scope.find_by(id: parsed[:target_user_id])
      unless user
        raise ValidationError.new(
          "Select a team member from this company.",
          details: { target_user_id: [ "must belong to this company's team access directory" ] }
        )
      end

      user
    end

    def finalize_request!(parsed, target_user)
      current_role = target_user&.client_access_level
      target_name = target_user ? target_user.name : parsed[:target_name]
      target_email = target_user ? target_user.email : parsed[:target_email]

      if parsed[:request_type] == "change_role" && target_user.present? && current_role == parsed[:requested_role]
        raise ValidationError.new(
          "Requested role must be different from the current role.",
          details: { requested_role: [ "must be different from the current role" ] }
        )
      end

      {
        request_type: parsed[:request_type],
        target_user_id: target_user&.id,
        target_name: target_name,
        target_email: target_email,
        current_role: current_role,
        requested_role: parsed[:requested_role],
        notes: parsed[:notes]
      }
    end

    def build_subject(request_summary)
      label = case request_summary[:request_type]
      when "add_user" then "Add #{request_summary[:target_name]}"
      when "remove_user" then "Remove #{request_summary[:target_name]}"
      when "change_role" then "Change role for #{request_summary[:target_name]}"
      end
      "Team access request: #{label}".first(200)
    end

    def build_body(request_summary, actor)
      lines = [
        "Team access change request",
        "Request type: #{REQUEST_TYPE_LABELS.fetch(request_summary[:request_type])}",
        "Person: #{request_summary[:target_name]} (#{request_summary[:target_email]})"
      ]
      if request_summary[:current_role].present?
        lines << "Current access: #{ROLE_LABELS.fetch(request_summary[:current_role])}"
      end
      if request_summary[:requested_role].present?
        lines << "Requested access: #{ROLE_LABELS.fetch(request_summary[:requested_role])}"
      end
      lines << "Requested by: #{actor.name} (#{actor.email})"
      lines << "Notes: #{request_summary[:notes]}" if request_summary[:notes].present?
      lines.join("\n")
    end

    def idempotency_fingerprint(parsed)
      {
        "kind" => "team_access_change_request",
        "request_type" => parsed[:request_type],
        "target_user_id" => parsed[:target_user_id],
        "target_name" => parsed[:target_name],
        "target_email" => parsed[:target_email],
        "requested_role" => parsed[:requested_role],
        "notes" => parsed[:notes]
      }
    end

    def matching_idempotency_payload?(existing, parsed)
      payload = existing.creation_payload
      payload.is_a?(Hash) && payload["input"] == idempotency_fingerprint(parsed)
    end

    def saved_request_summary(existing)
      payload = existing.creation_payload
      snapshot = payload.is_a?(Hash) ? payload["request"] : nil
      return snapshot.symbolize_keys if snapshot.is_a?(Hash)

      {
        request_type: payload["request_type"],
        target_user_id: payload["target_user_id"],
        target_name: payload["target_name"],
        target_email: payload["target_email"],
        current_role: payload["current_role"],
        requested_role: payload["requested_role"],
        notes: payload["notes"]
      }
    end

    def build_creation_payload(parsed, request_summary, subject, body)
      {
        kind: "team_access_change_request",
        input: idempotency_fingerprint(parsed),
        request: request_summary.stringify_keys,
        request_type: request_summary[:request_type],
        target_user_id: request_summary[:target_user_id],
        target_name: request_summary[:target_name],
        target_email: request_summary[:target_email],
        current_role: request_summary[:current_role],
        requested_role: request_summary[:requested_role],
        notes: request_summary[:notes],
        subject: subject,
        body: body
      }
    end

    def record_audit_entries!(actor:, company:, thread:, message:, request_summary:)
      context = @request_context.slice(:ip_address, :user_agent)
      PortalActivity.record!(
        user: actor,
        record: thread,
        action: "client_portal_threads#create",
        metadata: {
          subject: thread.subject,
          team_access_request_type: request_summary[:request_type]
        },
        **context
      )
      PortalActivity.record!(
        user: actor,
        record: message,
        action: "client_portal_messages#create",
        metadata: PortalActivity.message_metadata(message).merge(
          team_access_request_type: request_summary[:request_type]
        ),
        **context
      )
      AuditLog.record!(
        user: actor,
        company_id: company.id,
        action: "client_team_access#change_request",
        record_type: "ClientPortalThread",
        record_id: thread.id,
        subject_name: thread.subject,
        event_category: "security",
        ip_address: context[:ip_address],
        user_agent: context[:user_agent],
        metadata: {
          request_type: request_summary[:request_type],
          thread_id: thread.id,
          message_id: message.id,
          target_user_id: request_summary[:target_user_id],
          target_email: request_summary[:target_email],
          current_role: request_summary[:current_role],
          requested_role: request_summary[:requested_role]
        }.compact
      )
    end

    def clean_single_line(value)
      value.to_s.gsub(/[\r\n\t]+/, " ").gsub(/[[:cntrl:]]/, "").strip.squeeze(" ")
    end

    def clean_multiline(value)
      value.to_s.gsub("\r\n", "\n").tr("\r", "\n").gsub(/[^\S\n]+/, " ").gsub(/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]/, "").strip
    end

    def raise_validation!(errors)
      first_field, first_messages = errors.first
      message = "#{first_field.to_s.humanize} #{first_messages.first}"
      raise ValidationError.new(message, details: errors)
    end
  end
end
