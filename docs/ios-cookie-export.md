# iOS Cookie 导出路径修复

## 确认的问题

排查基线为当前分支 `6588e38`（不是假定实机一定运行 `1a71df0`）。

- `getCookies` 直接写 `RootfsManager.dataPath/var/minis/offloads`，吞掉目录/写入错误后仍返回 `Stored env file`；同域秒级文件名会覆盖。
- 当前会话的 offloads 实际由 `MinisFsRouter` 按 guest `fs_context` 路由到会话持久目录。hook 路径**有意绕过全局 meta.db**，不能用补数据库登记代替正确的会话路径。
- 当前 iSH 的 hook `stat/fstat` 把权限合成为 0644；因此仅在宿主创建 0600 文件，仍无法通过 guest 权限验收。
- CLI 入口原先读取全局最近会话快照；并发会话下不能代表调用进程的所属会话。

以上是源码确定的问题；没有把这些事实当作旧实机二进制唯一故障原因的证明。

## 最小修复范围

`BrowserUseManager` 保留原有站点范围、关键词筛选、env 编码和摘要格式，改为捕获自身会话并使用 `MinisFsRouter`。`GuestCookieExport` 用 UUID 文件名、`openat(O_EXCL|O_NOFOLLOW, 0600)`、完整写入/同步/关闭，在返回路径前通过 `ISHExecutionCoordinator` 创建该会话的新 guest 进程，检查文件非空、权限/长度以及实际打开读取。目录根拒绝符号链接。不将 Cookie 内容传给任何进程参数或验证命令。

失败只返回 `session/directory/write/visibility/cleanup` 阶段；目录/写入异常和 shell 输出不向外透传。写入或验证失败会 unlink 本次独占创建的文件，不返回成功路径。无匹配字段仍沿用原有摘要且不创建文件。成功路径仍为 `/var/minis/offloads/env_cookies_*.sh`，调用者须使用实际返回值。

CLI 在 guest 线程捕获 `current->group->fs_context`，经 router 反查会话；没有有效所属会话时 Cookie 导出失败，不猜测其他会话。浏览器工具开关和已有权限门禁未修改。

`deps/patches/ish-hook-file-permissions.patch` 仅修正 hook 文件的 `stat/fstat` 权限读取；`fstat` 先判断 hook，避免把宿主 inode 误当作全局 fake inode。`deps/build_ish.sh` 自动应用补丁（已应用时识别；不匹配时停止），不修改 submodule pin。不读取或修改部署设备的 meta.db。

不修改小红书、CLI、skill、登录授权、签名标识或 App entitlement。

## 回归命令与验证边界

```sh
DEVELOPER_DIR=/Library/Developer/CommandLineTools \
  /Library/Developer/CommandLineTools/usr/bin/python3 scripts/test_guest_cookie_export.py
```

已通过三组隔离测试：

1. 编译真实导出实现：首字节写入前的 0600、独立宿主 shell round-trip、24 次同域并发不覆盖、目录/部分写入/可见性失败、错误脱敏、残留清理、错误会话视图、符号链接拒绝、大小/权限不符拒绝。
2. 提取真实 `getCookies` 方法，用 WebKit/iSH 替身验证精确/模糊/站点筛选、env 格式与引号转义、摘要不含值、无匹配不导出、无会话不假报成功。
3. 在临时目录应用/反向检查 iSH 补丁，编译执行实际 C hook 分支验证 stat/fstat 的 0600/0644/0755 和非 hook 路径回退；静态检查 CLI 捕获所属会话与工具开关。

这些是宿主回归测试，**不等于完整 WebKit + 真机 iSH 通过**。C fixture 没有运行完整内核。测试仅用合成字段，不读真实 Cookie jar，也不输出字段值。

2026-11-28 验证记录：上述三组测试全部通过，iSH arm64 库重新构建成功。隔离源码副本的 `build-for-testing` 两次均被当前 Xcode 27.2 对既有 `MemoryManagementView.swift:63` 的可用性检查阻塞（`buildLimitedAvailability` 要求 iOS 17.5，代码仅判断 iOS 17.0）。未为此改动无关界面或提高项目最低系统版本。已确认配对 iPhone 在线，但本次真机 XCTest 和安装均未完成，不能标为通过。

同日安装跟进：将记忆页面的 availability 判断移到 `ToolbarItem` 的 ViewBuilder 内，保留原有最低系统版本。完整应用构建和签名校验通过，已覆盖安装到配对 iPhone 并成功启动 `com.koon.minis`，保留原 App Group 和 development 推送配置。此次安装包含 Cookie 修复和 GPT-6.2 修改；上面的真机 Cookie XCTest 尚未执行，安装成功不代表该项验收已通过。

重建 iSH（旧缓存若引用已删除 SDK，先保留旧缓存并重新配置）：

```sh
bash deps/build_ish.sh release
```

必须链接重建后的 `deps/libs`；仅重新编译 Swift 而沿用旧库，会被 guest 0600 验证拒绝，不能验收为成功。

真机 XCTest 为 `GuestCookieExportISHTests`。在测试进程设置 `MINIS_COOKIE_EXPORT_ISH_TESTS=1`，使用已启动 iSH 的测试安装；默认跳过，不自动重置/启动 rootfs。它用 nonPersistent WKWebView 与保留的 `.invalid` 测试域（本地 HTML，无网络请求），以及临时会话文件验证：

- 真实 `getCookies` 返回路径由另一个 guest shell 打开、权限 0600、字段/header round-trip、无匹配不导出。
- 8 个并发导出各自由后续新 guest 进程读取，返回路径各异，另一会话不可见。

```sh
TEST_RUNNER_MINIS_COOKIE_EXPORT_ISH_TESTS=1 xcodebuild \
  -project src/ios/Minis.xcodeproj -scheme Minis -configuration Debug \
  -destination 'id=00008150-001259082142401C' \
  -only-testing:MinisTests/GuestCookieExportISHTests test
```

## 两入口实机验收

1. 在专用测试会话打开受控 HTTPS 测试页，仅设置 `minis_export_probe=ok`。不要登录真实服务或导出真实登录字段。
2. `browser_use` 调用 `get_cookies`，`keywords: "minis_export_probe"`、`fuzzy: false`。从摘要复制完整路径 P，不推测文件名。
3. 同一会话的下一条 shell 执行以下命令；只记录退出码、权限和大小，不 `cat`、不 `set -x`：

   ```sh
   P='粘贴实际返回的完整路径'
   test -s "$P" && stat -c '%a %s' "$P"
   ( . "$P" && test "$COOKIE_MINIS_EXPORT_PROBE" = ok )
   ```

4. 在该会话的 shell 用 `minis-browser-use --json '{"action":"get_cookies","keywords":"minis_export_probe","fuzzy":false}'` 再导出，记录返回 P2，用新 shell 验证。应为不同路径，P 内容仍对应第一次过滤结果。
5. 同域并发调用、不同关键词各导出一次，分别只通过 shell `test` 检查预期字段，不输出值。并行运行另一会话，确认其 shell 看不到 P/P2。
6. 查询不存在字段应只有无匹配摘要。目录创建、部分写入、guest 可见性错误由上述注入测试覆盖；不要破坏设备目录或数据库制造失败。

`xhs status` 不属于本修复的验收标准。宿主成功写文件、工具摘要成功、或第三方 CLI 自报认证成功，都不能替代 guest 打开返回路径的检查。
