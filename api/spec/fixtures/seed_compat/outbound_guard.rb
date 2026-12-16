# frozen_string_literal: true

# Loaded with RUBYOPT=-r before Rails boots in each seed-compatibility child.
# Any Ruby-level connection or name lookup for a host other than loopback (the
# disposable database) is written to SEED_COMPAT_OUTBOUND_LOG and refused; the
# spec asserts the log stays empty.
require "socket"

module SeedCompatOutboundGuard
  LOOPBACK = %w[localhost 127.0.0.1 ::1 [::1]].freeze

  def self.check!(what, host)
    return if host.nil? || LOOPBACK.include?(host.to_s.downcase) || host.to_s.start_with?("/")

    File.open(ENV.fetch("SEED_COMPAT_OUTBOUND_LOG"), "a") { |file| file.puts("#{what} #{host}") }
    raise IOError, "seed compatibility: outbound #{what} #{host} refused"
  end

  def self.check_address!(what, address)
    address = Addrinfo.new(address) if address.is_a?(String)
    return if address.is_a?(Addrinfo) && (address.ipv4_loopback? || address.ipv6_loopback? || address.unix?)

    check!(what, address.respond_to?(:inspect_sockaddr) ? address.inspect_sockaddr : address.to_s)
  end

  module OpenSocket
    def new(host = nil, *, **)
      SeedCompatOutboundGuard.check!("#{name}.new", host)
      super
    end

    def open(host = nil, *, **)
      SeedCompatOutboundGuard.check!("#{name}.open", host)
      super
    end
  end

  module SocketClass
    def tcp(host, *, **)
      SeedCompatOutboundGuard.check!("Socket.tcp", host)
      super
    end

    def getaddrinfo(host, *, **)
      SeedCompatOutboundGuard.check!("Socket.getaddrinfo", host)
      super
    end
  end

  module SocketInstance
    def connect(address, *)
      SeedCompatOutboundGuard.check_address!("Socket#connect", address)
      super
    end

    def connect_nonblock(address, *, **)
      SeedCompatOutboundGuard.check_address!("Socket#connect_nonblock", address)
      super
    end
  end

  module AddrinfoClass
    def getaddrinfo(host, *, **)
      SeedCompatOutboundGuard.check!("Addrinfo.getaddrinfo", host)
      super
    end

    def tcp(host, *)
      SeedCompatOutboundGuard.check!("Addrinfo.tcp", host)
      super
    end
  end

  module UdpConnect
    def connect(host, *)
      SeedCompatOutboundGuard.check!("UDPSocket#connect", host)
      super
    end
  end
end

TCPSocket.singleton_class.prepend(SeedCompatOutboundGuard::OpenSocket)
UDPSocket.prepend(SeedCompatOutboundGuard::UdpConnect)
Socket.singleton_class.prepend(SeedCompatOutboundGuard::SocketClass)
Socket.prepend(SeedCompatOutboundGuard::SocketInstance)
Addrinfo.singleton_class.prepend(SeedCompatOutboundGuard::AddrinfoClass)
