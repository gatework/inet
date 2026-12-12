# frozen_string_literal: true

require_relative "test_helper"

class ServiceTest < Minitest::Test
  def test_incompatible_string_encodings_raise_argument_errors
    assert_raises(ArgumentError) { Inet::IPAddr.ports("80".encode("UTF-16LE")) }
    assert_raises(ArgumentError) { Inet::IPAddr.protocol_number("tcp".encode("UTF-16LE")) }
    assert_raises(ArgumentError) { Inet::IPAddr.service("tcp/80".encode("UTF-16LE")) }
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
end
