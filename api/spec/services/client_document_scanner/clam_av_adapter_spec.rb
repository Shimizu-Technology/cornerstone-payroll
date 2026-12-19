# frozen_string_literal: true

require "rails_helper"

RSpec.describe ClientDocumentScanner::ClamAvAdapter do
  let(:valid_env) do
    {
      "UPLOAD_SCAN_CLAMAV_HOST" => "clamav-private.internal",
      "UPLOAD_SCAN_CLAMAV_PORT" => "3310",
      "UPLOAD_SCAN_CLAMAV_TIMEOUT" => "15"
    }
  end
  let(:bytes) { "%PDF-1.4\nsample tax file\n%%EOF\n".b }
  let(:checksum) { Digest::SHA256.hexdigest(bytes) }
  let(:document) do
    TaxReturnDocument.new(
      id: 42,
      organization_id: 7,
      tax_client_id: 11,
      tax_return_id: 19,
      filename: "sensitive-taxpayer-w2.pdf",
      content_type: "application/pdf",
      byte_size: bytes.bytesize,
      checksum_sha256: checksum,
      quarantine_key: "tax_quarantine/org/7/tax_returns/19/tok/sensitive-taxpayer-w2.pdf",
      scan_status: "pending"
    )
  end
  let(:storage) do
    double("QuarantineReader").tap do |reader|
      allow(reader).to receive(:download).with(document.quarantine_key).and_return(bytes)
    end
  end

  def fake_socket(reply)
    Class.new do
      attr_reader :written, :closed

      def initialize(reply)
        @written = +"".b
        @reply = reply.b
        @closed = false
      end

      def write(data)
        @written << data.b
        data.bytesize
      end

      def flush; end

      def read(limit = nil)
        limit ? @reply.byteslice(0, limit) : @reply
      end

      def close
        @closed = true
      end
    end.new(reply)
  end

  describe ".configuration_failure" do
    it "accepts valid host, port, and timeout and refuses missing or invalid values" do
      expect(described_class.configuration_failure(env: valid_env)).to be_nil
      expect(described_class.configuration_failure(env: {})).to include("UPLOAD_SCAN_CLAMAV_HOST")
      expect(described_class.configuration_failure(env: valid_env.merge("UPLOAD_SCAN_CLAMAV_PORT" => "99999")))
        .to include("UPLOAD_SCAN_CLAMAV_PORT")
      expect(described_class.configuration_failure(env: valid_env.merge("UPLOAD_SCAN_CLAMAV_TIMEOUT" => "0")))
        .to include("UPLOAD_SCAN_CLAMAV_TIMEOUT")
      expect(described_class.configuration_failure(env: valid_env.merge("DEPLOYMENT_ENV" => "staging"))).to include("staging")
      expect(described_class.configuration_failure(env: valid_env.merge("DEPLOYMENT_ENV" => "local"))).to include("local")
    end
  end

  describe "#scan" do
    it "streams zINSTREAM frames and maps stream: OK to clean" do
      socket = fake_socket("stream: OK\0")
      adapter = described_class.new(env: valid_env, socket_factory: ->(host, port, _timeout) {
        expect(host).to eq("clamav-private.internal")
        expect(port).to eq(3310)
        socket
      })

      expect(adapter.scan(document: document, storage: storage)).to eq("clean")
      expect(socket.closed).to be(true)
      expected_wire = "zINSTREAM\0".b + [ bytes.bytesize ].pack("N") + bytes + [ 0 ].pack("N")
      expect(socket.written).to eq(expected_wire)
    end

    it "maps stream: ... FOUND to infected" do
      socket = fake_socket("stream: Win.Test.EICAR_HDB-1 FOUND\0")
      adapter = described_class.new(env: valid_env, socket_factory: ->(*) { socket })

      expect(adapter.scan(document: document, storage: storage)).to eq("infected")
    end

    it "maps ERROR, size-limit, empty, or unexpected replies to error (never clean)" do
      [
        "stream: INSTREAM size limit exceeded. ERROR\0",
        "stream: ERROR\0",
        "unexpected ok\0",
        ""
      ].each do |reply|
        socket = fake_socket(reply)
        adapter = described_class.new(env: valid_env, socket_factory: ->(*) { socket })
        expect(adapter.scan(document: document, storage: storage)).to eq("error")
      end
    end

    it "wraps socket connection failures in TransientError with a scrubbed message" do
      adapter = described_class.new(env: valid_env, socket_factory: ->(*) { raise Errno::ECONNREFUSED, "connect refused" })

      expect { adapter.scan(document: document, storage: storage) }
        .to raise_error(ClientDocumentScanner::TransientError) do |error|
          expect(error.message).to include("ECONNREFUSED")
          expect(error.message).not_to include("sensitive-taxpayer-w2.pdf", "clamav-private.internal")
        end
    end
  end
end
