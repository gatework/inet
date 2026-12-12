# frozen_string_literal: true

module Inet
  # 域名表达式只支持完整名称或最左侧标签通配，不使用子串匹配。
  module DomainName
    module_function

    def normalize(value)
      text = value.to_s
      return text.dup unless text.encoding.ascii_compatible?

      name = text.downcase(:ascii)
      # 一个尾点表示根域；多个尾点是空标签，跨层重复归一化也不能把它变成合法名称。
      name.end_with?("..") ? name : name.delete_suffix(".")
    end

    def exact?(value) = valid_name?(normalize(value))

    def wildcard?(value) = valid_wildcard?(normalize(value))

    def matches?(expression, domain)
      pattern = normalize(expression)
      name = normalize(domain)
      return false unless valid_name?(name)

      pattern == name || (valid_wildcard?(pattern) && name.end_with?(pattern.delete_prefix("*")))
    end

    def valid_name?(name)
      name.ascii_only? && name.bytesize <= 253 && name.include?(".") &&
        name.split(".", -1).all? { |label| /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/.match?(label) }
    end

    def valid_wildcard?(name)
      name.ascii_only? && name.start_with?("*.") && valid_name?(name.delete_prefix("*."))
    end
    private_class_method :valid_name?, :valid_wildcard?
  end
end
