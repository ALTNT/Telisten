# Telisten iOS 个人版安装与自动续签手册

[renew-ios.py](renew-ios.py) 在 Mac 上管理多台已配对的 iPhone。以下命令均在项目根目录运行，以 AL14 为例。设备名含空格时用双引号括起来，例如 `./Scripts/renew-ios.py check "My iPhone"`。

## 常用命令速查

| 想做什么               | 命令                                         | 执行效果                                               |
| ---------------------- | -------------------------------------------- | ------------------------------------------------------ |
| 查到期时间和最近结果   | `./Scripts/renew-ios.py status`            | 只读本地记录，无需手机在线                             |
| 检查手机连接           | `./Scripts/renew-ios.py check AL14`        | 读取锁屏状态，不编译、不安装                           |
| 首次安装或立即更新代码 | `./Scripts/renew-ios.py install AL14`      | 立即构建并安装，成功后绑定这台手机                     |
| 开启后台续签           | `./Scripts/renew-ios.py enable`            | 注册任务并立即检查一次，符合条件时会安装               |
| 手动检查续签           | `./Scripts/renew-ios.py renew`             | 逐台检查，处理首次同步和剩余有效期不超过 48 小时的设备 |
| 测试通知               | `./Scripts/renew-ios.py test-notification` | 只在 Mac 上发一条测试通知                              |
| 停用后台续签           | `./Scripts/renew-ios.py disable`           | 移除定时任务，保留应用、记录和日志                     |

**已经启用时，平常只需查看 `status`。** 想确认无线连接时用 `check`。已有到期记录的手机在续签窗口之外会直接跳过。

## 选择构建方式

日常使用在 Xcode 中选择 **Telisten-Personal → 自己的 iPhone → ⌘R**。这一步只安装一次，不会启用定时任务。想让 Mac 定期续签，请按下文执行脚本。

| 入口                          | 运行配置 | iOS Bundle ID           | 用途                                         |
| ----------------------------- | -------- | ----------------------- | -------------------------------------------- |
| Telisten-iOS → Run           | Debug    | `com.telisten.player` | 开发调试                                     |
| Telisten-Personal → Run      | Personal | `com.telisten.player` | 开启 Swift `-O` 和整模块优化，不挂载调试器 |
| 常规 Archive                  | Release  | `com.telisten.player` | 保留完整权限，需要支持这些权限的签名         |
| `Scripts/build-ios-tipa.sh` | Release  | `ad.neko.player`      | 旧手机 TrollStore 覆盖更新                   |

Personal 与 Debug 使用同一团队时覆盖同一个 App，共用本机数据和默认钥匙串组。不要先卸载。两者均不申请 Siri 和 Wi-Fi 名称读取权限。Mac 通过 Xcode 连接 iPhone，不需要 App 读取 Wi-Fi 名称。

## 首次设置

