# frozen_string_literal: true

# Loaded with RUBYOPT=-r into each seed child process only (never the app):
# as soon as the Dotenv module is defined (config/application.rb requires it),
# Dotenv.load and Dotenv.overload load nothing, so a developer's api/.env
# can't reach the child. SeedCompatIsolation.verify! refuses to run unless
# this took effect.
module SeedCompatBootShim
  NO_DOTENV = Module.new do
    def load(*) = {}
    def overload(*) = {}
  end

  def self.applied? = defined?(::Dotenv) && ::Dotenv.singleton_class.include?(NO_DOTENV)

  WATCH = TracePoint.new(:end) do |trace|
    next unless trace.self.is_a?(Module) && trace.self.name == "Dotenv"

    trace.self.singleton_class.prepend(NO_DOTENV)
    trace.disable
  end
  WATCH.enable
end
