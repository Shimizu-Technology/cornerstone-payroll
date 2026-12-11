# frozen_string_literal: true

require_relative "../rls_task"

namespace :users do
  desc "Grant or remove a Super Admin's View-As permission (EMAIL=..., ALLOWED=true|false). Prints before and after, audits a change. Safe to rerun."
  RlsTask.system set_view_as_allowed: :environment do
    email = ENV["EMAIL"].to_s.strip
    abort "FAIL  users:set_view_as_allowed EMAIL=... is required" if email.empty?
    abort "FAIL  users:set_view_as_allowed ALLOWED must be true or false" unless %w[true false].include?(ENV["ALLOWED"])
    allowed = ENV["ALLOWED"] == "true"

    user = User.find_by("LOWER(email) = ?", email.downcase)
    abort "FAIL  users:set_view_as_allowed no user with that email" unless user
    abort "FAIL  users:set_view_as_allowed user=#{user.id} role=#{user.role} is not super_admin" unless user.super_admin?

    before = user.view_as_allowed
    if before == allowed
      puts "OK    users:set_view_as_allowed user=#{user.id} before=#{before} after=#{allowed} (no change)"
      next
    end

    User.transaction do
      user.update!(view_as_allowed: allowed)
      AuditLog.record!(
        actor: AuditActor.system_job("users:set_view_as_allowed"),
        organization_id: user.organization_id,
        company_id: user.company_id,
        action: "users#set_view_as_allowed",
        record_type: "User",
        record_id: user.id,
        subject_name: user.name,
        metadata: { "view_as_allowed" => { "before" => before, "after" => allowed } },
        event_category: "security"
      )
    end
    puts "OK    users:set_view_as_allowed user=#{user.id} before=#{before} after=#{user.reload.view_as_allowed}"
  end
end
