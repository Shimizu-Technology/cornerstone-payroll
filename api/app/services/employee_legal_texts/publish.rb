# frozen_string_literal: true

require "digest"

module EmployeeLegalTexts
  # Publishes a draft EmployeeLegalText with a Guam effective date, then writes
  # the row the acceptance flows already read:
  #
  # - pay_statements and w2gu: a DeliveryDisclosure with the same wording, so a
  #   consent given on the earlier wording no longer matches and the employee
  #   app asks again (DeliveryConsents::StatusPresenter).
  # - terms and privacy: an EmployeeTermsVersion that pairs this document with
  #   the other one in effect on the same date (an earlier published version,
  #   else the current static page). Sign-up, claim and reactivation check it,
  #   and signed-in employees are asked to accept it (EmployeeTermsAcceptance).
  #
  # Effective dates only move forward within a group (Terms and Privacy share
  # one, since one EmployeeTermsVersion names both), so a later publish can
  # never slip in front of a version that is already scheduled.
  class Publish
    class Error < StandardError; end

    TIME_ZONE = PayrollBusinessClock::TIME_ZONE
    LOCK_KEY = "employee_legal_texts_publish"
    # The Netlify aliases for the static pages (web/deploy/employee/_redirects).
    STATIC_PATHS = { "terms" => "/terms", "privacy" => "/privacy" }.freeze
    # The version names this service gives EmployeeTermsVersion rows, so the
    # static pages' own rows (from employee_terms:publish) can be told apart.
    BRIDGE_VERSION = /\A\d{4}-\d{2}-\d{2}\.terms-(?:v\d+|static)\.privacy-(?:v\d+|static)\z/

    # The latest row recorded for the static pages, never one written here: a
    # static document's URL and review status come from it, not from a row
    # that paired it with a published version.
    def self.static_terms_version(at: Time.current)
      EmployeeTermsVersion.in_effect(at).latest_first.detect { |row| !row.version.match?(BRIDGE_VERSION) }
    end

    def self.call(...)
      new(...).call
    end

    def initialize(text:, effective_on:, review_status:, review_notes:, actor:, now: Time.current)
      @text = text
      @effective_on = effective_on
      @review_status = review_status.to_s
      @review_notes = review_notes
      @actor = actor
      @now = now
    end

    def call
      EmployeeLegalText.transaction do
        EmployeeLegalText.connection.execute("SELECT pg_advisory_xact_lock(hashtext(#{EmployeeLegalText.connection.quote(LOCK_KEY)}))")
        @text.lock!
        raise Error, "This version is already published. Start a new draft to change it." unless @text.draft?
        raise Error, "Choose whether the review is complete." unless EmployeeLegalText::REVIEW_STATUSES.include?(@review_status)

        effective_at = resolve_effective_at
        @text.update!(status: "published", version_number: EmployeeLegalText.next_version_number(@text.kind),
          effective_at: effective_at, published_at: @now, published_by: @actor, updated_by: @actor,
          review_status: @review_status, review_notes: @review_notes)
        record = write_acceptance_record!
        audit!(record)
        @text
      end
    end

    private

    def resolve_effective_at
      today = @now.in_time_zone(TIME_ZONE).to_date
      date = @effective_on.is_a?(Date) ? @effective_on : Date.iso8601(@effective_on.to_s)
      raise Error, "The effective date can't be in the past." if date < today

      at = date == today ? @now : date.in_time_zone(TIME_ZONE).beginning_of_day
      latest = latest_effective_in_group
      if latest && at < latest
        raise Error, "The effective date must be on or after #{latest.in_time_zone(TIME_ZONE).to_date.iso8601}, " \
          "when the latest published version takes effect."
      end
      at
    rescue Date::Error
      raise Error, "Enter the effective date as YYYY-MM-DD."
    end

    def terms_group?
      EmployeeLegalText::TERMS_KINDS.include?(@text.kind)
    end

    def latest_effective_in_group
      kinds = terms_group? ? EmployeeLegalText::TERMS_KINDS : [ @text.kind ]
      own = EmployeeLegalText.published.where(kind: kinds).where.not(id: @text.id).maximum(:effective_at)
      bridged = terms_group? ? EmployeeTermsVersion.maximum(:published_at) : DeliveryDisclosure.for_kind(@text.kind).maximum(:published_at)
      [ own, bridged ].compact.max
    end

    def write_acceptance_record!
      return write_terms_version! if terms_group?

      DeliveryDisclosure.create!(kind: @text.kind, version: "#{effective_date}-#{@text.label}", title: @text.title,
        text: @text.body, status: @text.approved? ? "approved" : "draft", published_at: @text.effective_at)
    end

    # One EmployeeTermsVersion names both documents. The other one is the
    # published version in effect on this date, else the static page.
    def write_terms_version!
      other_kind = (EmployeeLegalText::TERMS_KINDS - [ @text.kind ]).first
      other = EmployeeLegalText.current_for(other_kind, at: @text.effective_at)
      static = self.class.static_terms_version(at: @text.effective_at) unless other
      documents = { @text.kind => @text, other_kind => other }
      urls = documents.to_h do |kind, document|
        [ kind, document&.public_path || static&.public_send(:"#{kind}_url") || STATIC_PATHS.fetch(kind) ]
      end
      labels = documents.transform_values { |document| document&.label || "static" }
      # Approved only when both documents are: the paired published version's
      # own review, or the static page's recorded status.
      approved = @text.approved? && (other ? other.approved? : static&.approved? == true)
      EmployeeTermsVersion.create!(
        version: "#{effective_date}.terms-#{labels['terms']}.privacy-#{labels['privacy']}",
        status: approved ? "approved" : "draft", terms_url: urls["terms"], privacy_url: urls["privacy"],
        text_digest: Digest::SHA256.hexdigest(EmployeeLegalText::TERMS_KINDS.map { |kind| documents[kind]&.body || urls[kind] }.join("\n\0\n")),
        published_at: @text.effective_at
      )
    end

    def effective_date
      @text.effective_at.in_time_zone(TIME_ZONE).to_date.iso8601
    end

    def audit!(record)
      AuditLog.record!(user: @actor, organization_id: @actor&.organization_id, company_id: nil,
        action: "employee_legal_texts#publish", record_type: "EmployeeLegalText", record_id: @text.id,
        subject_name: "#{@text.title} #{@text.label}",
        metadata: { kind: @text.kind, version_number: @text.version_number, digest: @text.digest,
          effective_at: @text.effective_at.iso8601, review_status: @text.review_status,
          review_notes: @text.review_notes, acceptance_record_type: record.class.name,
          acceptance_record_id: record.id, acceptance_version: record.version }.compact)
    end
  end
end