1. 在 Mac 上运行完整版 Xcode，登录 Apple 账户。确认 `Telisten-iOS` 目标使用自动签名，并选择自己的 Personal Team。项目命令行工具需指向同一份 Xcode，可用 `xcode-select -p` 检查。
2. 按 [项目构建说明](../README.md#build) 填好本地 Telegram 凭据，执行 `./Scripts/generate-local-config.sh`。如 Xcode 要求确认包或宏，先在 Xcode 中处理。脚本不保存 Apple 账户密码。
3. 首次用 USB 连接、解锁并信任 Mac，按提示开启开发者模式。打开 Xcode 的 **Window → Devices and Simulators**，等设备完成配对和开发准备。确认网络连接已启用。设备名重复时使用此处的 **Identifier**。
4. 在项目根目录运行以下命令。将 `AL14` 换成自己的设备名或 UDID。先用 USB 检查一次，再拔线，在同一局域网下重复检查。出现 `iPhone reachable` 才表示无线连接可用。

```sh
./Scripts/renew-ios.py check AL14
```

## 示例一 · 首次安装并启用

```sh
./Scripts/renew-ios.py install AL14 && ./Scripts/renew-ios.py enable
./Scripts/renew-ios.py status
```

- `install` 会立即编译并覆盖安装 Personal 版。首次成功安装后，它会在 Mac 上记录这台设备的 UDID、签名团队和包内描述文件的实际到期时间。第一台手机需要执行一次。后续安装其他手机会追加记录，同一 UDID 只更新自己的记录。
- `enable` 注册当前 macOS 用户的 LaunchAgent，在加载时和此后约每小时检查一次。Mac 需要处于用户已登录且唤醒的状态。无需一直打开 Xcode。睡眠可能推迟检查。
- 已记录到期时间的设备剩余时间超过 48 小时时跳过该设备。进入续签窗口后，通过 Xcode 查找原设备，支持 USB 和 Wi-Fi。仅当设备可达、目标 App 仍在时才尝试构建。手机离线、安装被锁屏阻止、签名失败或新描述文件未延长有效期时，不更新成功记录，下次检查再试。
- 脚本使用 `xcodebuild -allowProvisioningUpdates` 和 Xcode 已登录的账户管理签名。已有到期记录时，只有签名团队、设备和应用标识匹配且新有效期更晚，才会自动覆盖安装。安装可能打断播放，不会自动启动 App。
- **每次构建使用此工作目录的当前源码，包括未提交的改动。** 长期开发时建议使用独立的稳定工作副本，或开发期间暂停任务。在 Xcode 手动覆盖安装后，脚本记录不会自动更新，可再次运行 `install` 对齐。切换目录前先 `disable`，在新目录重新安装并启用。

## 校园网可选设置 · 通过 Tailscale 连接已配对的 iPhone

先完成上面的首次安装。Mac 和 iPhone 都要连接 Tailscale，手机保持 Wi-Fi 在线。首次采集时两台设备需处在能互相发现的局域网。拔掉 USB，解锁手机，运行以下命令，记下目标手机对应的 `Add` 行最后一列 UUID，按 Ctrl+C 退出。

```sh
dns-sd -B _remotepairing._tcp local.
```

同一 UUID 在不同接口出现多次只算一个实例。用以下命令查看每个实例的主机名，例如 `AL12.local.`。广播 UUID 可能变化，请以本次解析结果为准。

```sh
dns-sd -t 3 -L "替换为本次看到的UUID" _remotepairing._tcp local.
```

将下面的 UUID 和地址替换为同一台 iPhone 的实际值。核对 `capture` 输出的主机名和设备编号末六位。重新采集会关闭原回退配置，需再次执行 `enable`。

```sh
./Scripts/ios_bridge.py capture "替换为手机的UUID" --device AL14
./Scripts/ios_bridge.py enable "替换为手机的Tailscale地址" --device AL14
```

切到校园网后执行 `./Scripts/renew-ios.py check AL14`。先看到 `Trying Tailscale`，最后看到 `iPhone reachable`，才说明此次通过回退流程读到了锁屏状态。只有后一句表示直连已经成功。此检查不会安装应用。

- `check`、`install` 和`renew` 都优先直连。启用桥接和回退连接时，脚本会尝试通过 `tailscale ping` 预热，最多等待 6 秒。即使预热失败或没有安装命令行工具，也会继续测试手机的配对端口。已启用的后台任务无需重新注册。用 `./Scripts/ios_bridge.py disable --device AL14` 关闭回退，保留普通自动续签。
- 每台设备单独采集，给 AL12 配置时将上述 AL14 换成 AL12，并使用 AL12 自己的 UUID 和地址。多设备时必须指定 `--device`。旧版桥接文件保留，新文件按 UDID 分开存放。脚本在 Mac 回环接口上临时发布 Bonjour 记录，通过系统自带的 `lsof` 核对连接来自 `remotepairingd`，再将配对和隧道 TCP 连接转发到手机。命令结束时退出桥接，无需常驻。
- 这是实验性功能。脚本根据 macOS 的 `remotepairingd` 日志和手机连续分配端口的行为重试。系统日志不可读、系统升级后格式变化、端口跳变或手机休眠都可能导致失败。出现 `RemotePairing TCP ... unreachable` 时，先检查两端 Tailscale、访问规则和手机 Wi-Fi。手机重启或重新配对后，如服务端口或身份变化，请在同一局域网重新采集并启用。

## 示例二 · 看懂到期时间，确认续签是否成功

运行 `./Scripts/renew-ios.py status`，可能看到以下输出（示例已隐去设备和团队信息）。

```text
Hourly job: loaded
Device AL14 …XXXXXX Team: XXXXXXXXXX Last installed profile expires: 2027-01-05T01:22:10+09:00
Tailscale: enabled
Last renewal check: 2026-12-29T11:40:32+09:00 未到续签时间，已跳过。
Log: /Users/…/Library/Application Support/Telisten/Personal/renew.log
```

- `loaded` 表示定时任务已加载。手机是否在线需要另用 `check` 判断。
- 按示例中的日本时间，1 月 5 日 01:22:10 到期，1 月 3 日 01:22:10 起进入续签窗口。任务在进入窗口后的下一次检查时尝试续签。
- **对比前后的 `Last installed profile expires`，日期延后才表示有效期延长。** 这是脚本上次成功安装的包的到期时间，无法反映随后通过 Xcode 手动安装的版本。
- `Last renewal check` 显示最近一次手动或自动 `renew` 的结果。首次检查前可能没有这一行。

## 示例三 · 更新源码、换手机或暂停任务

**刚改完代码，想立即安装新版**。确认当前源码适合日常使用后运行以下命令。已启用后台任务时无需再次执行 `enable`。

```sh
./Scripts/renew-ios.py install AL14
./Scripts/renew-ios.py status
```

**同时管理 AL14 和 AL12**。如果 AL12 已经用 Xcode 安装，并且和 AL14 使用同一签名团队，可根据已有配对记录登记，登记时允许离线。

```sh
./Scripts/renew-ios.py track AL12
./Scripts/renew-ios.py status
```

- `pending first sync` 表示还没有这台手机的到期记录。下次检查会尝试连接，确认手机仍有 Telisten 后构建、校验并覆盖安装一次，无需等到 48 小时窗口。首次同步可能中断播放，也无法比较旧签名期限。之后按每台设备的实际到期时间检查。重复登记不会重置期限。
- 一个后台任务依次检查所有设备，失败会单独记录并继续检查下一台。任一失败时整轮返回非零退出码。通知按设备分别限频。已开启自动续签时无需重新启用。
- 仅停止管理 AL12 可运行 `./Scripts/renew-ios.py untrack AL12`，这会移除该机的续签记录，保留手机应用和桥接配置。`disable` 会暂停所有手机和本机 Mac 的续签。设备同名时使用完整 UDID。

**临时暂停后恢复**。开发前执行 `./Scripts/renew-ios.py disable`。回到稳定版本后执行 `./Scripts/renew-ios.py enable`。安装记录仍在且设备未变时无需重新安装。

## 本机 macOS 版自动续签

同一个任务会自动检查 `/Applications/Telisten.app` 的个人团队描述文件。已有任务无需重新启用。仅安装 Mac 版时也可执行 `./Scripts/renew-ios.py enable`。用 `./Scripts/renew-ios.py status` 查看实际到期时间，`renew` 会同时检查 Mac 和已登记的 iPhone。

剩余时间不超过 48 小时时，请用 ⌘Q 退出 Telisten。应用运行中会通知并推迟到下次检查，不会强制退出。任务优先使用本机已有、有效期更长且匹配此 Mac、团队和钥匙串权限的描述文件。找不到时会运行 `build-macos-dmg.sh` 尝试让 Xcode 更新描述文件，跳过 DMG 打包。此步骤需要原构建环境和网络，日志见同一记录目录下的 `mac-refresh.log`。Xcode 可能继续使用旧文件，此时保留原应用并在下一轮重试。

任务只重签已安装版本的副本，校验签名、权限和有效期后原子替换，不安装当前源码构建出的版本。应用已删除时会跳过。Mac 续签失败不影响后续手机检查。

## 后台名称和通知

在“系统设置 → 通用 → 登录项”的后台项目中查找 **Telisten iOS Renewal**。这是本项目的本地脚本，系统可能仍标注“来自身份不明的开发者”。旧版若显示为 `python3`，在项目根目录依次执行 `./Scripts/renew-ios.py disable` 和 `./Scripts/renew-ios.py enable` 即可更新入口，无需重新安装手机 App。

Mac 会在启用任务、续签成功或失败时发出通知。成功通知包含新的到期时间；同类失败连续发生时每 12 小时最多提醒一次。未到期的例行检查不会弹窗。手动执行 `renew` 也遵循相同规则。通知失败不影响续签。

运行 `./Scripts/renew-ios.py test-notification` 可单独测试通知，不会构建或安装。若没有看到横幅，在“系统设置 → 通知”中检查“脚本编辑器”（Script Editor）的通知权限和横幅样式，并检查专注模式。脚本由系统的 `osascript` 发送通知，横幅标题为“Telisten · 自动续签”。

## 查看后台日志

```sh
tail -n 40 "$HOME/Library/Application Support/Telisten/Personal/renew.log"
tail -f "$HOME/Library/Application Support/Telisten/Personal/renew.log"  # 实时查看，按 Ctrl+C 退出
```

任务文件位于 `~/Library/LaunchAgents/com.telisten.player.personal-renewal.plist`。记录和日志位于 `~/Library/Application Support/Telisten/Personal/`，不进入项目仓库。

## 续签未成功时

- **`No recorded install`**。先执行 `install AL14`。仅通过 Xcode 安装不会生成脚本记录。
- **`LaunchAgent already exists`**。先看 `status`。若已加载，无需重复启用。若显示未加载，先 `disable` 再 `enable`。
- **`Telisten is not installed`**。自动任务不会重新安装已删除的应用。确认需要恢复时手动执行 `install AL14`。
- **Xcode 复用旧描述文件**。免费描述文件的有效期从签发时起算，重新编译不一定延长有效期。脚本会重试，不能保证到期前一定续上。若临近到期仍失败，请用 Xcode 检查 Accounts、Signing & Capabilities、开发证书和钥匙串授权。修复后运行 `install`，再看 `status` 的日期是否延后。无需删除旧 App 或全局描述文件。参见 [Apple Personal Team 限制](https://developer.apple.com/help/account/basics/about-your-developer-account)。
- **终端成功，定时任务失败**。检查 macOS 登录项中的后台运行权限、日志、项目目录访问权限及钥匙串弹窗。若换了 Xcode 或项目路径，请重新启用任务。

## 使用LiveContainer安装

编译并安装：

./Scripts/install-livecontainer.py AL14

跳过编译，直接安装已有 IPA：

./Scripts/install-livecontainer.py AL14 --skip-build

无需连接 Xcode，扫码安装：

./Scripts/install-livecontainer.py --qr --skip-build
