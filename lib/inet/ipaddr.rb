# frozen_string_literal: true

require "ipaddr"
require_relative "set"

module Inet
  # 在标准 IPAddr 能力上补充防火墙所需的 IPv4 和服务范围运算。
  class IPAddr < ::IPAddr
    IPV4_MAX = ::IPAddr::IN4MASK
    PORT_MAX = (1 << 16) - 1
    SERVICE_MAX = (1 << 24) - 1
    # 服务编码中反复使用的协议号集中命名，避免上层散落裸数字。
    ANY_PROTOCOL = 0
    ICMP = 1
    ICMPV6 = 58
    TCP = 6
    UDP = 17
    PROTOCOL_NUMBERS = { "tcp" => TCP, "udp" => UDP, "icmp" => ICMP, "icmpv6" => ICMPV6,
                         "ms-rpc-tcp" => TCP, "ms-rpc-udp" => UDP }.freeze

    DOTTED_DECIMAL = /[0-9]+(?:\.[0-9]+){3}/
    IPV4_EXPRESSION = %r{\A#{DOTTED_DECIMAL}(?:/(?:[0-9]+|#{DOTTED_DECIMAL}))?\z}
    LEGACY_ZERO = /\A00+\z/
    private_constant :DOTTED_DECIMAL, :IPV4_EXPRESSION, :LEGACY_ZERO

    # 规范化 IPv4 输入，并拒绝 IPv6、非法前缀及非十进制设备写法。
    def initialize(address = "0.0.0.0", family = Socket::AF_INET)
      raise ArgumentError, "Expected IPv4" unless [Socket::AF_INET, Socket::AF_UNSPEC].include?(family)

      if address.is_a?(String) && address.ascii_only?
        address = address.sub(%r{\Aany(?=/|\z)}i, "0.0.0.0")
        raise ArgumentError, "Invalid IPv4 expression: #{address.inspect}" unless IPV4_EXPRESSION.match?(address)

        # 设备格式把带前导零的八位组和前缀都按十进制解释。
        address = address.gsub(/\b0+(?=[0-9])/, "")
      elsif !address.is_a?(Integer)
        raise ArgumentError, "IPv4 input must be an ASCII string or integer"
      end
      super(address, Socket::AF_INET)
    end

    # 把地址转换成包含首尾整数的标准集合，供范围运算复用。
    def to_set
      raise ArgumentError, "Firewall IP helpers require IPv4" unless ipv4?

      range = to_range
      Set.new(range.begin.to_i..range.end.to_i)
    end

    class << self
      # 接口地址保留主机位；不能直接用 IPAddr.new("host/prefix").to_s。
      def host_cidr(expression, mask = nil)
        host, prefix = require_string(expression, label: "Interface address").split("/", 2)
        length = prefix.nil? ? 32 : prefix_length(prefix)
        length = prefix_length(mask) unless mask.nil?
        "#{new(host)}/#{length}"
      end

      # 路由目的统一归一化为网络地址和前缀。
      def network_cidr(expression, mask = nil)
        address = new(host_cidr(expression, mask))
        "#{address}/#{address.prefix}"
      end

      # 取接口 CIDR 中的主机地址，供 NAT 出口使用。
      def host(expression) = host_cidr(expression).split("/", 2).first

      # 把不带前缀的 IPv4 文本转换为整数。
      def to_i(address)
        require_string(address, label: "IPv4 address")
        raise ArgumentError, "Invalid IPv4 address: #{address.inspect}" if address.include?("/")

        new(address).to_i
      end

      # 把 IPv4 整数转换为点分十进制文本。
      def from_i(number) = new(bounded_integer(number, max: IPV4_MAX, label: "IPv4 integer")).to_s

      # 把前缀长度或掩码转换为规范前缀长度。
      def prefix_length(mask)
        return new("0.0.0.0/#{mask}").prefix if ascii_string?(mask)

        bounded_integer(mask, max: 32, label: "Prefix length")
      end

      # 根据前缀长度生成点分十进制网络掩码。
      def netmask(mask) = new(IPV4_MAX).mask(prefix_length(mask)).to_s

      # 把通配符掩码转换为网络掩码。
      def netmask_from_wildcard(wildcard)
        require_string(wildcard, label: "IPv4 wildcard")
        raise ArgumentError, "Invalid IPv4 wildcard" unless /\A#{DOTTED_DECIMAL}\z/.match?(wildcard)

        (~new(wildcard)).to_s
      end
      alias wildcard_mask netmask_from_wildcard

      # 根据地址和掩码计算覆盖的整数地址集合。
      def subnet(address, mask = 32) = new(to_i(address)).mask(prefix_length(mask.nil? ? 32 : mask)).to_set

      # 返回子网的网络地址文本。
      def network(address, mask = 32) = from_i(subnet(address, mask).min)

      # 解析主机、CIDR 或网络掩码表达式，也支持两个 IPv4 端点。
      def parse(expression)
        text = require_string(expression, label: "IPv4 expression")
        parts = text.split("-", -1)
        return between(*parts) if parts.size == 2
        raise ArgumentError, "Invalid IPv4 expression: #{text}" unless parts.size == 1

        new(text).to_set
      end

      # 用两个端点创建有序的闭区间。
      def between(first, last)
        low, high = [to_i(first), to_i(last)].minmax
        Set.new(low..high)
      end

      # 将地址范围精确拆成 CIDR，供持久化与命令生成共用。
      def cidrs(set)
        unless set.is_a?(Set) && (set.empty? || set.max <= IPV4_MAX)
          raise ArgumentError, "Expected an Inet::Set of IPv4 integers"
        end

        set.flat_map do |range|
          cursor = range.begin
          last = range.end
          blocks = []
          while cursor <= last
            size = 1
            size *= 2 while (cursor % (size * 2)).zero? && cursor + (size * 2) - 1 <= last
            blocks << [IPAddr.from_i(cursor), 32 - (size.bit_length - 1)]
            cursor += size
          end
          blocks
        end
      end

      # 把整数区间压缩成最短的单个网段或端点表达式。
      def format_range(range)
        unless range.is_a?(Range) && !range.exclude_end? && range.begin.is_a?(Integer) && range.end.is_a?(Integer)
          raise ArgumentError, "IPv4 notation requires a closed integer range"
        end

        bounded_integer(range.begin, max: IPV4_MAX, label: "IPv4 lower bound")
        bounded_integer(range.end, max: IPV4_MAX, label: "IPv4 upper bound")
        raise ArgumentError, "IPv4 range is reversed" if range.begin > range.end

        size = range.size
        first = from_i(range.begin)
        if size.nobits?(size - 1) && (range.begin % size).zero?
          "#{first}/#{32 - (size.bit_length - 1)}"
        else
          "#{first}-#{from_i(range.end)}"
        end
      end

      # 解析单个端口或端口范围，并限制在 16 位端口空间内。
      def ports(expression)
        expression = expression..expression if expression.is_a?(Integer)
        expression = port_range(expression) if expression.is_a?(String)
        result = Set.new(expression)
        raise ArgumentError, "Port must be in 0..#{PORT_MAX}" if result.max > PORT_MAX

        result
      end

      # 把协议名称或编号转换成服务编码使用的协议编号。
      def protocol_number(protocol)
        protocol = protocol.to_s if protocol.is_a?(Integer) || protocol.is_a?(Symbol)
        name = require_string(protocol, label: "Protocol").downcase(:ascii)
        return ANY_PROTOCOL if name == "any"

        if LEGACY_ZERO.match?(name)
          warn "Zero-padded protocol 0 is deprecated and will be rejected.", category: :deprecated, uplevel: 1
        end
        PROTOCOL_NUMBERS.fetch(name) { bounded_integer(name, max: 255, label: "Protocol number") }
      end

      # 两种 ICMP 都以消息类型和代码匹配，不把类型限制当作普通目的端口。
      def icmp?(protocol) = [ICMP, ICMPV6].include?(protocol_number(protocol))

      # 服务编码的高八位保存协议，低十六位保存目标端口；省略端口时使用零。
      def service(expression)
        text = require_string(expression, label: "Service expression")
        protocol, port, *unexpected_parts = text.split("/", -1)
        raise ArgumentError, "Invalid service expression: #{text}" unless protocol && unexpected_parts.empty?

        port_set = ports(port || 0)
        number = protocol_number(protocol)
        # 弃用期内多位零仍只覆盖原端口，不能将已有服务扩展到全部协议。
        return port_set if LEGACY_ZERO.match?(protocol)
        return Set.new(0..SERVICE_MAX) if number == ANY_PROTOCOL

        base = number << 16
        Set.new((base + port_set.min)..(base + port_set.max))
      end

      private

      def port_range(text)
        match = text.ascii_only? && /\A\s*([0-9]+)(?:(?:\s*-\s*|\s+)([0-9]+))?\s*\z/.match(text)
        raise ArgumentError, "Invalid port expression: #{text.inspect}" unless match

        first, last = match.captures.compact.map { |endpoint| Integer(endpoint, 10) }.minmax
        first..last
      end

      # 校验并转换整数输入，同时限制其数值范围。
      def bounded_integer(value, max:, label:)
        value = Integer(value, 10) if ascii_string?(value) && /\A[0-9]+\z/.match?(value)
        return value if value.is_a?(Integer) && value.between?(0, max)

        raise ArgumentError, "#{label} must be an integer in 0..#{max}"
      end

      def ascii_string?(value) = value.is_a?(String) && value.ascii_only?

      # 校验文本输入并保留原字符串，便于上层继续解析原始表达式。
      def require_string(value, label:)
        raise ArgumentError, "#{label} must be an ASCII string" unless ascii_string?(value)

        value
      end
    end
  end
end
