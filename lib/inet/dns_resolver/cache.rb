# frozen_string_literal: true

require "digest"
require "json"
require "resolv"
require "time"
require_relative "../domain_name"

module Inet
  class DnsResolver
    # 本地只存解析过的过期时间和不可变结果。共享缓存仍只接收普通 JSON 值。
    class Cache
      SWEEP_INTERVAL = 15
      MAX_JSON_DEPTH = 100
      ANSWER_FIELDS = %w[status addresses resolved_at expires_at source error].freeze
      Entry = Data.define(:answer, :expires_at) do
        def fresh?(now) = expires_at > now
      end

      attr_reader :context

      def initialize(context:, store:)
        @context = deep_frozen_copy(context)
        @cache_scope = Digest::SHA256.hexdigest(JSON.generate(@context)).freeze
        @store = store
        @local_cache = {}
      rescue JSON::GeneratorError, JSON::NestingError, EncodingError => error
        raise ArgumentError, "Invalid DNS context: #{error.message}"
      end

      # 本地记录过期后仍需查共享缓存，其他实例可能已经刷新了同名记录。
      def fetch_answer(name, now)
        prune_expired(now)
        local = @local_cache[name]
        return local.answer if local&.fresh?(now)

        @local_cache.delete(name)
        key = cache_key(name)
        entry = read_cached_answer(@store&.read(key), name, now)
        unless entry
          answer = yield
          entry = Entry.new(answer, Time.iso8601(answer.fetch("expires_at")))
          return answer unless entry.fresh?(now)

          @store&.write(key, answer, expires_in: entry.expires_at - now)
        end
        @local_cache[name] = entry
        entry.answer
      end

      private

      def cache_key(name) = ["inet", "dns-v2", @cache_scope, name]

      # 按需批量回收其他域名的过期记录，不为每次命中遍历整个缓存。
      def prune_expired(now)
        return if @next_sweep_at && now < @next_sweep_at

        @local_cache.keep_if { |_name, entry| entry.fresh?(now) }
        @next_sweep_at = now + SWEEP_INTERVAL
      end

      # 只忽略损坏的条目。存储后端自身的异常由调用方处理。
      def read_cached_answer(answer, name, now)
        return unless answer.is_a?(Hash) && answer.size == ANSWER_FIELDS.size
        return unless context.eql?(answer.fetch("source"))

        expires_at = Time.iso8601(answer.fetch("expires_at"))
        return if expires_at <= now || Time.iso8601(answer.fetch("resolved_at")) >= expires_at
        return unless valid_payload?(answer, name)

        copy = ANSWER_FIELDS.to_h { |field| [field, deep_frozen_copy(answer.fetch(field))] }
        Entry.new(copy.freeze, expires_at)
      rescue KeyError, ArgumentError, TypeError, EncodingError
        nil
      end

      def valid_payload?(answer, name)
        status, addresses, error = answer.fetch_values("status", "addresses", "error")
        supported = DomainName.exact?(name)
        return supported && error.nil? && valid_addresses?(addresses) if status == "resolved"

        status == (supported ? "unresolved" : "unsupported") && addresses == [] && error.is_a?(String)
      end

      def valid_addresses?(addresses)
        return false unless addresses.is_a?(Array) && !addresses.empty?
        return false unless addresses.all? { |ip| ip.is_a?(String) && Resolv::IPv4::Regex.match?(ip) }

        addresses.each_cons(2).all? { |left, right| left < right }
      end

      # JSON 对象的键排序后再生成摘要。数组顺序（尤其是服务器优先级）原样保留。
      def deep_frozen_copy(value, depth = 0)
        raise ArgumentError, "DNS context is too deeply nested" if depth > MAX_JSON_DEPTH

        case value
        when Hash
          raise ArgumentError, "DNS context keys must be strings" unless value.keys.all?(String)

          value.keys.sort.to_h { |key| [key, deep_frozen_copy(value.fetch(key), depth + 1)] }.freeze
        when Array then value.map { |item| deep_frozen_copy(item, depth + 1) }.freeze
        when String then value.dup.freeze
        when Integer, Float, true, false, nil then value
        else raise ArgumentError, "Expected a JSON value in DNS context"
        end
      end
    end
    private_constant :Cache
  end
end
