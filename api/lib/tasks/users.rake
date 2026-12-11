# frozen_string_literal: true

require_relative "../rls_task"

namespace :users do
  desc "Grant or remove a Super Admin's View-As permission (EMAIL=..., ALLOWED=true|false, optional OPERATOR=name). Prints before and after, audits a change, and ALLOWED=false ends open support views. Safe to rerun."
  RlsTask.system set_view_as_allowed: :environment do
    email = ENV["EMAIL"].to_s.strip
    abort "FAIL  users:set_view_as_allowed EMAIL=... is required" if email.empty?
    abort "FAIL  users:set_view_as_allowed ALLOWED must be true or false" unless %w[true false].include?(ENV["ALLOWED"])
    allowed = ENV["ALLOWED"] == "true"
    operator = ENV["OPERATOR"].to_s.strip.presence
    actor = operator ? AuditActor.operator(operator) : AuditActor.system_job("users:set_view_as_allowed")

    # Email uniqueness is case-sensitive, so two logins can differ only by case.
    matches = User.where("LOWER(email) = ?", email.downcase).order(:id).limit(2).to_a
    abort "FAIL  users:set_view_as_allowed no user with that email" if matches.empty?
    if matches.many?
      ids = User.where("LOWER(email) = ?", email.downcase).order(:id).pluck(:id)
      abort "FAIL  users:set_view_as_allowed more than one user matches that email (user ids #{ids.join(',')}); fix the duplicate first"
    end

    user = matches.first
    before = nil
    ended_grant_ids = []
    changed = false
    user.with_lock do
      abort "FAIL  users:set_view_as_allowed user=#{user.id} role=#{user.role} is not super_admin" unless user.super_admin?
      abort "FAIL  users:set_view_as_allowed user=#{user.id} is inactive; only ALLOWED=false is accepted" if allowed && !user.active?

      before = user.view_as_allowed
      now = Time.current
      # Revoking also ends any support view still open, even when the flag
      # was already off, so a rerun finishes an interrupted revocation.
      unless allowed
        ViewAsGrant.where(staff_user_id: user.id, ended_at: nil).where("expires_at > ?", now).order(:id).each do |grant|
          grant.update!(ended_at: now)
          grant.record_access!("view_as#ended", nil)
          ended_grant_ids << grant.id
        end
      end

      changed = before != allowed
      user.update!(view_as_allowed: allowed) if changed
      if changed || ended_grant_ids.any?
        AuditLog.record!(
          actor: actor,
          organization_id: user.organization_id,
          company_id: nil,
          action: "users#set_view_as_allowed",
          record_type: "users",
          record_id: user.id,
          subject_name: user.name,
          metadata: { "view_as_allowed" => { "before" => before, "after" => allowed }, "ended_view_as_grant_ids" => ended_grant_ids },
          event_category: "security"
        )
      end
    end

    note = changed ? "" : " (no change)"
    note += " ended_support_views=#{ended_grant_ids.size}" if ended_grant_ids.any?
    puts "OK    users:set_view_as_allowed user=#{user.id} before=#{before} after=#{user.reload.view_as_allowed}#{note}"
  end
end
