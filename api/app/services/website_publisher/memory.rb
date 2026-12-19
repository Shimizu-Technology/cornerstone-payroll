# frozen_string_literal: true

require "digest"

module WebsitePublisher
  # In-process static host for development and test (#989). Behaves like a
  # CDN with atomic deploys: each site keeps every deploy's files, one live
  # deploy pointer, and its domain aliases. A hostname can belong to one site
  # only, and SSL turns active on the next status check unless a test says
  # otherwise. WebsitePublisher refuses it outside development and test.
  class Memory
    SiteState = Struct.new(:deploys, :live_deploy_id, :primary_host, :aliases, keyword_init: true)

    def self.shared
      @shared ||= new
    end

    attr_reader :calls

    def initialize
      @lock = Mutex.new
      @sites = {}
      @ssl = {}
      @calls = []
      @failures = {}
    end

    # Makes the next call of +operation+ raise +error+ (test helper).
    def fail_next!(operation, error)
      @lock.synchronize { @failures[operation] = error }
    end

    # Sets what domain_ssl_status reports for +hostname+ (test helper).
    def set_ssl_status!(hostname, status)
      @lock.synchronize { @ssl[hostname] = status }
    end

    def site(site_key)
      @lock.synchronize { @sites[site_key]&.dup }
    end

    def live_files(site_key)
      @lock.synchronize do
        state = @sites[site_key]
        state&.live_deploy_id && state.deploys.fetch(state.live_deploy_id)
      end
    end

    def deploy(site_key:, primary_host:, files:, on_created: nil)
      record!(:deploy, site_key)
      deploy = @lock.synchronize do
        state = (@sites[site_key] ||= SiteState.new(deploys: {}, aliases: []))
        state.primary_host = primary_host
        deploy_id = "mem-#{Digest::SHA256.hexdigest("#{site_key}:#{state.deploys.size}:#{files.keys.sort.join(',')}")[0, 24]}"
        state.deploys[deploy_id] = files.transform_values(&:dup).freeze
        state.live_deploy_id = deploy_id
        Deploy.new(deploy_id: deploy_id, deploy_url: "https://#{primary_host}")
      end
      on_created&.call(deploy.deploy_id)
      deploy
    end

    def restore(site_key:, deploy_id:)
      record!(:restore, site_key)
      @lock.synchronize do
        state = @sites[site_key]
        raise NotFound, "Deploy is no longer on the host" unless state&.deploys&.key?(deploy_id)

        state.live_deploy_id = deploy_id
        Deploy.new(deploy_id: deploy_id, deploy_url: "https://#{state.primary_host}")
      end
    end

    def unpublish(site_key:)
      record!(:unpublish, site_key)
      @lock.synchronize { @sites.delete(site_key) }
      true
    end

    def attach_domain(site_key:, primary_host:, hostname:)
      record!(:attach_domain, site_key)
      @lock.synchronize do
        owner = @sites.find { |key, state| key != site_key && state.aliases.include?(hostname) }
        raise DomainConflict, "Another site already serves this hostname" if owner

        state = (@sites[site_key] ||= SiteState.new(deploys: {}, aliases: [], primary_host: primary_host))
        state.aliases |= [ hostname ]
        @ssl[hostname] ||= :active
        @ssl[hostname]
      end
    end

    def domain_ssl_status(site_key:, hostname:)
      record!(:domain_ssl_status, site_key)
      @lock.synchronize do
        next :failed unless @sites[site_key]&.aliases&.include?(hostname)

        @ssl.fetch(hostname, :pending)
      end
    end

    def detach_domain(site_key:, hostname:)
      record!(:detach_domain, site_key)
      @lock.synchronize { @sites[site_key]&.aliases&.delete(hostname) }
      true
    end

    private

    def record!(operation, site_key)
      error = @lock.synchronize do
        @calls << [ operation, site_key ]
        @failures.delete(operation)
      end
      raise error if error
    end
  end
end
