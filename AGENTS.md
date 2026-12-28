# GameUnmute 汉化适配（Strawberry）

一个 Apelin **workspace**（`kind: workspace`），通过自己的外部构建脚本
`apelin/build.sh` 构建，由 `apelin_project_build` 运行。

## 构建

`apelin-project.json` 声明：

```json
"external": { "script": "apelin/build.sh", "interpreter": "sh", "arguments": [] }
```

`apelin/build.sh` 做的事（遵守 `apelin-external-build` 规范）：

1. 读取构建注入的环境变量：`APELIN_PACKAGE_DIR`、`APELIN_PROJECT_ROOT`、
   `APELIN_BOOTSTRAP`、`APELIN_ARCHITECTURE`、`APELIN_BUILD_ID`、`APELIN_PREFIX`。
   缺任意一个就 `set -eu` 退出，不会误写 `/`。
2. roothide 编 `arm64e`；rootless 编 `arm64` + `arm64e` 再 `lipo`。
   `clang -c Sources/GameUnmute.m -arch … -fobjc-arc -DAPELIN_BUILD_ID=…`
3. 每个架构单独链接 `-dynamiclib -framework Foundation -framework AVFoundation`，
   `-Wl,-U,_MSHookMessageEx`（`MSHookMessageEx` 由进程内 ellekit 的
   libsubstrate 提供，设备上没有 substrate 头文件/链接库；符号留加载期解析，
   不用 `-undefined dynamic_lookup`）。
4. `ldid -S` 签名。
5. 偏差 bundle：`Sources/GameUnmutePrefs.m` 编成 `-bundle` 的
   `GameUnmutePrefs`，链接 `-framework Foundation -framework UIKit
   -F "${SDKROOT}/System/Library/PrivateFrameworks" -framework Preferences`
   （Preferences 是 dyld shared cache 里的私有框架，SDK 有 tbd 存根）。
   放进 `$APELIN_PREFIX/Library/PreferenceBundles/GameUnmutePrefs.bundle/`
   （可执行 + `Resources/GameUnmutePrefs-Info.plist` → `Info.plist` +
   `Resources/Root.plist` + `icon.png` / `icon@2x.png` / `icon@3x.png`），并在
   `$APELIN_PREFIX/Library/PreferenceLoader/Preferences/GameUnmutePrefs.plist`
   放 PreferenceLoader 入口。
6. 布局：`$APELIN_PREFIX/Library/MobileSubstrate/DynamicLibraries/GameUnmute.dylib`
   和 `GameUnmute.plist`（过滤器：`Filter → Classes → ["UIApplication"]`）。
7. `DEBIAN/control`：`Package: com.ckbso19.gameunmute`，版本 `1.2.19-beta2`，
   `Depends: mobilesubstrate, preferenceloader`（`Architecture` 用
   `$APELIN_ARCHITECTURE`）。
8. `dpkg-deb -b --root-owner-group "$stage" "$APELIN_PACKAGE_DIR/"` 产出唯一 .deb。

## 生效范围模型

偏好域 `com.ckbso19.gameunmute` 有四个键：`enabled`（总开关，缺省开）、
`mode`（`games` / `whitelist` / `all`，缺省 `games`）、`apps`（bundle id →
bool 的显式覆盖）、`games`（自动识别的游戏 bundle id 数组）。

- tweak 端（`GameUnmute.m`）**不碰 LaunchServices**，只读这四个键。
  `gmShouldUnmute()` 顺序：总开关 → `apps` 显式覆盖 → `mode` 分支；
  `games` 数组为空时按开启处理（避免开关没反应）。
- 识别与写 `games` 只发生在设置进程（`GameUnmutePrefs.m`）：
  根页 `viewDidLoad` 和列表页 `loadApps` 各扫一次 `LSApplicationWorkspace`。
  信号：`appTags` 含 `game`、`applicationCategoryType` 含 `games`、
  `iTunesMetadata.genreId` 为 6014/7001–7019 或 `genres` 含 `Games`、
  bundle Info.plist 的 `LSApplicationCategoryType` 含 `games`。
  侧载 IPA 通常全不命中 → 用白名单模式手动打开。
- 改写类别时同时叠加 `AVAudioSessionCategoryOptionMixWithOthers`，否则
  `Playback` 会抢断后台音乐。

## 应用列表页

`GameUnmuteAppListController` 是 `PSViewController` 子类（**不是**
`PSListController`），自建 `UITableView` + `UISearchBar`（scope「游戏/全部」）：

- 每行 `GameUnmuteAppCell`（subtitle 样式）：图标 + 名称 + bundle id + `UISwitch`。
- 图标：`+[UIImage _applicationIconImageForBundleIdentifier:format:scale:]`
  format 10→2→1→0 依次回退；全失败时读 bundle 内
  `AppIcon60x60@3x/@2x/.png`、`Icon@3x/@2x/.png`。
