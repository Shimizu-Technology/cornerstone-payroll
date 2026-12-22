# frozen_string_literal: true

module Timekeeping
  # Site location rules for phone punches (p3.03, #876): each site's pin and
  # allowed radius, and the company's phone clock-in location policy.
  # Administrators change them; time supervisors and the phone clock read
  # them. Everything sits behind the company's timekeeping.phone_clock switch,
  # and a company without a policy row is "off".
  class SiteLocationRules
    include ManagementAudience

    SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY

    class Error < StandardError
      attr_reader :code, :status

      def initialize(code, message, status:)
        @code = code
        @status = status
        super(message)
      end
    end

    class ValidationError < Error
      def initialize(code, message)
        super(code, message, status: :unprocessable_entity)
      end
    end

    class NotFoundError < Error
      def initialize(code = "site_not_found", message = "Site not found.")
        super(code, message, status: :not_found)
      end
    end

    class AuthorizationError < Error
      def initialize(code = "timekeeping_unavailable", message = "Timekeeping access is unavailable.")
        super(code, message, status: :not_found)
      end
    end

    POLICY_DESCRIPTIONS = {
      "off" => "Phone clock-ins never ask for a location.",
      "flag" => "Phone clock-ins ask for a location and always go through. Clock-ins outside a site, or without a location, are flagged for review.",
      "require" => "Phone clock-ins at a pinned site must be inside its radius."
    }.freeze

    WORKER_NOTICE = "Your employer checks your location once, when you clock in on your phone, to confirm you are at " \
      "your work site. It is not tracked at any other time. Your time record keeps whether you were inside the site " \
      "and how far away you were, not your exact position."

    class << self
      def enabled?(company)
        policy = TimekeepingLocationPolicy.find_by(company_id: company.id)
        policy.present? && !policy.off?
      end

      # The active sites the worker is assigned to, or nil when they have no
      # assignment or none of its sites is still active. A multi-site worker is
      # judged against their own sites only, never another department's.
      def assigned_active_sites(company, subject)
        return nil unless subject

        assignment = TimekeepingWorkerAssignment.active
          .where(company_id: company.id, clock_subject_id: subject.id).first
        return nil unless assignment

        sites = TimekeepingSite.active.where(company_id: company.id)
          .where(id: assignment.assignment_sites.where(company_id: company.id).select(:site_id)).order(:id).to_a
        sites.presence
      end

      # The phone clock's view of the rules: nil while the policy is off, so
      # the clock behaves exactly as before and never asks for a location.
      # subject scopes the pinned sites to the worker's own assigned sites.
      def clock_payload(company, subject: nil)
        policy = TimekeepingLocationPolicy.find_by(company_id: company.id)
        return nil if policy.nil? || policy.off?

        assigned = assigned_active_sites(company, subject)
        pinned_ids = if assigned
          assigned.select(&:location_pinned?).map(&:id)
        else
          TimekeepingSite.active.pinned.where(company_id: company.id).order(:id).pluck(:id)
        end
        {
          "enforcement" => policy.enforcement,
          "unavailable_action" => policy.unavailable_action,
          "pinned_site_ids" => pinned_ids.map(&:to_s),
          "notice" => WORKER_NOTICE
        }
      end

      # Callers hold the company FOR UPDATE. True when taking this site's pin
      # away (clearing or archiving it) would leave a policy that is on with no
      # pinned active site to check, which would fail open.
      def last_active_pin?(company, site)
        policy = TimekeepingLocationPolicy.find_by(company_id: company.id)
        return false if policy.nil? || policy.off? || !site.location_pinned? || site.archived?

        !TimekeepingSite.active.pinned.where(company_id: company.id).where.not(id: site.id).exists?
      end

      def serialize_site(site)
        {
          id: site.id,
          name: site.name,
          code: site.code,
          status: site.status,
          pin: site.location_pinned? ? serialize_pin(site) : nil
        }
      end

      def serialize_pin(site)
        {
          latitude: site.latitude.to_f,
          longitude: site.longitude.to_f,
          radius_meters: site.geofence_radius_meters,
          label: site.location_label,
          set_at: site.location_set_at.iso8601,
          set_by_name: site.location_set_by_user&.name.presence || "A staff user"
        }
      end
    end

    def payload(company:, can_manage:)
      require_module_on!(company)
      policy = TimekeepingLocationPolicy.effective_for(company)
      sites = TimekeepingSite.where(company_id: company.id).includes(:location_set_by_user).ordered.to_a
      {
        company_id: company.id,
        can_manage: can_manage,
        place_search_provider: Timekeeping::PlaceSearch.provider&.to_s,
        place_search_available: can_manage && Timekeeping::PlaceSearch.enabled? && !StagingOutboundPolicy.staging?,
        radius_bounds: { min_meters: TimekeepingSite::MIN_GEOFENCE_RADIUS_METERS, max_meters: TimekeepingSite::MAX_GEOFENCE_RADIUS_METERS },
        accuracy_allowance_bounds: {
          min_meters: 0, max_meters: TimekeepingLocationPolicy::MAX_ACCURACY_ALLOWANCE_METERS,
          default_meters: TimekeepingLocationPolicy::DEFAULT_ACCURACY_ALLOWANCE_METERS
        },
        policy: serialize_policy(policy),
        worker_notice: WORKER_NOTICE,
        sites: sites.map { |site| self.class.serialize_site(site) }
      }
    end

    def update_policy!(company:, params:, authorize:)
      enforcement = normalize_choice!(params[:enforcement], TimekeepingLocationPolicy::ENFORCEMENTS,
        code: "invalid_enforcement", message: "Choose off, flag or require.")
      unavailable_action = normalize_choice!(params[:unavailable_action], TimekeepingLocationPolicy::UNAVAILABLE_ACTIONS,
        code: "invalid_unavailable_action", message: "Choose block or flag for a refused or unavailable location.")
      allowance_provided = params.key?(:accuracy_allowance_meters) || params.key?("accuracy_allowance_meters")
      allowance = accuracy_allowance!(params[:accuracy_allowance_meters] || params["accuracy_allowance_meters"]) if allowance_provided

      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        if enforcement != "off" && !TimekeepingSite.active.pinned.exists?(company_id: locked_company.id)
          raise ValidationError.new("site_pin_required", "Pin at least one active site before turning location rules on.")
        end

        policy = TimekeepingLocationPolicy.lock("FOR UPDATE").find_by(company_id: locked_company.id) ||
          TimekeepingLocationPolicy.new(company: locked_company)
        before = policy.persisted? ? serialize_policy(policy) : serialize_policy(TimekeepingLocationPolicy.effective_for(locked_company))
        # Left out, the allowance keeps its saved value, so an older screen never resets it.
        policy.assign_attributes(enforcement: enforcement, unavailable_action: unavailable_action, updated_by_user: locked_actor)
        policy.accuracy_allowance_meters = allowance if allowance_provided
        policy.save! if policy.new_record? || policy.changed?
        after = serialize_policy(policy)
        audited = %i[enforcement unavailable_action accuracy_allowance_meters]
        if before.slice(*audited) != after.slice(*audited)
          audit!(locked_company, locked_actor, "TimekeepingLocationPolicy", policy.id, "timekeeping_location_policy#update",
            before: before.slice(*audited), after: after.slice(*audited))
        end
        after
      end
    end

    def update_site_pin!(company:, site_id:, params:, authorize:)
      id = parse_site_id!(site_id)
      latitude = decimal_in_range!(params[:latitude], -90, 90, code: "invalid_latitude", message: "Latitude must be a number from -90 to 90.")
      longitude = decimal_in_range!(params[:longitude], -180, 180, code: "invalid_longitude", message: "Longitude must be a number from -180 to 180.")
      radius = radius_meters!(params[:radius_meters])
      label = normalize_label!(params[:label])

      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_active_site!(locked_company, id)
        before = site.location_pinned? ? audit_pin(site) : nil
        site.assign_attributes(latitude: latitude, longitude: longitude, geofence_radius_meters: radius, location_label: label,
          location_set_at: Time.current, location_set_by_user: locked_actor)
        save_site!(site)
        audit!(locked_company, locked_actor, "TimekeepingSite", site.id, "timekeeping_site#set_location", before: before, after: audit_pin(site))
        self.class.serialize_site(site)
      end
    end

    def clear_site_pin!(company:, site_id:, authorize:)
      id = parse_site_id!(site_id)

      with_operator_write_lock(company: company, authorize: authorize) do |locked_company, locked_actor|
        site = find_active_site!(locked_company, id)
        next self.class.serialize_site(site) unless site.location_pinned?

        if self.class.last_active_pin?(locked_company, site)
          raise ValidationError.new("last_site_pin", "Turn location rules off before removing the last site pin.")
        end

        before = audit_pin(site)
        site.assign_attributes(latitude: nil, longitude: nil, geofence_radius_meters: nil, location_label: nil,
          location_set_at: nil, location_set_by_user: nil)
        save_site!(site)
        audit!(locked_company, locked_actor, "TimekeepingSite", site.id, "timekeeping_site#clear_location", before: before, after: nil)
        self.class.serialize_site(site)
      end
    end

    private

    def require_module_on!(company)
      raise ModuleSwitch::Off, "This module is off" unless ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def parse_site_id!(site_id)
      Timekeeping::Assignments.parse_positive_id(site_id, code: "invalid_site", message: "Choose a valid site.")
    rescue Timekeeping::Assignments::ValidationError => error
      raise ValidationError.new(error.code, error.message)
    end

    def serialize_policy(policy)
      {
        enforcement: policy.enforcement,
        unavailable_action: policy.unavailable_action,
        accuracy_allowance_meters: policy.accuracy_allowance_meters,
        description: POLICY_DESCRIPTIONS.fetch(policy.enforcement),
        updated_at: policy.updated_at&.iso8601,
        updated_by_name: policy.updated_by_user&.name
      }
    end

    def audit_pin(site)
      {
        latitude: site.latitude.to_f,
        longitude: site.longitude.to_f,
        radius_meters: site.geofence_radius_meters,
        label: site.location_label
      }
    end

    def find_active_site!(company, id)
      site = TimekeepingSite.where(company_id: company.id).lock("FOR UPDATE").find_by(id: id)
      raise NotFoundError unless site
      raise ValidationError.new("site_archived", "That site is archived. Pins can be changed on active sites only.") if site.archived?

      site
    end

    def save_site!(site)
      site.save!
    rescue ActiveRecord::RecordInvalid => error
      raise ValidationError.new("invalid_site_pin", error.record.errors.full_messages.to_sentence)
    end

    def accuracy_allowance!(raw)
      max = TimekeepingLocationPolicy::MAX_ACCURACY_ALLOWANCE_METERS
      value = case raw
      when Integer then raw
      when String then raw.strip.match?(/\A\d{1,3}\z/) ? raw.strip.to_i : nil
      end
      return value if value&.between?(0, max)

      raise ValidationError.new("invalid_accuracy_allowance", "Enter a GPS accuracy allowance from 0 to #{max} meters.")
    end

    def normalize_choice!(raw, allowed, code:, message:)
      value = raw.is_a?(String) ? raw.strip : nil
      raise ValidationError.new(code, message) unless allowed.include?(value)

      value
    end

    def decimal_in_range!(raw, min, max, code:, message:)
      text = raw.is_a?(Numeric) ? raw.to_s : raw.to_s.strip
      raise ValidationError.new(code, message) unless text.match?(/\A-?\d{1,3}(\.\d{1,12})?\z/)

      value = BigDecimal(text).round(6)
      raise ValidationError.new(code, message) unless value.between?(min, max)

      value
    end

    def radius_meters!(raw)
      min = TimekeepingSite::MIN_GEOFENCE_RADIUS_METERS
      max = TimekeepingSite::MAX_GEOFENCE_RADIUS_METERS
      message = "Radius must be a whole number of meters from #{min} to #{max}."
      text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
      raise ValidationError.new("invalid_radius", message) unless text.match?(/\A\d{1,5}\z/)

      value = text.to_i
      raise ValidationError.new("invalid_radius", message) unless value.between?(min, max)

      value
    end

    def normalize_label!(raw)
      return nil if raw.nil?
      raise ValidationError.new("invalid_label", "Place name must be text.") unless raw.is_a?(String)

      text = raw.squish
      raise ValidationError.new("invalid_label", "Place name must be 255 characters or fewer.") if text.length > 255

      text.presence
    end

    def audit!(company, actor, record_type, record_id, action, before:, after:)
      AuditLog.record!(
        user: actor,
        organization_id: company.organization_id,
        company_id: company.id,
        action: action,
        record_type: record_type,
        record_id: record_id,
        metadata: { before: before, after: after }
      )
    end

    # Same canonical lock order as Timekeeping::Assignments: organization
    # (FOR SHARE, through OrganizationLock), company (FOR UPDATE, so phone
    # clock-ins holding it FOR SHARE read either the old or the new rules),
    # the open phone clock switch, then the actor revalidated by the caller.
    def with_operator_write_lock(company:, authorize:)
      raise ArgumentError, "authorize callable required" unless authorize

      result = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        ActiveRecord::Base.uncached do
          locked_organization = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          raise AuthorizationError unless locked_organization&.active?

          locked_company = Company.lock("FOR UPDATE").find_by(id: company.id)
          raise AuthorizationError unless locked_company &&
            locked_company.organization_id == locked_organization.id &&
            locked_company.active? &&
            locked_company.operating? &&
            !locked_company.practice_copy?

          locked_company.association(:organization).target = locked_organization
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do |_activation|
            locked_actor = authorize.call(locked_company)
            result = yield(locked_company, locked_actor)
          end
        end
      end
      result
    end
  end
end
