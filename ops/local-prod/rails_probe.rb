# frozen_string_literal: true

# Asks Rails, under exactly the environment a local-prod command is about to
# get, what that command's process would connect to, without connecting:
# every database configuration this Rails environment resolves (primary,
# cache, queue, cable) with its database, host, port and user, and the RLS
# guard mode. validated_env.py runs this before every launch and refuses on
# any difference from the process profile. Prints one LOCAL_PROD_PROBE line.
#
# It loads config/application.rb (Bundler, the frameworks, the app's
# settings) and resolves Rails.application.config.database_configuration
# the way the active_record.initialize_database initializer does, but runs
# no initializer: the RLS initializer connects at boot to verify the runtime
# role, which is exactly what must not happen before the target is known.
#
#   cd api && bundle exec ruby ../ops/local-prod/rails_probe.rb

# validated_env.py names itself in LOCAL_PROD_PROBE_PARENT. If that process
# dies (even by SIGKILL), this one is reparented: exit at once, before loading
# anything more. macOS has no parent-death signal, so a thread polls. With
# LOCAL_PROD_PROBE_READY (tests only: validated_env.py refuses it in an env file
# and never sets it), the
# thread writes that file once it is polling, so a test can wait for it
# instead of guessing how long Bundler takes to get here.
if (launcher = ENV["LOCAL_PROD_PROBE_PARENT"].to_s).match?(/\A[1-9][0-9]*\z/)
  launcher = Integer(launcher)
  exit!(1) unless Process.ppid == launcher
  ready = ENV["LOCAL_PROD_PROBE_READY"].to_s
  Thread.new do
    loop do
      exit!(1) unless Process.ppid == launcher
      unless ready.empty?
        File.write(ready, "#{Process.pid}\n")
        ready = ""
      end
      sleep 0.25
    end
  end
end

require "json"
require File.expand_path("config/application", Dir.pwd)
require "active_record/database_configurations"

configurations = ActiveRecord::DatabaseConfigurations.new(Rails.application.config.database_configuration)
connections = configurations.configs_for(env_name: Rails.env).map do |config|
  hash = config.configuration_hash
  { "name" => config.name, "database" => hash[:database].to_s, "host" => hash[:host].to_s,
    "port" => hash[:port].to_i, "username" => hash[:username].to_s }
end

puts "LOCAL_PROD_PROBE " + JSON.generate(
  "rails_env" => Rails.env.to_s,
  "deployment_env" => ENV["DEPLOYMENT_ENV"].to_s,
  "guard_mode" => RlsConfiguration.mode,
  "runtime_url_selected" => !RlsConfiguration.runtime_url.nil?,
  "connections" => connections.sort_by { |connection| connection["name"] }
)
