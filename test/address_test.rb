# frozen_string_literal: true

require_relative "test_helper"

class AddressTest < Minitest::Test
  def test_helpers_are_available_from_the_entrypoint
    assert Inet.const_defined?(:IPAddr, false)
    assert Inet.const_defined?(:IPv6, false)
    assert Inet.const_defined?(:Set, false)
  end

  def test_ipv4_host_network_and_masks
    ip = Inet::IPAddr
    assert_equal "192.168.1.9/24", ip.host_cidr("192.168.001.009/024")
    assert_equal "192.168.1.0/24", ip.network_cidr("192.168.1.9", "255.255.255.0")
    assert_equal "192.168.1.9", ip.host("192.168.1.9/24")
    assert_equal "255.255.255.0", ip.netmask(24)
    assert_equal "255.255.255.0", ip.netmask_from_wildcard("0.0.0.255")
    assert_equal "255.255.255.0", ip.wildcard_mask("0.0.0.255")
    ["any", "0.0.0.0/24", "0.0.0.256", nil].each do |mask|
      assert_raises(ArgumentError) { ip.netmask_from_wildcard(mask) }
    end
    assert_equal "192.168.1.0", ip.network("192.168.1.9", 24)
    assert_equal 24, ip.prefix_length("255.255.255.0")
    assert_equal "255.255.255.255", ip.from_i(ip.to_i("255.255.255.255"))
    assert_equal 2**32, ip.parse("any/0").cardinality
    assert_equal ip.parse("192.168.1.0/24"), ip.subnet("192.168.1.9", 24)
    assert_equal ip.parse("0.0.0.0/32"), ip.new.to_set
  end

  def test_ipv4_ranges_and_cidr_decomposition
    ip = Inet::IPAddr
    set = ip.parse("0.0.0.6-0.0.0.1")
    assert_equal [["0.0.0.1", 32], ["0.0.0.2", 31], ["0.0.0.4", 31], ["0.0.0.6", 32]], ip.cidrs(set)
    assert_equal [["0.0.0.0", 0]], ip.cidrs(ip.parse("0.0.0.0/0"))
    assert_equal "0.0.0.0/30", ip.format_range(0..3)
    assert_equal "0.0.0.1-0.0.0.6", ip.format_range(1..6)
    assert_equal set, ip.between("0.0.0.1", "0.0.0.6")
    [nil, "::1", "1.2.3", "1.2.3.256", "1.2.3.4/33", "a-b-c"].each do |value|
      assert_raises(ArgumentError) { ip.parse(value) }
    end
    [-1, 2**32, 1.5, nil].each { |value| assert_raises(ArgumentError) { ip.from_i(value) } }
    [1...3, -1..2, 3..2, 0..(2**32)].each { |value| assert_raises(ArgumentError) { ip.format_range(value) } }
    assert_raises(ArgumentError) { ip.to_i("1.2.3.4/24") }
    assert_raises(ArgumentError) { ip.new("::1", Socket::AF_INET6) }
  end

  def test_empty_sets_and_last_addresses_in_each_family
    assert_empty Inet::IPAddr.cidrs(Inet::Set.new)
    assert_empty Inet::IPv6.ranges(Inet::Set.new)
    assert_equal [["255.255.255.255", 32]], Inet::IPAddr.cidrs(Inet::IPAddr.parse("255.255.255.255"))
    last = (2**128) - 1
    assert_equal [[Inet::IPv6.from_i(last), Inet::IPv6.from_i(last)]], Inet::IPv6.ranges(Inet::Set.new(last..last))
  end

  def test_mapped_ipv6_is_not_an_ipv4_interval
    mapped = Inet::IPAddr.new("192.0.2.9").ipv4_mapped
    assert_kind_of IPAddr, mapped
    assert_predicate mapped, :ipv6?
    assert_raises(ArgumentError) { mapped.to_set }
  end

  def test_address_conversions_reject_wrong_collections_and_out_of_range_endpoints
    [nil, [0...3], 0..3, [2]].each do |invalid|
      assert_raises(ArgumentError) { Inet::IPAddr.cidrs(invalid) }
      assert_raises(ArgumentError) { Inet::IPv6.ranges(invalid) }
    end
    invalid_sets = [
      Inet::Set.new(0...(2**33)),
      Inet::Set.new(0..1, 10..(2**32)),
      Inet::IPv6.parse("::/0")
    ]
    invalid_sets.each { |set| assert_raises(ArgumentError) { Inet::IPAddr.cidrs(set) } }
    assert_raises(ArgumentError) { Inet::IPv6.ranges(Inet::Set.new(0..(2**128))) }
  end

  def test_explicit_mask_overrides_only_a_valid_embedded_prefix
    ip = Inet::IPAddr
    assert_equal "192.0.2.9/24", ip.host_cidr("192.0.2.9/16", 24)
    assert_equal "192.0.2.0/24", ip.network_cidr("192.0.2.9/16", "255.255.255.0")
    assert_equal "192.0.2.9/32", ip.host_cidr("192.0.2.9", nil)
    assert_equal "192.0.2.9/0", ip.host_cidr("192.0.2.9/24", 0)
    assert_raises(ArgumentError) { ip.host_cidr("192.0.2.9/24", false) }
    ["nope", "33", "16/24", "255.0.255.0", ""].each do |prefix|
      assert_raises(ArgumentError) { ip.network_cidr("192.0.2.9/#{prefix}", 24) }
    end
  end

  def test_port_ranges
    ip = Inet::IPAddr
    ["80-90", "90 80", 80..90, 80...91].each do |value|
      assert_equal Inet::Set.new(80..90), ip.ports(value)
    end
    assert_equal Inet::Set.new(53..53), ip.ports(53)
  end

  def test_wildcard_service_validates_ports_and_keeps_nonzero_protocol_numbers_decimal
    assert_equal Inet::IPAddr.service("any"), Inet::IPAddr.service("ANY/0-65535")
    assert_equal Inet::IPAddr.service("tcp/80"), Inet::IPAddr.service("006/080")
    assert_equal Inet::IPAddr.service("udp/53"), Inet::IPAddr.service("017/053")
    assert_raises(ArgumentError) { Inet::IPAddr.service("any/65536") }
    assert_raises(ArgumentError) { Inet::IPAddr.service("0/") }
  end

  def test_deprecated_zero_spellings_never_expand_a_service
    previous = Warning[:deprecated]
    Warning[:deprecated] = true
    _, warnings = capture_io do
      assert_equal 0, Inet::IPAddr.protocol_number("00")
      assert_equal Inet::Set.new(80..80), Inet::IPAddr.service("00/80")
      assert_equal Inet::Set.new(80..90), Inet::IPAddr.service("000/90-80")
      assert_equal Inet::Set.new(0..0), Inet::IPAddr.service("000")
    end
    assert_equal 4, warnings.scan("deprecated").size
    _, warnings = capture_io do
      assert_equal Inet::IPAddr.service("any"), Inet::IPAddr.service("0/80")
      assert_equal 6, Inet::IPAddr.protocol_number("006")
    end
    assert_empty warnings
  ensure
    Warning[:deprecated] = previous
  end

  def test_protocol_service_encoding
    ip = Inet::IPAddr
    assert_equal 6, ip.protocol_number(:tcp)
    assert_equal 17, ip.protocol_number("MS-RPC-UDP")
    assert_equal 255, ip.protocol_number(255)
    assert ip.icmp?("icmpv6")
    refute ip.icmp?(:tcp)
    assert_equal Inet::Set.new(((6 << 16) | 80)..((6 << 16) | 90)), ip.service("tcp/80-90")
    assert_equal Inet::Set.new(0..((2**24) - 1)), ip.service("any")
    assert_equal Inet::Set.new(0..((2**24) - 1)), ip.service("0/80")
    assert_equal Inet::Set.new((1 << 16)..(1 << 16)), ip.service("icmp")
    ["-1", "65536", -1..1, 0..65_536, nil, "80/90"].each do |value|
      assert_raises(ArgumentError) { ip.ports(value) }
    end
    ["tcp/", "tcp/1/2", "256/80", "unknown/80"].each do |value|
      assert_raises(ArgumentError) { ip.service(value) }
    end
  end

  def test_ipv6_normalization_ranges_and_boundaries
    ip = Inet::IPv6
    assert_equal "2001:db8::/64", ip.canonical("2001:0db8::9/64")
    assert_equal "2001:db8::9/64", ip.canonical("2001:0db8::9/64", host: true)
    assert_equal "::1", ip.canonical("::1")
    assert_predicate ip.address("::1"), :ipv6?
    assert_equal "2001:db8::1-2001:db8::2", ip.normalize("2001:0db8::0001-2001:0db8::0002")
    assert_equal "::/0", ip.normalize("::/0")
    assert_equal 2**128, ip.parse("::/0").cardinality
    assert_equal [["::", "::3"]], ip.ranges(ip.parse("::/126"))
    assert_equal "::", ip.from_i(0)
    assert_equal "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff", ip.from_i((2**128) - 1)
    [1.5, -1, 2**128, "1", nil].each { |value| assert_raises(ArgumentError) { ip.from_i(value) } }
    %i[address canonical parse normalize].each do |method|
      [nil, 1, true, [], "1.2.3.4", " ::1", "fe80::1%eth0"].each do |value|
        assert_raises(ArgumentError) { ip.public_send(method, value) }
      end
    end
    ["::2-::1", "::1/128-::2", "::1-::2-::3"].each do |value|
      assert_raises(ArgumentError) { ip.parse(value) }
    end
  end
end
