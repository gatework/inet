# frozen_string_literal: true

require_relative "test_helper"

class DnsTransportTest < Minitest::Test
  def resolver(transport)
    Inet::DnsResolver.new(servers: ["192.0.2.53"], clock: -> { Time.utc(2026, 9, 16) }, transport: transport)
  end

  def test_network_failures_and_bad_a_records_are_negative_answers
    [SocketError, IOError, Errno::ECONNREFUSED, Resolv::ResolvError, Resolv::ResolvTimeout].each do |error|
      reader = resolver(->(*) { raise error, "unavailable" })
      answer = reader.resolve("a.test")
      assert_equal "unresolved", answer.fetch("status")
      assert_equal Time.utc(2026, 9, 16, 0, 0, 15), Time.iso8601(answer.fetch("expires_at"))
      assert_same answer, reader.resolve("a.test")
    end

    [[], ["::1"], ["192.0.2.1", "not an IP"], ["192.0.2.1/24"], [nil], ["ANY"],
     ["192.0.2.1".encode("UTF-16LE")]].each do |addresses|
      answer = resolver(->(*) { [addresses, 60] }).resolve("a.test")
      assert_equal "unresolved", answer.fetch("status")
      assert_empty answer.fetch("addresses")
    end
  end

  def test_broken_transport_contracts_raise_without_poisoning_the_cache
    calls = 0
    transport = lambda do |*_args|
      calls += 1
      raise ArgumentError, "bad transport option" if calls == 1

      [["192.0.2.1"], 10]
    end
    reader = resolver(transport)
    error = assert_raises(ArgumentError) { reader.resolve("a.test") }
    assert_equal "bad transport option", error.message
    assert_equal "resolved", reader.resolve("a.test").fetch("status")
    assert_raises(ArgumentError) { resolver(->(_name) { [[], 1] }).resolve("a.test") }
  end

  def test_invalid_result_shapes_and_ttls_are_rejected
    addresses = ["192.0.2.1"]
    [nil, {}, [nil, 1], [addresses], [addresses, 1, 2], ["192.0.2.1", 1]].each do |result|
      assert_raises(ArgumentError) { resolver(->(*) { result }).resolve("a.test") }
    end
    [nil, false, 0.5, "0x10", "1_0", "x", "20".encode("UTF-16LE")].each do |ttl|
      assert_raises(ArgumentError) { resolver(->(*) { [addresses, ttl] }).resolve("a.test") }
    end
  end

  def test_ttl_strings_and_address_octets_are_decimal
    answer = resolver(->(*) { [["192.0.2.010", "192.0.2.10"], "010"] }).resolve("a.test")
    assert_equal ["192.0.2.10"], answer.fetch("addresses")
    assert_equal Time.utc(2026, 9, 16, 0, 0, 10), Time.iso8601(answer.fetch("expires_at"))
  end
end
