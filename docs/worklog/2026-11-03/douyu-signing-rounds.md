# 斗鱼较高轮数签名修复

## 基线与范围

- 仓库：`cyocyo10/dart_simple_live`。基于 `dev` 的 `3a8d8810bc033daa803abbc634d22199b7b0c6b0`，独立分支 `fix/douyu-signing-rounds-20261103`；不合并、不发布 Release。
- `DouyuUtils.isEncryptionKeyUsable` 原来拒绝超过 16 轮的描述符，但后续 MD5 循环本身可以处理更大的正整数。拒绝发生在清晰度接口请求之前。
- 将上限调整为 4096，保留正数、必需字段、过期安全间隔和五分钟缓存限制。不调整账号 Cookie、设备 ID、播放接口或重试次数。
- 参考 [PureLive 的有界签名修复 b1dea4c](https://github.com/wzgrx/PureLive/commit/b1dea4c60418834430e0860147b953b446dcb19d)。仅移植轮数边界思路，未引入其 TV、UI 或发布改动。
- 应用版本通过 `python3 tool/app_version.py --set 1.14.2+11403` 同步。

## 验证

- `python3 -m unittest discover -s tool/tests -v`：18 项通过。
- `python3 tool/app_version.py`：通过，版本 1.14.2+11403。
- `git diff --check`：通过。
- 在既有 `migration_core_offline_test.dart` 中新增 4 组回归，覆盖 1/16/17/1000/4096 轮、字符串轮数、无效与超限轮数、缺失字段、过期保护、普通和特殊签名、缓存、清晰度及选定播放地址。中间 secret 和特殊 auth 由独立 Python hashlib 生成。
- 本地初始环境未安装 Dart/Flutter；Dart 回归与 Android 构建结果以该修复 SHA 的实际 CI 结果为准，不将已编写测试表述为已通过。

## 验收边界

本次修复一个可直接从代码证实的拒绝条件。尚无用户受影响账号的脱敏响应或真机日志，不能据此保证所有“读取清晰度失败”都由这个原因造成。最终仍需在受影响直播间检查匿名/登录状态、清晰度列表及播放。测试数据均为合成值，不含真实 Cookie 或账号资料。