- 开关写入 `apps` 字典，任何模式下都优先。
- `loadView` 自己建 view，不调用 `[super loadView]`（`PSViewController`
  默认 view 行为不可靠）。

## 本地编译验证（不必等设备）

工作区 `.toolchain/` 里有 clang 18 + iPhoneOS SDK，可直接本机做语法/链接检查：

```
clang -c Sources/GameUnmutePrefs.m -target arm64-apple-ios16.0 \
  -isysroot <sdk> -fobjc-arc -Wall
clang -dynamiclib ... -fuse-ld=<bin>/ld64.lld.exe -Wl,-platform_version,ios,16.0,16.5
```

`-platform_version` 必须显式给，否则 `ld64.lld` 报 `must specify -platform_version`。
本机没有 `ldid` / `dpkg-deb`，签名与打包仍需 `apelin_project_build`。

## 已验证

- `apelin_project_build` 成功，无警告；`apelin_package_install` 成功。
- 加载确认：`icli log syslog --subsystem com.ckbso19.gameunmute` 在
  星露谷物语（进程名 `ipa.store`）和 `icli` 进程里都抓到
  `ApelinLoaded <buildID>`。
- 行为确认：`icli probe tools/probe_category.js`（在已注入的 icli 进程）里
  `setCategory:AVAudioSessionCategoryAmbient` 后读回
  `AVAudioSessionCategoryPlayback`；`setCategory:AVAudioSessionCategoryPlayAndRecord`
  后读回保持 `PlayAndRecord`。
- 设置界面确认：设置里出现「游戏静音解锁」入口；点进去显示
  「静音模式游戏音频」分组、「启用静音解锁」开关、说明文字；点开关后
  偏好域 `com.ckbso19.gameunmute` 的 `enabled` 在 `true`/`false` 间切换；
  `enabled=false` 时 `icli probe` 里 `setCategory:Ambient` 读回
  `Ambient`（不改写），`enabled=true` 时读回 `Playback`。

## 设置界面（踩过的坑）

- `PSListController` 的表格渲染读的是它自己的 `_specifiers` ivar。子类
  `-specifiers` 只返回数组而不把它写进该 ivar → 页面只有返回按钮、一片黑。
  用 `class_getInstanceVariable([PSListController class], "_specifiers")` +
  `object_getIvar/object_setIvar` 读写（ARC 下不能直接 cast 指针）。
- 不要在本地的 `@interface PSListController : UIViewController` 里声明 ivar：
  真实类 ivar 更大，子类 ivar 会与真实对象重叠；也不要在该类上重复声明真实
  已有的 ivar（编译期偏移按你假的设计，运行时错位）。
- Preferences 二进制在 dyld shared cache，文件系统里没有，链接用
  `-F "$SDKROOT/System/Library/PrivateFrameworks" -framework Preferences`。
  在 icli 里探测可用 `NSBundle.bundleWithPath_("/System/Library/PrivateFrameworks/Preferences.framework").load()`
  （不需要 dlopen）；也可用它加载
  `/var/containers/Bundle/Application/.jbroot-…/Library/PreferenceBundles/GameUnmutePrefs.bundle`
  后实例化控制器调用 `specifiers` 验证。
- `icli app frontmost` 与 `icli ui tree` 要放在同一次 shell_run 里（Apelin
  很快抢回前台）；点条目后用 `icli ui tap <标签>` 或 `icli screen tap x y`
  （坐标取 `icli ui tree --human` 里的 frame 中心）。若此时前台已变，tap 报
  `element not found`。
- 重启设置（`icli app kill --force com.apple.Preferences` 后再 `icli app launch`）
  才会读到新装的偏好 bundle / 新条目。

## 测试技巧（跨 shell 后台会被杀）

`shell_run` 的 `nohup ... &` 后台进程在 shell_run 返回后会被回收。要用
“启动某个 App 并同时抓它启动瞬间的日志”，在同一次 shell_run 里并发：

```sh
(sleep 2; icli app launch <bundle id> >/dev/null 2>&1) &
icli log syslog --seconds 10 --subsystem com.ckbso19.gameunmute
```

## 应用列表页卡顿修复（1.2.13）

- 旧实现 `rowsForSection:` 在每次 `reloadData` 的 `numberOfRows` / `cellForRow`
  里重新遍历 `allRows` 并逐行 `mutableCopy` 字典 → 切换「游戏/全部」明显卡顿。
  现在 `rebuildSectionRows` 只在 scope、搜索词或数据变化时调用一次，把分区行
  `@{name,bundle,game,index}` 缓存在 `sectionRows`；数据源只查缓存。
- `textDidChange:` 和 `selectedScopeButtonIndexDidChange:` 必须调
  `rebuildSectionRows` 后再 `reloadData`，否则过滤/换 scope 不生效。
