# frozen_string_literal: true

require_relative "test_helper"

class DnsCacheTest < Minitest::Test
  class Cache
    attr_reader :entries, :last_ttl

    def initialize = @entries = {}
    def read(key) = @entries[key]

    def write(key, value, expires_in:)
      @last_ttl = expires_in
      @entries[key] = Marshal.load(Marshal.dump(value))
    end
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
    assert_equal original.keys, answer.keys
    assert_same answer, reader.resolve("a.test")
    assert_predicate answer, :frozen?
    assert_raises(FrozenError) { answer.fetch("addresses").first.clear }
    assert_raises(FrozenError) { answer.fetch("source").fetch("groups") << "two" }
    store.entries.values.first.fetch("addresses").clear
    assert_equal ["192.0.2.1"], answer.fetch("addresses")
  end

  def test_expired_local_failure_cannot_hide_or_overwrite_a_fresh_shared_result
    now = Time.utc(2026, 9, 16)
    store = Cache.new
    calls = 0
    options = { servers: ["192.0.2.53"], store: store, clock: -> { now } }
    first = Inet::DnsResolver.new(**options, transport: lambda { |*_args|
      calls += 1
      raise Resolv::ResolvTimeout, "timeout"
    })
    second = Inet::DnsResolver.new(**options, transport: ->(*) { [["192.0.2.2"], 60] })

    assert_equal "unresolved", first.resolve("a.test").fetch("status")
    now += 15
    fresh = second.resolve("a.test")
    assert_equal "resolved", fresh.fetch("status")
    assert_equal fresh, first.resolve("A.test.")
    assert_equal fresh, store.read(store.entries.keys.first)
    assert_equal 1, calls
  end

  def test_zero_ttl_is_never_reused_or_written_to_the_store
    store = Cache.new
    calls = 0
    transport = lambda do |*_args|
      calls += 1
      [["192.0.2.1"], 0]
    end
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], store: store, transport: transport)
    2.times { assert_equal "resolved", resolver.resolve("a.test").fetch("status") }
    assert_equal 2, calls
    assert_empty store.entries
  end

  def test_cache_key_ignores_object_order_but_respects_array_and_server_order
    store = Cache.new
    servers = %w[192.0.2.53 192.0.2.54]
    nested = { "id" => 42, "tags" => %w[a b] }
    context = { "tenant" => "test", "devices" => [nested] }
    reordered = { "devices" => [nested.to_a.reverse.to_h], "tenant" => "test" }
    options = { store: store, servers: servers, transport: ->(*) { [["192.0.2.1"], 60] } }
    original = Inet::DnsResolver.new(**options, context: context).resolve("a.test")
    assert_equal %w[inet dns-v2], store.entries.keys.first.take(2)
    reader = Inet::DnsResolver.new(**options, context: reordered, transport: ->(*) { flunk "cache miss" })
    assert_equal original, reader.resolve("a.test")
    nested.fetch("tags").reverse!
    Inet::DnsResolver.new(**options, context: context).resolve("a.test")
    Inet::DnsResolver.new(**options, context: context, servers: servers.reverse).resolve("a.test")
    assert_equal 3, store.entries.size
  end

  def test_corrupt_cache_entries_are_misses
    store = Cache.new
    calls = 0
    transport = lambda do |*_args|
      calls += 1
      [["192.0.2.1"], 60]
    end
    options = { store: store, servers: ["192.0.2.53"], transport: transport, clock: -> { Time.utc(2026) } }
    valid = Inet::DnsResolver.new(**options).resolve("a.test")
    key = store.entries.keys.first
    invalid = valid.keys.map { |field| valid.except(field) }
    invalid.push([], "bogus", valid.merge("source" => {}), valid.merge("status" => "unknown"),
                 valid.merge("addresses" => []), valid.merge("addresses" => ["::1"]),
                 valid.merge("addresses" => %w[192.0.2.1 192.0.2.1]), valid.merge("extra" => true),
                 valid.merge("status" => "unsupported", "addresses" => [], "error" => "wrong status"),
                 valid.merge("expires_at" => "never"), valid.merge("resolved_at" => nil),
                 valid.merge("resolved_at" => valid.fetch("expires_at")), valid.merge("error" => false))
    invalid.each do |entry|
      store.entries[key] = entry
      assert_equal valid, Inet::DnsResolver.new(**options).resolve("a.test")
    end
    assert_equal invalid.size + 1, calls
  end

  def test_positive_answer_is_invalid_for_an_unsupported_domain
    store = Cache.new
    options = { servers: ["192.0.2.53"], store: store, transport: ->(*) { [["192.0.2.1"], 60] } }
    writer = Inet::DnsResolver.new(**options)
    valid = writer.resolve("a.test")
    unsupported = writer.resolve("*.a.test")
    key = store.entries.keys.find { |candidate| candidate.last == "*.a.test" }
    store.entries[key] = valid
    reader = Inet::DnsResolver.new(**options, transport: ->(*) { flunk "wildcard queried" })
    assert_equal "unsupported", reader.resolve("*.a.test").fetch("status")
    assert_equal unsupported.fetch("error"), store.read(key).fetch("error")
  end

  def test_store_errors_are_not_treated_as_invalid_records
    store = Cache.new
    resolver = Inet::DnsResolver.new(servers: ["192.0.2.53"], store: store, transport: ->(*) { flunk "query" })
    store.stub(:read, ->(*) { raise ArgumentError, "store option" }) do
      error = assert_raises(ArgumentError) { resolver.resolve("a.test") }
      assert_equal "store option", error.message
    end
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
end
