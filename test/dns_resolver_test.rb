# frozen_string_literal: true

require_relative "test_helper"

class DnsResolverTest < Minitest::Test
  CnameRecord = Data.define(:name, :ttl)
  AddressRecord = Data.define(:address, :ttl)
  CNAME = Resolv::DNS::Resource::IN::CNAME
  A = Resolv::DNS::Resource::IN::A

  class FakeDns
    attr_reader :options, :queries
    attr_accessor :timeouts

    def initialize(records)
      @records = records
      @queries = []
    end

    def open(**options)
      @options = options
      yield self
    end

    def getresources(name, type)
      @queries << [name, type]
      @records.fetch([name, type], [])
    end
  end

  def test_default_clock_and_context_work_without_active_support
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], transport: ->(*) { [["192.0.2.1"], 60] })
    answer = resolver.resolve("example.test")
    assert_equal "resolved", answer.fetch("status")
    assert_in_delta Time.now.to_f, Time.iso8601(answer.fetch("resolved_at")).to_f, 2
    refute answer.fetch("source").key?("device_id")
  end

  def test_context_is_copied_and_frozen_before_evidence_is_cached
    tenant = +"tenant-a"
    context = { "tenant" => tenant }
    resolver = Inet::DnsResolver.new(context: context, servers: ["192.0.2.53"],
                                     transport: ->(*) { [["192.0.2.1"], 60] })
    tenant.replace("tenant-b")
    context["extra"] = true
    answer = resolver.resolve("example.test")
    assert_equal "tenant-a", answer.fetch("source").fetch("tenant")
    refute answer.fetch("source").key?("extra")
    assert_raises(FrozenError) { answer.fetch("source").fetch("tenant").replace("changed") }
  end

  def test_only_string_keyed_json_objects_are_valid_contexts
    cycle = {}
    cycle["self"] = cycle
    [nil, [], "text", { device: 1 }, { "list" => [{ id: 2 }] }, { "id" => :symbol },
     { "time" => Time.utc(2026) }, { "nan" => Float::NAN }, { "inf" => Float::INFINITY }, cycle].each do |value|
      assert_raises(ArgumentError) { Inet::DnsResolver.new(context: value, servers: ["192.0.2.53"]) }
    end
    data = { "values" => [nil, true, false, 1.5, 42, "a"] }
    resolver = Inet::DnsResolver.new(context: data, servers: ["192.0.2.53"])
    assert_equal data.fetch("values"), resolver.context.fetch("values")
    assert_predicate resolver.context.fetch("values").last, :frozen?
  end

  def test_explicit_servers_must_be_host_addresses_and_are_canonicalized
    ["192.0.2.53/24", "::1/128", "dns.test", 1, false, nil].each do |invalid|
      assert_raises(ArgumentError) { Inet::DnsResolver.new(servers: [invalid]) }
    end
    assert_raises(ArgumentError) { Inet::DnsResolver.new(servers: Array.new(4, "192.0.2.53")) }
    servers = [+"[2001:0DB8::0053]", "192.0.2.53"]
    dns = FakeDns.new({})
    resolver = Inet::DnsResolver.new(servers: servers, dns_class: dns, context: { "source" => "user", "servers" => [] })
    servers.first.clear
    resolver.resolve("a.test")
    assert_equal %w[2001:db8::53 192.0.2.53], dns.options.fetch(:nameserver)
    assert_equal "device", resolver.context.fetch("source")
    assert_equal dns.options.fetch(:nameserver), resolver.context.fetch("servers")
  end

  def test_no_configured_nameservers_still_uses_system_defaults
    dns = FakeDns.new({})
    Resolv::DNS::Config.stub(:default_config_hash, {}) do
      resolver = Inet::DnsResolver.new(dns_class: dns)
      assert_equal "system", resolver.context.fetch("source")
      assert_empty resolver.context.fetch("servers")
      assert_equal "unresolved", resolver.resolve("a.test").fetch("status")
      assert_empty dns.options.fetch(:nameserver)
    end
  end

  def test_cname_ttl_limits_a_records_and_cycles_or_missing_answers_stay_unknown
    dns = FakeDns.new(
      ["alias.test.", CNAME] => [CnameRecord.new("TARGET.test.", 20)],
      ["target.test.", A] => [AddressRecord.new("192.0.2.2", 60), AddressRecord.new("192.0.2.1", 120)],
      ["cycle.test.", CNAME] => [CnameRecord.new("cycle.test", 60)]
    )
    now = Time.utc(2026, 9, 16, 12)
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], clock: -> { now }, dns_class: dns)
    answer = resolver.resolve("ALIAS.test.")
    assert_equal({ nameserver: ["192.0.2.53"], search: [], ndots: 1, raise_timeout_errors: true }, dns.options)
    assert_equal 1, dns.timeouts
    assert_equal ["192.0.2.1", "192.0.2.2"], answer.fetch("addresses")
    assert_equal now + 20, Time.iso8601(answer.fetch("expires_at"))
    assert_equal "unresolved", resolver.resolve("cycle.test").fetch("status")
    assert_equal "unresolved", resolver.resolve("missing.test").fetch("status")
    assert_equal "unsupported", resolver.resolve("*.example.test").fetch("status")
  end

  def test_a_ttl_can_be_shorter_than_every_alias
    dns = FakeDns.new(
      ["alias.test.", CNAME] => [CnameRecord.new("next.test", 60)],
      ["next.test.", CNAME] => [CnameRecord.new("target.test", 30)],
      ["target.test.", A] => [AddressRecord.new("192.0.2.1", 10), AddressRecord.new("192.0.2.1", 90)]
    )
    now = Time.utc(2026, 9, 16, 12)
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], clock: -> { now }, dns_class: dns)
    answer = resolver.resolve("alias.test")
    assert_equal ["192.0.2.1"], answer.fetch("addresses")
    assert_equal now + 10, Time.iso8601(answer.fetch("expires_at"))
    assert_equal ["target.test.", A], dns.queries.last
  end

  def test_eighth_alias_can_reach_an_address_but_a_ninth_is_not_followed
    records = 8.times.to_h do |index|
      [["n#{index}.test.", CNAME], [CnameRecord.new("n#{index + 1}.test", 30 - index)]]
    end
    records[["n8.test.", A]] = [AddressRecord.new("192.0.2.1", 60)]
    records[["extra.test.", CNAME]] = [CnameRecord.new("n0.test", 30)]
    dns = FakeDns.new(records)
    now = Time.utc(2026, 9, 16, 12)
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], clock: -> { now }, dns_class: dns)

    answer = resolver.resolve("n0.test")
    assert_equal "resolved", answer.fetch("status")
    assert_equal now + 23, Time.iso8601(answer.fetch("expires_at"))
    assert_equal ["n8.test.", A], dns.queries.last

    failure = resolver.resolve("extra.test")
    assert_equal "unresolved", failure.fetch("status")
    assert_match(/exceeds 8/, failure.fetch("error"))
    assert_equal ["n7.test.", CNAME], dns.queries.last
  end

  def test_repeated_normalization_never_promotes_empty_terminal_labels_to_an_exact_domain
    calls = []
    resolver = Inet::DnsResolver.new(context: { "device_id" => 1 }, servers: ["192.0.2.53"],
                                     transport: lambda { |name, _servers|
                                       calls << name
                                       [["192.0.2.1"], 60]
                                     })

    ["example.test..", "example.test..."].each do |name|
      assert_equal "unsupported", resolver.resolve(name).fetch("status")
      refute Inet::DomainName.matches?("example.test", name)
      refute Inet::DomainName.matches?("*.example.test..", "www.example.test")
    end
    assert_empty calls
    assert_equal "resolved", resolver.resolve("EXAMPLE.test.").fetch("status")
    assert_equal ["example.test"], calls
  end

  def test_unicode_input_does_not_reuse_an_ascii_answer_or_trigger_a_lookup
    calls = []
    transport = lambda do |name, _servers|
      calls << name
      [["192.0.2.1"], 60]
    end
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], transport: transport)
    assert_equal "resolved", resolver.resolve("K.test").fetch("status")
    assert_equal "unsupported", resolver.resolve("K.test").fetch("status")
    assert_equal "unsupported", resolver.resolve("K.other").fetch("status")
    assert_equal ["k.test"], calls
  end
end
