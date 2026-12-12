# frozen_string_literal: true

require "resolv"
require "digest"
require "json"
require "time"
require_relative "ipaddr"
require_relative "domain_name"

module Inet
  # 按调用方上下文和 DNS 视角缓存有期限的证据；不把 DNS 失败解释为空地址。
  class DnsResolver
    FAILURE_TTL = 15
    MAX_CNAME_DEPTH = 8
    CACHE_SWEEP_INTERVAL = 15
    CachedAnswer = Data.define(:answer, :expires_at) do
      def fresh?(now) = expires_at > now
    end
    private_constant :CACHE_SWEEP_INTERVAL, :CachedAnswer

    attr_reader :context

    def initialize(context: {}, servers: nil, store: nil, clock: -> { Time.now }, transport: nil, dns_class: Resolv::DNS)
      servers = Array(servers)
      raise ArgumentError, "DNS servers must contain at most three IP addresses" if servers.size > 3

      servers.each { |server| ::IPAddr.new(server) }
      @servers = servers.map { |server| server.to_s.dup.freeze }.freeze
      @store = store
      @clock = clock
      @transport = transport
      @dns_class = dns_class
      effective = if @servers.empty?
                    Resolv::DNS::Config.default_config_hash.fetch(:nameserver).map do |server|
                      server.dup.freeze
                    end.freeze
                  else
                    @servers
                  end
      source = @servers.empty? ? "system" : "device"
      @context = deep_frozen_copy(context.merge("source" => source, "servers" => effective))
      @cache_scope = Digest::SHA256.hexdigest(JSON.generate(@context)).freeze
      @local_cache = {}
    end

    # 本地记录过期后仍需查共享缓存，其他实例可能已经刷新了同名记录。
    def resolve(domain)
      name = DomainName.normalize(domain).freeze
      now = @clock.call
      prune_expired(now)
      local = @local_cache[name]
      return local.answer if local&.fresh?(now)

      @local_cache.delete(name)
      key = cache_key(name)
      entry = read_cached_answer(key, now)
      unless entry
        answer = lookup(name, now)
        entry = CachedAnswer.new(answer, Time.iso8601(answer.fetch("expires_at")))
        return answer unless entry.fresh?(now)

        @store&.write(key, answer, expires_in: entry.expires_at - now)
      end
      @local_cache[name] = entry
      entry.answer
    end

    private

    def cache_key(name) = ["inet", "dns-v1", @cache_scope, name]

    # 按需批量回收其他域名的过期记录，不为每次命中遍历整个缓存。
    def prune_expired(now)
      return if @next_sweep_at && now < @next_sweep_at

      @local_cache.delete_if { |_name, entry| !entry.fresh?(now) }
      @next_sweep_at = now + CACHE_SWEEP_INTERVAL
    end

    def read_cached_answer(key, now)
      answer = @store&.read(key)
      return unless answer

      expires_at = Time.iso8601(answer.fetch("expires_at"))
      CachedAnswer.new(deep_frozen_copy(answer), expires_at) if expires_at > now
    end

    # 缓存编码器不保留冻结状态；复制恢复每层 JSON 值，避免调用方改写 DNS 证据。
    def deep_frozen_copy(value)
      case value
      when Hash then value.to_h { |key, item| [key, deep_frozen_copy(item)] }.freeze
      when Array then value.map { |item| deep_frozen_copy(item) }.freeze
      else value.dup.freeze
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
      return Integer(ttl, 10) if ttl.is_a?(String) && /\A[0-9]+\z/.match?(ttl)

      raise ArgumentError, "DNS TTL must be an integer number of seconds"
    end

    def normalize_addresses(addresses)
      addresses.map { |ip| IPAddr.from_i(IPAddr.to_i(ip)) }.uniq.sort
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
