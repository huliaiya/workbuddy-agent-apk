# 在 Linux 上构建 APK（CI / 本地对照）

本文件是 [`../README.md`](../README.md#从源码构建)「从源码构建」一节的 Linux 版本。
README 那套命令是 Windows/PowerShell 写的（`build_gateway.ps1`、`pack_dsh.ps1`），
在 Linux 上用本文件；两者产物路径、Gradle 参数完全一致。

- 网关交叉编译脚本：[`build_gateway.sh`](build_gateway.sh)
- CI 工作流：[`../.github/workflows/apk.yml`](../.github/workflows/apk.yml)

## 0. 先说清楚「仓库里没有什么」

仓库不含大体积二进制，`.gitignore` 明确排除：

| 被排除的产物 | 排除位置 | 谁生成 |
|---|---|---|
| `app/src/main/jniLibs/{arm64-v8a,x86_64}/libwb2api.so` | [`.gitignore:14`](../.gitignore#L14) | [`build_gateway.sh`](build_gateway.sh) |
| `app/src/main/jniLibs/arm64-v8a/libdshnode.so` 等 | [`.gitignore:14`](../.gitignore#L14) | [`dsh/pack_dsh.ps1`](dsh/pack_dsh.ps1) |
| `app/src/main/assets/payload-dsh.zip` | [`.gitignore:15`](../.gitignore#L15) | [`dsh/pack_dsh.ps1`](dsh/pack_dsh.ps1) |

所以**不能**直接 `./gradlew assembleRelease` 出可用的包：APK 能编出来，但里面没有网关可执行文件
（App 会在启动网关时显示「未找到网关可执行文件」，见
[`LocalGatewayManager.kt:137`](app/src/main/java/com/workbuddy2api/panel/gateway/LocalGatewayManager.kt#L137)）。
必须先在目标机/runner 上跑一次 `build_gateway.sh`。

## 1. 前置依赖

| 依赖 | 版本 | 说明 |
|---|---|---|
| JDK | 17 | AGP 8.7.3 / Gradle 8.10.2 要求；Kotlin `jvmTarget=17`（[`app/build.gradle.kts:38`](app/build.gradle.kts#L38)） |
| Android SDK | platform 35、build-tools 35.0.0 | `compileSdk=35`（[`app/build.gradle.kts:10`](app/build.gradle.kts#L10)） |
| Android NDK | r27.3（`27.3.13750724`） | 网关是 cgo 交叉编译，必须有 NDK 的 clang wrapper |
| Go | 1.22+ | 上游 `workbuddy2api-panel` 的 `go.mod` 声明 `go 1.22.5` |
| git | 任意 | 只在让脚本自动 clone 网关源码时需要 |

本机装一套（Debian/Ubuntu）：

```bash
sudo apt-get update && sudo apt-get install -y openjdk-17-jdk git unzip curl

# Go 1.22（版本按需替换）
curl -fsSL https://go.dev/dl/go1.22.12.linux-amd64.tar.gz | sudo tar -C /usr/local -xz
export PATH=/usr/local/go/bin:$PATH

# Android SDK 命令行工具 + 组件
export ANDROID_HOME="$HOME/Android/Sdk"
mkdir -p "$ANDROID_HOME/cmdline-tools" && cd "$ANDROID_HOME/cmdline-tools"
# 下载 commandlinetools-linux-*.zip 后解压成 latest/
sdkmanager --install "platforms;android-35" "build-tools;35.0.0" "platform-tools" "ndk;27.3.13750724"
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/27.3.13750724"
```

## 2. 本地 Linux 构建（4 步）

```bash
# 0) 在仓库根目录
cd workbuddy-fork

# 1) 交叉编译 Go 网关 → app/src/main/jniLibs/{arm64-v8a,x86_64}/libwb2api.so
bash android/build_gateway.sh
#    指定 NDK：        bash android/build_gateway.sh -n "$ANDROID_HOME/ndk/27.3.13750724"
#    用本地 Go 源码：  bash android/build_gateway.sh -s ../workbuddy2api-panel
#    与环境变量等价：  WORKBUDDY_PANEL_SRC=../workbuddy2api-panel bash android/build_gateway.sh
#    脚本会打印每个产物的 file 类型、字节数、sha256，以及 Go 源码的 rev（溯源用）

# 2)（可选）DSH 内核：只有 Windows/PowerShell 实现，见第 5 节「降级路径」
#    pwsh android/dsh/pack_dsh.ps1     # 需要 Windows 或 pwsh + Windows 风格路径可用

# 3) 打 APK（release 用 debug 签名，可直接安装）
chmod +x android/gradlew            # tarball 解压后常丢执行位
cd android && ./gradlew --no-daemon assembleRelease
# 产物：android/app/build/outputs/apk/release/app-release.apk

# 4) 自检 + 生成校验和
cd ..
APKSIGNER="${ANDROID_HOME}/build-tools/35.0.0/apksigner"
"$APKSIGNER" verify --print-certs android/app/build/outputs/apk/release/app-release.apk
sha256sum android/app/build/outputs/apk/release/app-release.apk
```

`build_gateway.sh` 的参数、查找顺序、退出码见 `bash android/build_gateway.sh -h`：

| 退出码 | 含义 |
|---|---|
| 0 | 成功 |
| 2 | 参数错误（未知参数 / 缺参数值 / API level 非法） |
| 3 | 环境缺失（NDK / Go / git / Go 源码目录不可用） |
| 4 | `go build` 失败 |
| 5 | 产物异常（空文件 / 不是 ELF） |

## 3. 本地步骤 ↔ CI 步骤对照

CI 全部逻辑在 [`../.github/workflows/apk.yml`](../.github/workflows/apk.yml)，无 secrets 也能跑通（tag 触发时才写 Release）。

| 本地命令 | CI 里对应的 step | 备注 |
|---|---|---|
| 装 JDK 17 | `安装 JDK 17（temurin）`（`actions/setup-java@v4`，带 gradle 缓存） | temurin 17 |
| 装 Go 1.22 | `安装 Go 1.22.x`（`actions/setup-go@v5`） | `cache: true` 在无 `go.sum` 时会告警跳过，见排查表 |
| 装 SDK/NDK | `准备 Android SDK 命令行工具` + `安装 SDK 组件（platform 35 / build-tools 35 / NDK r27）` | 用 `android-actions/setup-android@v3` + 显式 `sdkmanager`，不依赖镜像预装版本 |
| （无） | `校验工具链版本（早失败点）` | 提前验证 NDK clang wrapper 存在 |
| `bash android/build_gateway.sh` | `交叉编译 Go 网关 → jniLibs` | CI 里不传参数：NDK 走 `ANDROID_NDK_HOME`，Go 源码自动 clone |
| `pwsh android/dsh/pack_dsh.ps1` | **无（默认关闭）** | 见工作流里的注释块与本文第 5 节 |
| `chmod +x android/gradlew` | `构建 release APK` 的第一步 | |
| `cd android && ./gradlew --no-daemon assembleRelease` | `构建 release APK` | |
| `apksigner verify --print-certs` | `校验 APK 签名（apksigner）` | 用 `$ANDROID_HOME/build-tools/35.0.0/apksigner`，缺失时回退到最新 build-tools |
| `sha256sum` | `产出 APK 与 SHA256SUMS` | 产物命名 `WorkBuddy-<versionName>.apk`，与 `release/SHA256SUMS` 同格式 |
| 手动上传 | `上传 APK 与校验和`（artifact，保留 14 天） | |
| `pwsh tools/publish-release.ps1` | `发布 Release（仅 v* tag）` job（`softprops/action-gh-release@v2`） | 只在 `v*` tag 上跑，`draft: false`、`prerelease: false` |

## 4. 失败模式排查表

### 4.1 任务书要求的四类

| 症状（日志关键字） | 根因 | 修法 |
|---|---|---|
| `未找到 Android NDK` / `[错误] 未找到 Android NDK` | 三个环境变量都没设，且 `$ANDROID_HOME/ndk/` 为空 | `sdkmanager --install "ndk;27.3.13750724"`，或 `export ANDROID_NDK_HOME=...`，或 `-n <ndk>`。NDK **必须**是 r26+：r23 之前没有统一的 `toolchains/llvm/prebuilt/` 布局 |
| `[错误] 指定的 NDK 目录不可用` | 指到了 SDK 根目录 / `toolchains` 目录，或 NDK 下载不完整 | 路径必须指向 NDK 根（其下应有 `toolchains/llvm/prebuilt/*/bin/`）。用 `ls $NDK/toolchains/llvm/prebuilt/*/bin/ \| head` 自证 |
| `NDK 里找不到编译器：aarch64-linux-android21-clang` | NDK 太旧，或 `--api-level` 用了该 NDK 没有的级别 | 用 r27.3；或 `--api-level 24`（与 Windows 脚本一致） |
| `[错误] 未找到 go 命令` | 没装 Go / 不在 PATH | 装 Go 1.22+；CI 用 `actions/setup-go@v5`。注意 `sudo` 或非交互 shell 会丢 PATH |
| `go.mod requires go >= x.y` | runner 的 Go 比上游 `go.mod` 要求低（上游当前是 `go 1.22.5`） | 调高 workflow 的 `GO_VERSION`，或 `export GOTOOLCHAIN=auto` 让 Go 自取工具链 |
| `cannot find main module` / `[错误] 交叉编译失败` | `-s` 指到了非 module 根目录（缺 `go.mod`）；或脚本没 cd 进源码根（本脚本已处理） | 用 `-s ../workbuddy2api-panel` 指向仓库根；`git -C <dir> status` 确认 clone 完整 |
| **`libwb2api.so` 缺失**：`未找到网关可执行文件（当前设备 ABI 可能不受支持…）` | 没跑 `build_gateway.sh` 就打了 APK；或产物被 `git clean` 清掉（`.gitignore:14`） | 重跑 `bash android/build_gateway.sh`，确认 `ls android/app/src/main/jniLibs/*/libwb2api.so` 有两个文件，再 `assembleRelease` |
| **`libwb2api.so` 缺失（CI 变体）**：artifact 里 APK 明显偏小（< 30 MB 而不是 ~117 MiB） | 网关 step 被跳过/失败但没中断 | CI 里 `交叉编译 Go 网关` 是独立 step，失败即中断；本地注意别用 `set +e` |
| **`payload-dsh.zip` 缺失**：DSH 页显示「未找到 node（libdshnode.so），请重新安装 APK」 | 没打 DSH 内核（本仓库默认状态） | 见第 5 节：这不是构建错误，是**降级路径**；要完整体必须在 Windows 上跑 `pack_dsh.ps1` 后重新构建 |
| `payload-dsh.zip` 缺失的另一种表现：`FileNotFoundException: payload-dsh.zip` | 同上，且走了「重新解压」分支（用户清了 `.extracted` 标记） | 同上；额外提醒用户别清应用数据 |

### 4.2 实际跑 CI 后大概率会先撞上的三处

| # | 现象 | 预置提示 |
|---|---|---|
| 1 | `./gradlew: Permission denied` 或 `gradlew` 没有执行位 | 工作流已 `chmod +x android/gradlew`；本地同理。**若在本机仍失败**：`bash android/gradlew` 也能跑 |
| 2 | `交叉编译 Go 网关` 步骤的 `git clone` 失败（网络/仓库改名/转私有） | 报错会直接给出三条修法。稳定做法：`-s` 指向本地副本，或给 workflow 加 PAT、把 `WORKBUDDY_PANEL_REPO_URL` 换成自己的 fork |
| 3 | `sdkmanager` 找不到组件 / 许可未接受（`Warning: Failed to read or create install properties file`、`licenses have not been accepted`） | 工作流先 `sdkmanager --licenses` 再安装，并且**显式**指定版本；若仍失败，说明 `android-actions/setup-android@v3` 没跑成功（看它那一步的日志） |

### 4.3 其他已知坑

| 症状 | 根因 | 处理 |
|---|---|---|
| setup-go 报 `Dependencies file is not found…` / 没有缓存 | 本仓库不含 Go 源码和 `go.sum`（网关在构建时才 clone） | 预期告警，非失败。想真缓存就等 clone 后自己 `actions/cache` 挂 `GOMODCACHE` |
| Release 里正文为空 | `release/RELEASE_NOTES-<tag>.md` 不存在 | 按 `tools/publish-release.ps1` 的约定补一个；或改成硬失败 |
| `::warning::tag vX 与 versionName Y 不一致` | tag 和 [`app/build.gradle.kts:17`](app/build.gradle.kts#L17) 的 `versionName` 不同步 | 先改 `versionName`/`versionCode` 再打 tag（工作流以源码为准命名产物） |
| CI 产物无法覆盖安装历史 APK（`INSTALL_FAILED_UPDATE_INCOMPATIBLE`） | release 用 debug 签名（[`app/build.gradle.kts:26`](app/build.gradle.kts#L26)），干净 runner 每次自动生成**不同**的 `~/.android/debug.keystore` | 配 secret `DEBUG_KEYSTORE_B64`（base64 的 keystore），工作流会自动还原；否则只能卸载重装 |
| APK 体积异常小且网关启动报 `Exec format error` | AGP 的 `stripDebugSymbols` 可能改写 Go 生成的 ELF | 先看日志是否有 `Unable to strip the following libraries, packaging them as they are`（有则是跳过 strip，正常）。真要禁用请在 `app/build.gradle.kts` 加 `packaging { jniLibs { keepDebugSymbols += "**/libwb2api.so" } }` —— 属于 `.kts` 改动，不在本次交付范围 |
| `bash: .../build_gateway.sh: /usr/bin/env: bad interpreter` 或报 `$'\r': command not found` | 脚本被以 CRLF 换行提交（Windows 上 `core.autocrlf` 常见） | 仓库 [`.gitattributes`](../.gitattributes) 目前只规定 `*.ps1 text eol=crlf`；建议集成者补一行 `*.sh text eol=lf`。临时办法：`sed -i 's/\r$//' android/build_gateway.sh` |
| `com.android.builder.errors.ErroneousConfig`：SDK 路径未设置 | 既没有 `ANDROID_HOME` 也没有 `android/local.properties` | `export ANDROID_HOME=...`（AGP 会从环境变量读） |

## 5. 「不含 DSH 内核」的降级路径（先只编 Go 网关）

**结论：能。跳过 `pack_dsh.ps1` 打出来的 APK 可编译、可安装、网关可用，只是没有 DSH 内核。**

### 5.1 为什么编译期不受影响（读代码得到的证据）

> 行号是 2026-12-05 工作区快照。`dsh/DshManager.kt` 与 `gateway/LocalGatewayManager.kt` 当时正在被另一名代理改动，
> 行号可能整体平移；引用时以表里的**代码片段**为准（`grep -n 'payload-dsh.zip' <文件>` 即可定位）。

DSH 相关的两个大件（`libdshnode.so`、`assets/payload-dsh.zip`）在 Kotlin 里**只以「运行时文件」的方式出现**，
没有任何 `R.raw`/`assets` 常量表、没有 Gradle 侧的产物校验，因此缺失只在运行时表现为失败状态：

| 引用点 | 代码形态 | 时机 |
|---|---|---|
| [`DshManager.kt:501`](app/src/main/java/com/workbuddy2api/panel/dsh/DshManager.kt#L501) | `app.assets.open("payload-dsh.zip")` | **运行时**（`restoreProfileFromPayload`） |
| [`DshManager.kt:675`](app/src/main/java/com/workbuddy2api/panel/dsh/DshManager.kt#L675) | `app.assets.open("payload-dsh.zip")` | **运行时**（`extractPayload`，首次解压内核树） |
| [`DshManager.kt:703`](app/src/main/java/com/workbuddy2api/panel/dsh/DshManager.kt#L703) | `app.assets.open("payload-dsh.zip")`（已包在 `runCatching` 里） | **运行时**（`ensureExtraPayload`） |
| [`DshManager.kt:268`](app/src/main/java/com/workbuddy2api/panel/dsh/DshManager.kt#L268-L270) | `File(nativeLibraryDir,"libdshnode.so")` + `if (!node.isFile) return State.Failed(...)` | **运行时**，缺失直接转成错误状态 |
| [`DshManager.kt:487`](app/src/main/java/com/workbuddy2api/panel/dsh/DshManager.kt#L487-L492) | `doStart()` 外层 `catch (e: Exception) -> State.Failed(e.message)` | 上面那些 `assets.open` 抛 `FileNotFoundException` 也会被这里接住 |
| [`ExtensionsCard.kt:93`](app/src/main/java/com/workbuddy2api/panel/ui/settings/ExtensionsCard.kt#L93) | `File(nativeLibraryDir,"libdshnode.so").isFile`（只是展示用勾叉） | **运行时** |
| [`PluginInstaller.kt:28`](app/src/main/java/com/workbuddy2api/panel/dsh/PluginInstaller.kt#L28) | 同上，`File(...)` 路径构造 | **运行时** |
| [`MainActivity.kt:120`](app/src/main/java/com/workbuddy2api/panel/MainActivity.kt#L120) | 塞进 WebView 的 `e["WB_NODE"]` 路径字符串 | **运行时**，与文件是否存在无关 |

编译侧的三个事实：

1. `app/build.gradle.kts` 只把 `../dsh/assets`（纯 JS 插件源码，116 KB，[`app/build.gradle.kts:44`](app/build.gradle.kts#L44)）并进 assets，
   没有任何 step 要求 `payload-dsh.zip` 存在——它不在仓库里也不影响 `assembleRelease`（`AAPT` 只处理实际存在的文件）。
2. `jniLibs` 目录在仓库里**根本不存在**（`.gitignore:14`），AGP 对缺失的单 ABI 子目录/缺失的 `libdshnode.so` 不报错。
3. 网关侧同理：`libwb2api.so` 缺失也只在运行时变成
   [`GatewayStatus.Failed`](app/src/main/java/com/workbuddy2api/panel/gateway/LocalGatewayManager.kt#L137-L138)，
   但**网关是 App 的主功能**，所以 `libwb2api.so` 必须构建（本仓库的 `build_gateway.sh` 就是干这个）。

### 5.2 降级包的实际能力

| 能力 | 有无 | 依据 |
|---|---|---|
| 安装 / 启动 App | ✅ | 只依赖常规资源与 `libwb2api.so` |
| 本地 Go 网关（账号池、面板 API、助手对话） | ✅ | [`LocalGatewayManager.kt:45`](app/src/main/java/com/workbuddy2api/panel/gateway/LocalGatewayManager.kt#L45) 只找 `libwb2api.so` |
| DSH 内核（Node 进程、WebView 控制台、内核插件） | ❌ | `libdshnode.so` / `payload-dsh.zip` 缺失 → `State.Failed` |
| x86_64 设备上的 DSH | ❌ | 本来就不支持：`pack_dsh.ps1` 只产 `arm64-v8a`，且 [`DeviceEnv.kt:14`](app/src/main/java/com/workbuddy2api/panel/util/DeviceEnv.kt#L14) 用 `SUPPORTED_ABIS` 判 arm64 |
| 「我的补丁 / 内置插件」类功能 | ❌（依赖内核树） | 内核树来自 payload |

### 5.3 怎么切成完整体

```powershell
# 在 Windows（或装了 pwsh 且能处理反斜杠路径的机器）上，一次性生成 DSH 产物
pwsh android/dsh/pack_dsh.ps1
#   产出：app/src/main/jniLibs/arm64-v8a/libdshnode.so + libz_1.so 等依赖库
#         app/src/main/assets/payload-dsh.zip（约 62.7 MB）
```

产物落在 `.gitignore:14/15` 覆盖的路径上，走 CI 有两条路：

- **A（推荐）**：提交到仓库后由 CI 直接打包：`git add -f android/app/src/main/assets/payload-dsh.zip android/app/src/main/jniLibs/arm64-v8a/*.so`
  （仓库会因此增大到百 MB 级；CI APK 体积约 +100 MB）。
- **B**：把 `pack_dsh.ps1` 移植成 bash 后再打开工作流里那段被注释的「打包 DSH 内核（可选，默认关闭）」。
  目前**不要**直接打开：`pack_dsh.ps1` 用 `"android\app\src\main\jniLibs\arm64-v8a"` 这类反斜杠路径和 `$env:TEMP`，
  在 Linux runner 上未验证，会得到路径错误。

## 6. 诚实清单：本文没验证到的部分

这台开发机没有 JDK / Android SDK / Go，所以下面这些**只做了静态检查**，需要 CI 首次运行确认：

1. `./gradlew --no-daemon assembleRelease` 在 Linux 上能否通过——未执行（本机无 JDK/Gradle 分发）。
2. `go build` 交叉编译两个 ABI——未执行（本机无 Go/NDK）；脚本的路径解析、错误分支、产物落点用一个
   mock 工具链（假 `go` + 假 NDK clang）跑通过，真实编译需要 CI 验证。
3. AGP 的 `stripDebugSymbols` 对 Go 二进制的影响（见 4.3 最后一行）。
4. `actions/setup-go` 在无 `go.sum` 仓库上的缓存告警——预期是 warning，非失败。
5. **可复现性**：源码 + 参数可复现（固定 Go/NDK/Gradle 版本、`-trimpath`）；但 APK **不是 bit 级可复现**：
   debug keystore 由 AGP 自动生成、zip 内有时间戳。要 bit 级复现需要固定 keystore 并另做 `--no-daemon` +
   固定 `SOURCE_DATE_EPOCH` 之类的处理，超出本次范围。
