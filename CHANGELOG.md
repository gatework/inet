# 更新记录

## 0.4.0

1. **地址与掩码**  校验集合类型及整个地址范围，避免生成负前缀。显式掩码不能覆盖非法前缀，`false` 不再等同于省略掩码。新增 `netmask_from_wildcard`，保留 `wildcard_mask` 别名。
2. **域名**  仅对 ASCII 字母转换大小写，非 ASCII 标签不会被匹配或用于查询等价的 ASCII 名称。
3. **DNS 查询**  允许第 8 跳 CNAME 后查询 A 记录。本地过期时先查共享缓存，按需清理旧记录。TTL 为零的结果不写入缓存。套接字错误按解析失败处理，传输接口的参数及返回结构错误改为抛出 `ArgumentError`，数字字符串 TTL 按十进制解析。
4. **发布校验**  保留准备阶段的发布决定，已确认发布的版本只回读校验。注册表状态矛盾或下载内容 SHA256 不一致时停止。
5. **DNS 缓存迁移**  改用 `dns-v2`，首次读取需要重新查询。嵌套对象的键顺序不影响命中，损坏条目按未命中处理。`context:` 必须使用字符串键及 JSON 值，显式 DNS 服务器必须是主机地址，参数不合法时抛出 `ArgumentError`。
6. **区间集合**  `member?(整数)` 现在按整数是否落入区间判断，非整数参数的旧行为已弃用，区间精确匹配请迁移到 `ranges.include?`。无块 `minmax` 返回整数端点，传入块时仍比较区间。`each.size` 返回段数，Marshal 格式保持不变。
7. **服务编码**  多位零协议在 `protocol_number` 和 `service` 中已弃用。本次保留旧结果并发出弃用警告。请勿直接把 `00/80` 替换为 `0/80`，后者匹配全部服务。下个不兼容版本将对多位零协议抛出 `ArgumentError`。非零编号仍按十进制转换。

## 0.3.0

1. **域名与 DNS**：从 algosec-rb 迁入 `Inet::DomainName` 和 `Inet::DnsResolver`，提供完整域名校验、左侧通配匹配、A/CNAME 解析与 TTL 缓存。
2. **通用上下文**：解析器以 `context:` 隔离调用方缓存，默认使用 `Time.now`，不依赖 ActiveSupport；声明所需标准库 gem 依赖。

## 0.2.0

1. **地址与服务运算**：从 algosec-rb 迁入 IPv4、IPv6 地址规范化、范围解析、CIDR 拆分、端口及协议服务编码，公共入口为 `Inet::IPAddr`、`Inet::IPv6`。
2. **区间集合**：提供不可变 `Inet::Set`，支持合并、交集、差集、包含、重叠、关系判断和 Marshal 持久化；无需 ActiveSupport 或其他运行时依赖。
3. **验证**：补充边界、非法输入、集合运算对照测试和真实 gem 隔离安装验证。

## 0.1.1

1. **自动发布**：接通 RubyGems Trusted Publishing，由 GitHub Actions 发布通过全部检查的同一份 gem，并提供对应的 GitHub Release 和 SHA256 校验文件。

## 0.1.0

1. **基础骨架**：提供可安装的 `inet` gem、`Inet` 命名空间和版本信息，要求 Ruby 3.4 及以上版本。
2. **自动发布**：更新版本号并推送 `main` 后，检查通过即可发布到 RubyGems 和 GitHub Releases。
