# frozen_string_literal: true

namespace :qa_agents do
  desc "Read-only check that every QA Agent login (email LIKE pattern, which must contain +qa-) reaches only demo companies. " \
       "Pass the pattern as qa_agents:verify[pattern] or PATTERN=...; prints ids and roles, never emails. Exits non-zero on failure."
  task :verify, [ :pattern ] => :environment do |_task, args|
    result = QaAgents::Guard.call(args[:pattern].presence || ENV["PATTERN"])
    result.lines.each { |line| puts line }
    if result.ok?
      puts "QA_AGENTS_OK=yes"
    else
      puts "QA_AGENTS_OK=no"
      result.reasons.each { |reason| puts "FAIL  #{reason}" }
      exit 1
    end
  end

  desc "One Clerk testing token for a test run as QA Agent or practice logins. Checks the logins first (qa_agents:verify) and " \
       "refuses unless they pass. Only the token goes to stdout, so pipe it into a private file; the rest goes to stderr. " \
       "See docs/runbooks/QA_AGENT_ACCOUNTS.md."
  task :testing_token, [ :pattern ] => :environment do |_task, args|
    result = QaAgents::TestingToken.issue!(args[:pattern].presence || ENV["PATTERN"])
    result.guard&.reasons&.each { |reason| warn "FAIL  #{reason}" }
    abort result.error if result.error

    warn "expires_at=#{result.expires_at.iso8601}"
    $stdout.puts result.token
  end
end
