# frozen_string_literal: true

module QaAgents
  # One Clerk testing token for an agent's test run, only after the guard finds
  # every QA Agent login demo-only. Recorded in the activity log before it is
  # handed over, without the token. See docs/runbooks/QA_AGENT_ACCOUNTS.md.
  class TestingToken
    ACTION = "qa_agents#testing_token_created"
    LOCAL = "A local production copy makes no outside calls, so it can't ask Clerk for a testing token."

    Result = Data.define(:guard, :token, :expires_at, :error)

    def self.issue!(pattern, clerk: ClerkInvitationService.new)
      return Result.new(guard: nil, token: nil, expires_at: nil, error: LOCAL) if LocalDeployment.local?

      guard = Guard.call(pattern)
      return Result.new(guard: guard, token: nil, expires_at: nil, error: "The QA Agent check failed.") unless guard.ok?

      answer = clerk.create_testing_token
      return Result.new(guard: guard, token: nil, expires_at: nil, error: answer[:error]) unless answer[:success]

      record!(guard.users, answer[:expires_at])
      Result.new(guard: guard, token: answer[:token], expires_at: answer[:expires_at], error: nil)
    end

    def self.record!(users, expires_at)
      TenantScope.as_system(reason: "Record a Clerk testing token for QA Agent logins") do
        users.group_by(&:organization_id).each do |organization_id, group|
          AuditLog.record!(actor: AuditActor.operator("QA Agent test run"), organization_id: organization_id, company_id: nil,
            action: ACTION, record_type: "users", event_category: "security",
            metadata: { expires_at: expires_at.iso8601, user_ids: group.map(&:id) })
        end
      end
    end
    private_class_method :record!
  end
end
