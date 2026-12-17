# frozen_string_literal: true

module EmployeeLinks
  # Counts phone sign-in tries (EmployeeLinks::PhoneSignIn). Clerk neither
  # counts nor limits the password checks Payroll's server asks for, so these
  # are the limits, each for one clock hour:
  # - one number from one network: 10
  # - one network, any number: 100
  # - one number, any network: 50
  # - everyone: 2,000
  #
  # Each is counted only once the ones before it passed, so one network can
  # spend at most 10 of a number's 50, and using up someone's number takes
  # five networks, not ten guesses.
  #
  # A device that has finished a sign-in with this number before, text code
  # included (EmployeeLinks::PhoneSignInDevice), has its own 10 and none of the
  # shared limits. Nobody else's guesses can stop an employee on the phone they
  # normally use. All of a number's known devices together get 50.
  #
  # A right password doesn't start a count over: each one can send a text, and
  # it may not be the owner who knows it.
  #
  # Every number is counted the same way, whether or not it has a login, so
  # being stopped says nothing about it. Tries are counted before the password
  # check, so simultaneous guesses can't slip past, in the cache every process
  # shares. If that can't count, the try is refused.
  class PhoneSignInAttempts
    WINDOW = 1.hour
    DEVICE_LIMIT = 10
    KNOWN_DEVICES_LIMIT = 50
    NUMBER_AND_NETWORK_LIMIT = 10
    NETWORK_LIMIT = 100
    NUMBER_LIMIT = 50
    GLOBAL_LIMIT = 2_000

    # ip: the caller's address. device: a PhoneSignInDevice ID already checked
    # against this number, or nil.
    def initialize(phone, ip:, device: nil, cache: Rails.cache, now: Time.current)
      @cache = cache
      @now = now
      network = self.class.network(ip)
      @limits = if device
        [ [ "device", "#{phone}|#{device}", DEVICE_LIMIT ], [ "known_devices", phone, KNOWN_DEVICES_LIMIT ] ]
      else
        [ [ "number_and_network", "#{phone}|#{network}", NUMBER_AND_NETWORK_LIMIT ], [ "network", network, NETWORK_LIMIT ],
          [ "number", phone, NUMBER_LIMIT ], [ "everyone", "", GLOBAL_LIMIT ] ]
      end
    end

    # One customer's IPv6 addresses share a /56, the usual size a provider
    # gives one, so they count as one network.
    def self.network(ip)
      address = IPAddr.new(ip.to_s)
      address = address.native
      address.ipv6? ? address.mask(56).to_s : address.to_s
    rescue IPAddr::Error
      ip.to_s
    end

    # :ok, :limited, or :unavailable.
    def take
      return :unavailable unless shared_store?

      @limits.each do |name, value, limit|
        count = increment(key(name, value))
        return :unavailable unless count.is_a?(Integer)
        next if count <= limit

        Rails.logger.error("[PhoneSignIn] Everyone's sign-in limit is reached") if name == "everyone" && count == limit + 1
        return :limited
      end
      :ok
    rescue StandardError => e
      Rails.logger.error("[PhoneSignIn] Couldn't count a sign-in try: #{e.class}")
      :unavailable
    end

    def retry_after
      WINDOW.to_i - (@now.to_i % WINDOW.to_i)
    end

    private

    # Solid Cache reads a count and writes it back under a row lock, but a new
    # hour's count has no row to lock yet, so tries made at the same moment
    # could all read "none". A lock on the key itself covers that too.
    def increment(key)
      add = -> { @cache.increment(key, 1, expires_in: WINDOW + 1.minute) }
      return add.call unless @cache.is_a?(SolidCache::Store)

      # with_connection gives the connection back before Clerk is called.
      SolidCache::Entry.with_connection do |connection|
        connection.transaction do
          connection.execute("SELECT pg_advisory_xact_lock(#{Digest::SHA256.digest(key).unpack1("q>")})")
          add.call
        end
      end
    end

    # A per-process store would give each server process its own count.
    def shared_store?
      !(Rails.env.production? && (@cache.is_a?(ActiveSupport::Cache::MemoryStore) || @cache.is_a?(ActiveSupport::Cache::NullStore)))
    end

    def key(name, value)
      digest = OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, "phone_sign_in:#{name}:#{value}")
      "phone_sign_in_attempts:#{digest}:#{@now.to_i / WINDOW.to_i}"
    end
  end
end
