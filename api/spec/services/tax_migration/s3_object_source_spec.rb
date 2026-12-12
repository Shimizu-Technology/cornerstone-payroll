# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxMigration::S3ObjectSource do
  let(:client) { Aws::S3::Client.new(stub_responses: true, region: "us-west-2", credentials: Aws::Credentials.new("a", "b")) }
  let(:source) { described_class.new(bucket: "legacy-documents-fixture", client: client) }

  it "only ever sends GET and HEAD to the legacy bucket" do
    client.stub_responses(:head_object, [ { content_length: 5 }, "NotFound" ])
    client.stub_responses(:get_object, { body: "bytes" })

    expect(source.byte_size("uploads/1/a.pdf")).to eq(5)
    expect(source.byte_size("uploads/1/missing.pdf")).to be_nil
    chunks = []
    source.each_chunk("uploads/1/a.pdf") { |chunk| chunks << chunk }
    expect(chunks.join).to eq("bytes")
    expect(client.api_requests.map { |request| request[:operation_name] }.uniq).to contain_exactly(:head_object, :get_object)
    expect(described_class.instance_methods(false)).to contain_exactly(:byte_size, :each_chunk, :inspect)
    expect(source.inspect).not_to include("legacy-documents-fixture")
  end

  it "reports a failed read without the bucket's response" do
    client.stub_responses(:get_object, "AccessDenied")

    client.stub_responses(:head_object, "Forbidden")

    expect { source.each_chunk("uploads/1/a.pdf") { nil } }
      .to raise_error(TaxMigration::SourceError, /GET failed: Aws::S3::Errors::AccessDenied/) { |error| expect(error.cause).to be_nil }
    expect { source.byte_size("uploads/1/a.pdf") }
      .to raise_error(TaxMigration::SourceError, /HEAD failed/) { |error| expect(error.cause).to be_nil }
  end
end
