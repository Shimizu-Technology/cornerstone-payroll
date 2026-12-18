# frozen_string_literal: true

require "rails_helper"

RSpec.describe GeneralTransmittalArtifactService do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:transmittal) { create(:general_transmittal, :with_item, company: company) }
  let(:storage) { instance_double(R2StorageService) }

  before do
    allow(storage).to receive(:upload).and_return("local-r2://stored")
    allow(storage).to receive(:delete)
  end

  it "preserves sequential immutable PDF versions with a complete snapshot" do
    first = described_class.new(transmittal: transmittal, actor: actor, storage: storage).generate!
    transmittal.update!(status: "draft", generated_at: nil, title: "Revised title")
    second = described_class.new(transmittal: transmittal, actor: actor, storage: storage).generate!

    expect([ first.artifact.version_number, second.artifact.version_number ]).to eq([ 1, 2 ])
    expect(first.artifact.sha256).to eq(Digest::SHA256.hexdigest(first.pdf_bytes))
    expect(second.artifact.snapshot).to include("title" => "Revised title")
    expect { first.artifact.update!(filename: "changed.pdf") }.to raise_error(ActiveRecord::ReadOnlyRecord)
  end

  it "verifies stored bytes before returning a generated version" do
    result = described_class.new(transmittal: transmittal, actor: actor, storage: storage).generate!
    allow(storage).to receive(:download_with_limit).and_return(result.pdf_bytes)

    bytes = described_class.new(transmittal: transmittal, actor: actor, storage: storage).download!(result.artifact)

    expect(bytes).to eq(result.pdf_bytes)
  end
  # P2-5: the packet and its items are read again under the lock past the
  # query cache. The copy of the items read before the lock (to find the
  # packet's pay periods) used to stand in for that read, so a check taken
  # off the packet meanwhile was still printed.
  it "leaves out a check taken off the packet by another connection while it waited for the lock" do
    kept = create(:non_employee_check, :standalone, company: company, payable_to: "Kept Vendor", check_number: "7100")
    removed = create(:non_employee_check, :standalone, company: company, payable_to: "Removed Vendor", check_number: "7101")
    packet = create(:general_transmittal, company: company).tap do |record|
      record.items << GeneralTransmittalItem.from_non_employee_check(kept, position: 0)
      record.items << GeneralTransmittalItem.from_non_employee_check(removed, position: 1)
    end
    removed_item = packet.items.find_by!(source_id: removed.id)
    taken_off = false
    allow(CheckWriteLock).to receive(:lock!).and_wrap_original do |original, **kwargs|
      original.call(**kwargs).tap do
        next if taken_off

        taken_off = true
        # As another connection would: committed without clearing this
        # connection's query cache.
        ActiveRecord::Base.uncached(dirties: false) { GeneralTransmittalItem.where(id: removed_item.id).update_all(included: false) }
      end
    end

    # As in a request: inside the client's tenant scope, with the query
    # cache on.
    result = TenantScope.with_company(company.id) do
      ActiveRecord::Base.cache do
        described_class.new(transmittal: GeneralTransmittal.find(packet.id), actor: actor, storage: storage).generate!
      end
    end

    expect(taken_off).to be(true)
    expect(result.artifact.snapshot.fetch("items").map { |item| item.fetch("id") }).to eq([ packet.items.find_by!(source_id: kept.id).id ])
  end
end
