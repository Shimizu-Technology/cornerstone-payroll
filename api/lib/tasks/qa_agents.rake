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
end
