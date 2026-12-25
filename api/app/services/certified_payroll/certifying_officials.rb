# frozen_string_literal: true

module CertifiedPayroll
  # Designating and revoking a company's certifying officials
  # (docs/certified-payroll/BUILD_PLAN.md CP-1.7, SPEC.md §2 item 2). Writes
  # take the Setup lock chain, re-check the switch and entitlement, and are
  # audit-logged without the official's phone or email.
  #
  # A designee must be an active login of the company's organization who can
  # run payroll for the company (payroll_operations, the access the reports
  # page needs) and has two-step sign-in set up. The person designating
  # themselves proves it with their own session; anyone else is looked up in
  # Clerk, and an answer Clerk can't give refuses the designation.
  module CertifyingOfficials
    AUDIT_PREFIX = "certified_payroll_certifying_official"

    module_function

    def designate!(company:, actor:, attrs:, session_claims:, revalidate: nil, clerk: ClerkInvitationService.new)
      attrs = Setup.normalize(attrs)
      user = company_user!(company, attrs[:user_id])
      require_mfa_enrolled!(user, actor, session_claims, clerk)
      Setup.with_open_switch!(company, revalidate: revalidate) do |locked, switch|
        user = company_user!(locked, user.id)
        if CertifiedPayrollCertifyingOfficial.active.exists?(company_id: locked.id, user_id: user.id)
          raise Setup::Conflict, "#{user.name} is already a certifying official. Revoke the designation first to change it."
        end

        official = CertifiedPayrollCertifyingOfficial.new(
          company: locked, user: user, title: attrs[:title].to_s.squish, phone: attrs[:phone].to_s.squish,
          email: attrs[:email].to_s.strip.downcase, designated_at: Time.current, designated_by: actor
        )
        Setup.persist!(official)
        audit!(locked, actor, switch, "designate", official)
        official
      end
    end

    def revoke!(official:, actor:, revalidate: nil)
      Setup.with_open_switch!(official.company, revalidate: revalidate) do |locked, switch|
        official = CertifiedPayrollCertifyingOfficial.where(company_id: locked.id).lock.find(official.id)
        raise Setup::Conflict, "This designation was already revoked." unless official.active?

        official.assign_attributes(revoked_at: Time.current, revoked_by: actor)
        Setup.persist!(official)
        audit!(locked, actor, switch, "revoke", official)
        official
      end
    end

    # The active designation that lets this user sign for the company, or nil.
    def active_for(company, user)
      return unless user

      CertifiedPayrollCertifyingOfficial.active.find_by(company_id: company.id, user_id: user.id)
    end

    # Whether the user can still act as an official: an active login with payroll access to the company.
    def eligible?(company, user)
      # The role check first (no query), and payroll_access_allowed? without its closed-practice deactivation: checking
      # eligibility never writes.
      user.present? && user.active? && user.organization_id == company.organization_id &&
        StaffRolePolicy.allowed?(user, :payroll_operations, company: company) &&
        user.payroll_access_allowed?(deactivate_closed_practice: false) && user.can_access_company?(company.id)
    end

    def company_user!(company, user_id)
      id = Integer(user_id.to_s, exception: false)
      user = id && User.find_by(id: id, organization_id: company.organization_id)
      return user if user && eligible?(company, user)

      raise Setup::Invalid.new("Choose a person who can run payroll for this company.",
        details: { user_id: [ "must be an active person who can run payroll for this company" ] })
    end

    def require_mfa_enrolled!(user, actor, session_claims, clerk)
      enrolled = if user.id == actor.id
        MfaPolicy.second_factor_enrolled?(session_claims)
      else
        lookup = user.clerk_id.present? ? clerk.lookup_user(user.clerk_id) : { missing: true }
        if lookup.nil?
          raise Setup::Conflict, "We couldn't check #{user.name}'s two-step sign-in just now. Try again in a minute."
        end

        lookup[:user].is_a?(Hash) && lookup[:user]["two_factor_enabled"] == true
      end
      return if enrolled

      raise Setup::Invalid.new("#{user.name} needs two-step sign-in set up before they can be a certifying official.",
        details: { user_id: [ "must have two-step sign-in set up" ] })
    end

    def audit!(company, actor, switch, action, official)
      Setup.audit_record!(company, actor, switch, "#{AUDIT_PREFIX}##{action}", official,
        { official_user_id: official.user_id, title: official.title, revoked: !official.active? },
        subject: official.user.name)
    end
  end
end
