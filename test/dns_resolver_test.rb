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

  class Cache
    attr_reader :entries, :last_ttl

    def initialize = @entries = {}
    def read(key) = @entries[key]

    def write(key, value, expires_in:)
      @last_ttl = expires_in
      @entries[key] = Marshal.load(Marshal.dump(value))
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

  def test_shared_answer_is_copied_and_frozen_after_deserialization
    store = Cache.new
    options = { servers: ["192.0.2.53"], store: store, context: { "groups" => ["one"] },
                clock: -> { Time.utc(2026, 9, 16) } }
    original = Inet::DnsResolver.new(**options, transport: ->(*) { [["192.0.2.1"], 60] }).resolve("a.test")
    reader = Inet::DnsResolver.new(**options, transport: ->(*) { flunk "cache miss" })
    answer = reader.resolve("A.TEST.")
    assert_equal 60, store.last_ttl
    assert_equal original, answer
    assert_same answer, reader.resolve("a.test")
    assert_predicate answer, :frozen?
    assert_raises(FrozenError) { answer.fetch("addresses").first.clear }
    assert_raises(FrozenError) { answer.fetch("source").fetch("groups") << "two" }
    store.entries.values.first.fetch("addresses").clear
    assert_equal ["192.0.2.1"], answer.fetch("addresses")
  end

  def test_cache_partitions_devices_and_resolver_views_and_failures_are_retried_after_a_short_ttl
    now = Time.utc(2026, 9, 16, 12)
    store = Cache.new
    calls = 0
    transport = lambda { |_name, _servers|
      calls += 1
      raise Resolv::ResolvTimeout, "timeout"
    }
    options = { store: store, clock: -> { now }, transport: transport }
    make = ->(id, servers) { Inet::DnsResolver.new(context: { "device_id" => id }, servers: servers, **options) }
    first = make.call(1, ["192.0.2.53"])
    first.resolve("example.test")
    first.resolve("EXAMPLE.test.")
    make.call(1, ["192.0.2.53"]).resolve("example.test")
    assert_equal 1, calls
    make.call(2, ["192.0.2.53"]).resolve("example.test")
    make.call(1, ["198.51.100.53"]).resolve("example.test")
    assert_equal 3, calls
    now += 16
    make.call(1, ["192.0.2.53"]).resolve("example.test")
    assert_equal 4, calls
    system = make.call(1, [])
    assert_equal "system", system.context.fetch("source")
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
