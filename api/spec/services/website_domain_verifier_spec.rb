# frozen_string_literal: true

require "rails_helper"

# p3.08 (#989): the DNS ownership check fails closed. A lookup error or
# timeout never passes as "no CNAME", and CNAME targets are compared after
# normalizing case and the trailing dot.
RSpec.describe WebsiteDomainVerifier do
  let(:target) do
    { hostname: "www.harbor-tax.example.test", token: "site-verify-0123456789abcdef", txt_name: "_site-verify.www.harbor-tax.example.test",
      platform_host: "harbor-tax.sites.sites-platform.example.test", site_key: "harbor-tax" }
  end

  def resolver(txt: [], cname: nil, txt_error: false, cname_error: false)
    double = instance_double(WebsiteDomainVerifier::Resolver)
    failure = WebsiteDomainVerifier::Resolver::LookupFailed.new("Resolv::ResolvTimeout")
    txt_error ? allow(double).to(receive(:txt_records).and_raise(failure)) : allow(double).to(receive(:txt_records).and_return(txt))
    cname_error ? allow(double).to(receive(:cname_target).and_raise(failure)) : allow(double).to(receive(:cname_target).and_return(cname))
    double
  end

  it "proves ownership from the domain's own TXT token and a matching or absent CNAME" do
    expect(described_class.lookup(target, resolver(txt: [ target[:token] ])).ownership_proven).to be(true)
    expect(described_class.lookup(target, resolver(txt: [ target[:token] ], cname: "Harbor-Tax.Sites.Sites-Platform.Example.Test.")))
      .to have_attributes(cname_target: "harbor-tax.sites.sites-platform.example.test", cname_ok: true, ownership_proven: true)
    expect(described_class.lookup(target, resolver(txt: [ "site-verify-someone-else" ])).ownership_proven).to be(false)
    expect(described_class.lookup(target, resolver(txt: [ target[:token] ], cname: "elsewhere.example.test")))
      .to have_attributes(cname_ok: false, ownership_proven: false)
  end

  it "fails closed when a DNS lookup errors or times out" do
    expect(described_class.lookup(target, resolver(txt: [ target[:token] ], cname_error: true)))
      .to have_attributes(txt_found: true, cname_ok: false, lookup_failed: true, ownership_proven: false)
    expect(described_class.lookup(target, resolver(txt_error: true)))
      .to have_attributes(txt_found: false, lookup_failed: true, ownership_proven: false)
  end

  it "turns resolver errors into LookupFailed rather than an empty answer" do
    dns = instance_double(Resolv::DNS)
    allow(dns).to receive(:timeouts=)
    allow(dns).to receive(:getresources).and_raise(Resolv::ResolvError, "DNS resolv timeout")
    allow(Resolv::DNS).to receive(:open).and_yield(dns)
    expect { described_class::Resolver.new.cname_target("www.harbor-tax.example.test") }
      .to raise_error(described_class::Resolver::LookupFailed)
  end
end
