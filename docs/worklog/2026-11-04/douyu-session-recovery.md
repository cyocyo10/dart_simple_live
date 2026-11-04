# 斗鱼登录过期与取流恢复调查

## 结论和边界

用户确认此前交付的 Dart 1.14.2 仍失败，并进一步确认实际为 Cookie 过期。此反馈是本轮问题原因的依据；没有读取用户 Cookie，也没有在用户账号或原设备复现。初始调查发现的 DID、缓存并发与响应解析缺陷属于相邻代码问题，不能倒推它们就是本次原始故障。

本轮源码候选为 1.14.3+11404，未推送、未发布、未构建新客户端安装包。Windows AllLive 是另一代码线，此文不声称它已随 Dart 修复。

## 核对的参考版本

- Dart 原交付：`fix/douyu-signing-rounds-20261103`，`fdaf2b43c1f2037150aecd63b7f445220e683924`，仅放宽 4096 轮并新增回归。
- 用户 Pure fork 的版本标记为 3.1.18；原 fork 上游 [liuchuancong/pure_live](https://github.com/liuchuancong/pure_live) 的 master 为 `36cf04da2e7678e8155a67dc21ed4ba11e804367`，正式版 3.1.19。其斗鱼描述符仍限制 16 轮，不能把“同步原上游”当作轮数已修复。
- 独立参考项目 [wzgrx/PureLive](https://github.com/wzgrx/PureLive) 的 master 为 `eaa45fa95e2d83259f7a526b7ee97702f14f32f0`，正式版 5.6.3。10 月 24 日 [b1dea4c](https://github.com/wzgrx/PureLive/commit/b1dea4c60418834430e0860147b953b446dcb19d) 放宽轮数；10 月 31 日 [70304eaa](https://github.com/wzgrx/PureLive/commit/70304eaa1fb1243faa0ddb03e2ed43f742b44a9f) 增加房间级公开游客恢复。
- 该独立项目 [issue #135](https://github.com/wzgrx/PureLive/issues/135#issuecomment-6547985980) 明确保留原账号场景待验证，不能把上游修复或关闭其他问题当成本用户恢复的证据。
- AllLive 的 `master@bba0e2ae` 与 `fix/douyu-expiry-20261012@eed3dc0f` 都使用同一描述符加 MD5 方案，并仍限制 16 轮。用户日志匹配 `RequestPlayData → GetPlayQuality`，但不能由堆栈确定安装包 SHA。

## 已验证的诊断事实

- AllLive 把原异常包装为“斗鱼取流请求失败”；日志格式为 `Message,StackTrace`，NLog 4.7.12 默认不输出内层异常。因此给出的两条日志没有 HTTP、平台错误或签名校验原因。
- AllLive `CheckUpdate` 调用 Microsoft Store 更新 API，不参与斗鱼取流；不能用其 0x803FB112 认定斗鱼故障原因。
- 2026-11-04 16:49–17:03 UTC 的云端匿名公开探测中，描述符为 `enc_time=1`、`is_special=0`、约 600 秒有效期；63136、6979222、252140 当时返回 HTTP 200、API error 0 和 3–4 档。房间实时状态会变，曾成功的 36252 随后正常返回 -5（未开播）。
- 真实匿名请求仅把时间戳提前 1 小时会得到 HTTP 200、API error -9（时间戳错误），这是对时间校验的独立负例，不是用户时钟出错的证据。
- 原 1.14.2 的真实 Dart 匿名流程曾返回清晰度；候选也完成清晰度、选定档位和媒体地址解析。一次 HEAD 未完成；后续实际 HTTPS 流式 GET 返回 200、`video/x-flv`，读到首块 8185 字节。没有解码画面、长期播放或原机验收。

## 实现

1. 只对所有现存登录令牌都有可读 JWT `exp` 且均过期的情况明确判断过期。Opaque Cookie、坏 JWT、UID 或保存时长都不据此猜测过期。
2. 已知过期时使用独立游客身份。其他登录态遇到明确 API 拒绝、无流或无档位时，对当前房间有界尝试一次公开链路；只有真实媒体 URL 和可用档位同时成立才启用。网络/HTTP 403、轮数异常、签名到期或 -9 时间戳错误不触发静默游客降级。
3. 成功后标注游客画质；已知过期显示过期提示，其他情况只说“登录态取流失败”，不把任意接口拒绝都诊断为登录过期。保留保存的 Cookie；重新登录后自动退出旧游客状态。游客恢复不是登录成功或恢复账号高画质。
4. 游客恢复按房间隔离并有 64 项上限；五分钟后的元数据刷新重试登录。续播、媒体请求头和签名采用同一公开身份；账号更新、晚到响应和旧画质数据不得串用身份。
5. 修复登录 DID 被覆盖、同 DID 更新 token 后复用旧描述符及并发迟到覆盖缓存；保留 1–4096 轮限制。请求只发送必要的普通登录 Cookie，不携带 passport 续期专用 LTP0。
6. 兼容数字字符串和缺少档位列表但有真实流的响应。全部 CDN 失败保留安全原因。前端接受 `dy_auth` 和 `acf_jwt_token` 的现代登录格式，仍拒绝 UID-only 和空令牌。
7. 斗鱼签名/取流的详细日志仅包含固定阶段、HTTP/API 数值、轮数和剩余有效期，不输出 Cookie、DID、签名或响应原文。UI 显示安全阶段码，避免通用错误掩盖原因。

## 自动验证

- 旧 1.14.2 生产源码上运行同一个失效登录恢复 fixture：失败，复现原通用“取流请求失败”；候选通过。
- 首批 6 项身份/解析用例旧代码全失败，候选通过。
- 最终回归：`douyu_identity_quality_test.dart` 20 项、`douyu_expiry_recovery_test.dart` 9 项、既有 `migration_core_offline_test.dart` 15 项，合计 44 项通过。
- 受影响 6 个 core 源码/测试文件静态分析无问题。
- App 纯 Dart 登录检查 22 项通过；迁移/域名边界/登录检测检查通过。
- 版本一致性通过；发布工具 Python 18 项通过；差异空白检查通过。

使用官方 Dart 3.10.8。标准 `dart test` 在无 clang 的本环境被未改动的 `dart_quickjs` 原生构建钩子阻断；离线测试通过同一 test 包的 VM 入口执行，使用实际生产 Dart 源码及 Dio fixture，不是算法替代实现。未验证 QuickJS 原生部分。

本环境无 Flutter SDK/Android SDK/Windows 构建环境，未运行完整 Flutter UI 测试、全应用 analyze 或平台构建。涉及的提示和游客标签没有原生界面验收。没有用未获授权的远端推送触发 CI。
