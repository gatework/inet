# frozen_string_literal: true

require "resolv"
require "time"
require_relative "ipaddr"
require_relative "domain_name"
require_relative "dns_resolver/cache"

module Inet
  # 按调用方上下文和 DNS 视角缓存有期限的证据；不把 DNS 失败解释为空地址。
  class DnsResolver
    FAILURE_TTL = 15
    MAX_CNAME_DEPTH = 8

    def initialize(context: {}, servers: nil, store: nil, clock: -> { Time.now }, transport: nil, dns_class: Resolv::DNS)
      @servers = normalize_servers(servers)
      @cache = Cache.new(context: build_context(context), store: store)
      @clock = clock
      @transport = transport
      @dns_class = dns_class
    end

    def context = @cache.context

    def resolve(domain)
      name = DomainName.normalize(domain).freeze
      now = @clock.call
      @cache.fetch_answer(name, now) { lookup(name, now) }
    end

    private

    def normalize_servers(servers)
      servers = [servers] if servers.is_a?(String)
      servers = [] if servers.nil?
      unless servers.is_a?(Array) && servers.size <= 3
        raise ArgumentError, "DNS servers must contain at most three IP addresses"
      end

      servers.map do |server|
        unless server.is_a?(String) && server.ascii_only? && !server.include?("/")
          raise ArgumentError, "Expected a DNS server host address"
        end

        ::IPAddr.new(server).to_s.freeze
      end.freeze
    end

    def build_context(context)
      raise ArgumentError, "DNS context must be a JSON object" unless context.is_a?(Hash)

      if @servers.empty?
        effective_servers = Array(Resolv::DNS::Config.default_config_hash.fetch(:nameserver, []))
        context.merge("source" => "system", "servers" => effective_servers)
      else
        context.merge("source" => "device", "servers" => @servers)
      end
    end

    # 仅接受完整域名；通配和单标签主机名不借助本机搜索域猜测。
    def lookup(name, now)
      unless DomainName.exact?(name)
        return build_answer(status: "unsupported", now: now, error: "Unsupported domain expression")
      end

      result = fetch_records(name)
      unless result.is_a?(Array) && result.size == 2 && result.first.is_a?(Array)
        raise ArgumentError, "DNS transport must return [addresses, ttl]"
      end

      addresses, ttl = result
      ttl = normalize_ttl(ttl)
      return build_answer(status: "unresolved", now: now, error: "No A records") if addresses.empty?

      build_answer(status: "resolved", now: now, addresses: normalize_addresses(addresses), ttl: ttl)
    rescue Resolv::ResolvError => error
      build_answer(status: "unresolved", now: now, error: error.message)
    end

    def fetch_records(name)
      @transport ? @transport.call(name, @servers) : query(name)
    rescue Resolv::ResolvTimeout, IOError, SystemCallError, SocketError => error
      raise Resolv::ResolvError, error.message
    end

    def normalize_ttl(ttl)
      return [ttl, 0].max if ttl.is_a?(Integer)
      return Integer(ttl, 10) if ttl.is_a?(String) && ttl.ascii_only? && /\A[0-9]+\z/.match?(ttl)

      raise ArgumentError, "DNS TTL must be an integer number of seconds"
    end

    def normalize_addresses(addresses)
      # A 记录只允许点分十进制文本，设备地址的 any 和掩码在这里没有含义。
      addresses.map do |ip|
        unless ip.is_a?(String) && ip.ascii_only? && /\A[0-9.]+\z/.match?(ip)
          raise Resolv::ResolvError, "Invalid A record: #{ip.inspect}"
        end

        IPAddr.new(ip).to_s
      end.uniq.sort
    rescue ArgumentError => error
      raise Resolv::ResolvError, "Invalid A record: #{error.message}"
    end

    # CNAME 与 A 的 TTL 共同决定有效期，限制跳数和每次等待，防止循环和长时间阻塞。
    def query(name)
      servers = context.fetch("servers")
      @dns_class.open(nameserver: servers, search: [], ndots: 1, raise_timeout_errors: true) do |dns|
        dns.timeouts = 1
        visited = []
        ttls = []
        loop do
          raise Resolv::ResolvError, "CNAME cycle" if visited.include?(name)

          aliases = dns.getresources("#{name}.", Resolv::DNS::Resource::IN::CNAME)
          if aliases.empty?
            records = dns.getresources("#{name}.", Resolv::DNS::Resource::IN::A)
            ttls.concat(records.map(&:ttl))
            return [records.map { |record| record.address.to_s }, ttls.min || 0]
          end

          raise Resolv::ResolvError, "CNAME chain exceeds #{MAX_CNAME_DEPTH}" if visited.size >= MAX_CNAME_DEPTH

          visited << name
          ttls.concat(aliases.map(&:ttl))
          name = DomainName.normalize(aliases.first.name)
        end
      end
    end

    # 使用普通 JSON 值保存证据，配置缓存不持有网络连接或解析器对象。
    def build_answer(status:, now:, addresses: [], ttl: FAILURE_TTL, error: nil)
      { "status" => status, "addresses" => addresses.map(&:freeze).freeze, "resolved_at" => now.iso8601(6).freeze,
        "expires_at" => (now + ttl).iso8601(6).freeze, "source" => context,
        "error" => error&.dup&.freeze }.freeze
    end
  end
end
