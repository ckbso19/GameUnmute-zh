# 游戏静音解锁（GameUnmute-zh）

静音开关开启时让游戏音频照常播放。按 Apelin 的 tweak 规范以纯 Objective-C 编写
（`MSHookMessageEx`，不用 Theos/Logos）。

## 下载与安装（Beta）

到 [Releases](https://github.com/ckbso19/GameUnmute-zh/releases) 下载对应包：

- **roothide（隐根）**：`com.ckbso19.gameunmute_<版本>_roothide-arm64e.deb`
- **rootless（无根）**：`com.ckbso19.gameunmute_<版本>_rootless-arm64.deb`

用包管理器（Sileo / Zebra / Irisin 等）安装，依赖 `mobilesubstrate`、`preferenceloader`。
安装后进入「设置 ▸ 游戏静音解锁」。iOS 16 及以上。

**单独注入（不装包）**：从 [Releases](https://github.com/ckbso19/GameUnmute-zh/releases)
下载 `GameUnmute-inject.dylib`（也可从仓库里取
[inject/GameUnmute-inject.dylib](https://github.com/ckbso19/GameUnmute-zh/raw/main/inject/GameUnmute-inject.dylib)；
arm64 + arm64e，始终启用、无设置页），用 TrollFools 等注入工具只注入到目标游戏
（请使用新版 TrollFools）。

遇到问题请到 [Issues](https://github.com/ckbso19/GameUnmute-zh/issues) 反馈，附上设备型号、iOS 版本、越狱环境和相关游戏的 bundle id。

## 免责声明

本插件仅改写本机音频会话类别，让静音模式下游戏音频照常播放，不修改游戏数据与逻辑。
但插件需要注入应用进程并 hook 系统方法，可能被部分游戏的反作弊系统检测到，从而带来账号风险，
请自行评估并谨慎用于竞技类在线游戏。使用本插件产生的任何后果由使用者自行承担。

## 许可

本仓库代码以 MIT 许可证发布，见 [LICENSE](LICENSE)。

## 原理

iOS 在静音开关（或控制中心静音模式）打开时，只会静音 `AVAudioSession` 类别为
`Ambient` 或 `SoloAmbient` 的应用；游戏几乎都用这两类，所以静音模式下没声音。

`Playback` 是系统专门留给媒体（音乐、视频）的类别，静音开关不会关掉它。
本 tweak hook `AVAudioSession` 的四个 category setter，把 `Ambient` /
`SoloAmbient` 改写为 `Playback`，并叠加 `AVAudioSessionCategoryOptionMixWithOthers`
（否则 `Playback` 会抢走后台音乐）；其他类别（`PlayAndRecord`、`Record` 等）原样保留。

## 注入范围

过滤器使用：

```
Filter.Classes = [UIApplication]
```

只要进程里有 `UIApplication` 类（所有 UIKit 应用/游戏）就会被注入。

## 生效范围

设置里「对哪些应用生效」（preference key `mode`）三选一：

| 值 | 行为 |
|---|---|
| `games`（默认） | 只对识别出的游戏生效。识别结果存在 `games` 数组里，由设置进程扫描 `LSApplicationWorkspace` 写入。 |
| `whitelist` | 只有你在应用列表里手动打开的应用生效（侧载游戏用这个）。 |
| `all` | 全部应用生效。 |

游戏识别信号（任一命中）：`appTags` 含 `game`；`applicationCategoryType` 含
`games`；`iTunesMetadata` 的 `genreId` 为 `6014` 或 `7001`–`7019`、或 `genres`
含 `Games`；bundle Info.plist 的 `LSApplicationCategoryType` 含 `games`。
**侧载 IPA（TrollStore / LiveContainer / Esign）通常一条都不满足** —— 这正是
白名单模式存在的理由。

`apps` 字典里对某个 bundle id 的显式 `YES`/`NO` 在任何模式下都优先于上述规则。

tweak 进程内不调用 LaunchServices：它只读 `enabled` / `mode` / `apps` / `games`
四个偏好键。`games` 为空时（用户还没打开过设置）按「开启」处理，避免开关完全没反应。

## 设置界面

设置 ▸ 游戏静音解锁（PreferenceLoader 入口）：

- 分组「静音模式游戏音频」+ 开关「启用静音解锁」（`enabled`，默认开）
- 分组「生效范围」+ `PSLinkListCell` 选「仅游戏 / 仅白名单 / 全部应用」（`mode`）
- 分组「应用列表」+ `PSLinkCell` → `GameUnmuteAppListController`

应用列表页（`GameUnmuteAppListController`）**不是** `PSListController`，而是
`PSViewController` 子类 + 自建 `UITableView`：

- 顶部 `UISearchBar`，占位符「搜索应用」，带「游戏 / 全部」scope 段。
- 每行：应用图标（`+[UIImage _applicationIconImageForBundleIdentifier:format:scale:]`，
  format 10 → 2 → 1 → 0 依次回退；都拿不到时读 bundle 里的 `AppIcon60x60@*.png`）
  + 应用名 + bundle id 副标题 + 右侧 `UISwitch`。
- 「游戏」scope 单分组；「全部」scope 分「游戏（默认生效）」和
  「其他应用（默认关闭，打开才生效）」两组。

根页面仍是 `PSListController` 子类。必须用
`class_getInstanceVariable([PSListController class], "_specifiers")` +
`object_getIvar`/`object_setIvar` 把 `loadSpecifiersFromPlistName:@"Root"` 的结果写进
真实 `_specifiers` ivar，否则页面只有返回按钮、其余一片黑。不要在本地的
`PSListController` 声明里加 ivar（布局假设比真实类小，子类 ivar 会与真实对象重叠）。

链接 Preferences 私有框架：`-F "$SDKROOT/System/Library/PrivateFrameworks"
-framework Preferences`（SDK 有 `Preferences.tbd` 存根；二进制在 dyld shared cache）。
安装后需重启设置应用才能看到新条目。

## 编译 / 使用

- 构建：`apelin_project_build`（工作区自有脚本 `apelin/build.sh`，见 `AGENTS.md`）。
- 安装：`apelin_package_install`。本 tweak 不注入 SpringBoard，不需要 respring。
  包依赖 `mobilesubstrate, preferenceloader`。
- 只注入某个游戏：把 `apelin/build.sh` 里的 `Classes/UIApplication` 换成
  `Bundles` + 那个游戏的 bundle id 重 build。

## 已知限制

- 若游戏从不调用任何一个 `setCategory:`（直接在 Info.plist / 启动参数里定类别），
  hook 不会被触发，此时无声可解——需要额外的 `setActive:` 兜底（未实现）。
- 进程一开始就播放、且系统在 hook 安装前已经激活会话的情况，仍可能被静音。

## 验证（设备实测）

1.2.19-beta2 记录：

- 构建成功；roothide 包安装成功。
- 加载：`icli` 进程日志出现 `ApelinLoaded ca991235-c98e-41dd-ba01-246bc5761a78`。
- 行为：`icli probe` 里 `setCategory:Ambient` 读回 `Playback`；`PlayAndRecord` 保持不变。
- 设置：入口、分组、开关、说明齐全，应用列表支持搜索与逐个开关。