- 切换 scope 后不要再手动设 `contentOffset = -adjustedContentInset.top`：回调
  时刻该值会让列表顶部多出 80pt 空白；`endEditing:YES` 保留（收起键盘）。
- 偏好 `mode`/`apps` 在 cell 内缓存（`cachedMode`/`cachedApps`），
  `toggleChanged:` 写偏好后同步更新 `cachedApps`，避免复用 cell 状态回退。
- 已验证（1.2.13）：进入页面不弹键盘；「游戏/全部」来回切换列表正确、顶部无
  空白；点击搜索框输入「阿里」在「全部」下只剩阿里云/阿里云盘，切 scope 时键盘
  自动收起。

## 应用列表切换掉帧修复（1.2.14）与独立注入构建解耦

- 设置页（`Sources/GameUnmutePrefs.m`）：
  - 「游戏 / 全部」两个 scope 的显示列表在 `loadApps` 时一次性建好（`gameDisplay` / `otherDisplay`），
    搜索词变化时才做过滤（`applySearchFilter`），scope 切换只调用 `updateSections` 换数组指针再 `reloadData`。
  - 应用图标改为后台串行队列异步加载（`iconQueue` + `requestIconForBundle:`），缓存未命中时先留空、
    加载完回填可见 cell；进入页面 0.6 秒后会预取游戏列表和前 40 个其他应用图标，切换「全部」时无同步图标查询。
  - `toggleChanged:` 通过关联对象读取当前行的 bundle id，不再依赖 `allRows` 索引；搜索框过滤在 scope 间保持一致。
  - `gmURLCache` 的读/重置加锁，支持后台线程读取 bundle 路径。
- 独立注入版（`tools/build_inject_dylib.sh`）与设置页完全解耦：
  - 脚本只编译 `Sources/GameUnmute.m` + `Sources/ApelinBootstrap.h`（`-DGM_STANDALONE=1`），不碰
    `GameUnmutePrefs.m` / `Resources`，因此只改设置页时无需重编注入 dylib；
  - 默认构建 ID `inject-1.2.14-tf`，可通过参数或 `GM_BUILD_ID` 覆盖；`--force` 强制重建；
  - 若音频源码未比 `dist/GameUnmute-inject.dylib` 新且 build ID 未变，脚本直接输出 `up-to-date` 并退出；
  - 用法：`sh tools/build_inject_dylib.sh [--force] [build-id]`（需要 shell 环境已有 clang/lipo/ldid）。
- 已验证（1.2.14）：设置页编译无警告；`apelin_project_build` 产出 `1.2.14`（arm64e）并安装成功；
  设置中「游戏/全部」切换行数正确（游戏 3 行，全部含其他应用分组）；搜索「阿里」在全部下仅剩阿里云/阿里云盘，
  游戏 scope 下为空列表；点击星露谷开关写入 `apps.store.ipa.stardewvalley` 并在再次点击后恢复；无崩溃报告。

## 其他

- `Sources/GameUnmute.m`：hook 逻辑（本地声明 `MSHookMessageEx`），构造函数
  打 `ApelinLoaded` 标记日志（`os_log`，subsystem 用包 ID）。
- `tools/probe_category.js`：行为验证脚本（`icli probe`）。
- `package.id` 为 `com.ckbso19.gameunmute`，偏好域为 `com.ckbso19.gameunmute`；显示名/描述已汉化。

## 独立注入 dylib 裁剪（1.2.19-beta2）

- `tools/build_inject_dylib.sh` 编译加 `-Os -Wall`，链接加 `-Wl,-dead_strip -Wl,-x`，
  不再传 substrate 的 `-Wl,-U`；产物 `dist/GameUnmute-inject.dylib` 同步一份到仓库
  `inject/GameUnmute-inject.dylib`（README 下载链接指向它）。
- `GameUnmute.m` 的 `#ifndef GM_STANDALONE` 把只属于设置/springboard 的代码排除：
  偏好读取（`gmCopyPrefValue`/`gmEnabled`/`gmShouldUnmute` 分支）、bundle id 查询、
  SpringBoard 亮度恢复、AudioSession C API hook（standalone 无 `MSHookFunction`，
  本来就装不上）。standalone 的 `gmEnabled`/`gmShouldUnmute` 恒为 YES。
- 裁剪后独立 dylib：arm64+arm64e，fat 约 184 KB，arm64e `__text` 约 4.7 KB，
  无常量/偏好/亮度相关未定义符号，无 substrate 未定义符号，ldid 签名正常。
- 行为验证：将 `Sources/GameUnmute.m` 以 `-DGM_STANDALONE=1` 编入测试可执行文件，
  `setCategory:Ambient` 读回 `Playback`，`PlayAndRecord` 保持不变。
  （shell_run 进程受沙盒限制不能 dlopen 外部 dylib 做直接加载测试。）
