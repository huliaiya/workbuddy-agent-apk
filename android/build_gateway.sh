#!/usr/bin/env bash
# =============================================================================
# build_gateway.sh —— 把 Go 网关（workbuddy2api-panel 的 cmd/server）交叉编译成
#                     Android 可执行文件，落到 app/src/main/jniLibs/<abi>/libwb2api.so
#
# 这是 android/build_gateway.ps1 的 Linux/macOS 等价实现，参数与行为保持一致。
#
# 为什么要 cgo：DNS 走 Android bionic 的 getaddrinfo、系统证书走 /system/etc/security/cacerts。
# 为什么产物叫 lib*.so：Android 10+ 只允许从 nativeLibraryDir 执行二进制，
#   jniLibs 是 APK 里唯一会被解压到该目录的位置（见 app/build.gradle.kts 的
#   jniLibs.useLegacyPackaging = true）。文件本身是 ELF 可执行文件，不是共享库。
# 为什么 -tags timetzdata：内嵌时区库，保证签到排程用手机本地时区。
#
# 用法：
#   bash android/build_gateway.sh                       # 自动找 NDK / 自动 clone Go 源码
#   bash android/build_gateway.sh -n ~/android-ndk-r27  # 指定 NDK
#   bash android/build_gateway.sh -s ../workbuddy2api-panel   # 指定 Go 源码根
#   WORKBUDDY_PANEL_SRC=../workbuddy2api-panel bash android/build_gateway.sh
#
# 退出码：0 成功；2 参数错误；3 环境缺失（Go/NDK/源码/git）；4 编译失败；5 产物异常。
# 脚本对 CI 与本地都友好：不写死绝对路径，所有路径可由参数/环境变量覆盖。
# =============================================================================
set -euo pipefail

# ── 固定配置（可用环境变量覆盖，便于 CI 与不同 Go 仓库）───────────────────────
# Go 源码仓库：本仓库**不存放** Go 源码，libwb2api.so 是构建产物（.gitignore 第 14 行）。
PANEL_REPO_URL="${WORKBUDDY_PANEL_REPO_URL:-https://github.com/linguo2625469/workbuddy2api-panel}"
# 目标 Android API level（决定用哪个 NDK clang wrapper：<triple><api>-clang）。
# 注意：Windows 脚本用的是 24（= minSdk），这里按 Linux/CI 任务书默认 21；
# 需要与 Windows 产物完全对齐时加 --api-level 24。两者都能被 minSdk=24 的设备安装。
API_LEVEL="${WORKBUDDY_ANDROID_API:-21}"

# ── 工具函数 ──────────────────────────────────────────────────────────────────
# 所有错误信息都写成「发生了什么 + 怎么修」，CI 日志里第一眼就能照做。
die() {
    local code="$1"; shift
    printf '\n[错误] %s\n' "$*" >&2
    exit "$code"
}

warn() { printf '[警告] %s\n' "$*" >&2; }
log()  { printf '%s\n' "$*"; }

usage() {
    cat <<'EOF'
用法: bash android/build_gateway.sh [选项]

选项:
  -n, --ndk <目录>        Android NDK 根目录（例如 .../ndk/27.3.13750724）
  -s, --source <目录>     Go 网关源码仓库根（必须含 cmd/server/），
                          等价于环境变量 WORKBUDDY_PANEL_SRC
      --api-level <N>     交叉编译使用的 Android API level（默认 21）
  -h, --help              显示本帮助

NDK 查找顺序:
  -n/--ndk  >  $ANDROID_NDK_HOME  >  $ANDROID_NDK_ROOT  >  $ANDROID_NDK
            >  $ANDROID_HOME/ndk/<最新版本>  >  $ANDROID_SDK_ROOT/ndk/<最新版本>

Go 源码查找顺序:
  -s/--source  >  $WORKBUDDY_PANEL_SRC  >  git clone --depth 1 到临时目录

产物:
  android/app/src/main/jniLibs/arm64-v8a/libwb2api.so
  android/app/src/main/jniLibs/x86_64/libwb2api.so
  每个产物都会打印 file 类型、字节数与 sha256，便于溯源。

环境变量:
  WORKBUDDY_PANEL_SRC      Go 源码仓库根（等价 -s）
  WORKBUDDY_PANEL_REPO_URL 自动 clone 用的仓库地址（默认上游 panel 仓库）
  WORKBUDDY_ANDROID_API    等价 --api-level
  TMPDIR                  自动 clone 时使用的临时目录父路径
EOF
}

# ── 参数解析 ──────────────────────────────────────────────────────────────────
NDK_ARG=""
SRC_ARG=""

while (($# > 0)); do
    case "$1" in
        -n|--ndk)
            (($# >= 2)) || die 2 "参数 $1 后面需要一个 NDK 目录，例如：-n \"\$ANDROID_HOME/ndk/27.3.13750724\""
            NDK_ARG="$2"; shift 2 ;;
        -s|--source)
            (($# >= 2)) || die 2 "参数 $1 后面需要一个 Go 源码目录，例如：-s ../workbuddy2api-panel"
            SRC_ARG="$2"; shift 2 ;;
        --api-level)
            (($# >= 2)) || die 2 "参数 --api-level 后面需要一个数字，例如：--api-level 24"
            API_LEVEL="$2"; shift 2 ;;
        -h|--help)
            usage; exit 0 ;;
        *)
            die 2 "未知参数：$1。用 -h 查看用法。" ;;
    esac
done

[[ "$API_LEVEL" =~ ^[0-9]+$ ]] || die 2 "--api-level 必须是数字，收到：$API_LEVEL"
((API_LEVEL >= 21)) || die 2 "--api-level 不能小于 21（NDK 只提供 21 及以上的 clang wrapper）"

# ── 定位仓库结构 ─────────────────────────────────────────────────────────────
# 脚本自身位置 → android/ → 仓库根。这样从任意工作目录调用都成立。
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ANDROID_DIR="$SCRIPT_DIR"
REPO_ROOT="$(cd -- "$ANDROID_DIR/.." && pwd -P)"
JNI_ROOT="$ANDROID_DIR/app/src/main/jniLibs"

[[ -f "$ANDROID_DIR/gradlew" ]] || die 3 "没找到 $ANDROID_DIR/gradlew：请在仓库的 android/ 目录下确认脚本位置（脚本必须放在 android/ 里）。"
[[ -f "$ANDROID_DIR/app/build.gradle.kts" ]] || die 3 "没找到 android/app/build.gradle.kts：目录结构和预期不符，脚本无法确定产物落点。"

# 临时目录与清理：自动 clone 的源码、编译中间产物都在里面，退出时一律删除。
TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/wb-gateway-build.XXXXXX")"
CLONED_SRC=""
cleanup() {
    local f
    for f in "$JNI_ROOT"/*/.libwb2api.so.tmp; do
        [[ -e "$f" ]] && rm -f "$f"
    done
    [[ -n "$TMP_WORK" && -d "$TMP_WORK" ]] && rm -rf "$TMP_WORK"
    return 0
}
trap cleanup EXIT

# ── 1) 找 NDK ────────────────────────────────────────────────────────────────
# 判据是存在 toolchains/llvm/prebuilt/<host>/bin —— 只看目录存在会把
# 「下载了一半的 NDK」「SDK 根目录」误当成 NDK，报错点会跑到很后面的 clang 缺失。
is_ndk_dir() {
    local d="$1" h
    [[ -n "$d" && -d "$d" ]] || return 1
    for h in "$d"/toolchains/llvm/prebuilt/*/; do
        [[ -d "$h" ]] || continue
        [[ -d "${h}bin" ]] && return 0
    done
    return 1
}

# 在 $SDK/ndk/ 下取版本号最大的一个（NDK 目录名是数字版本，用 sort -V 而不是 glob 顺序）。
latest_ndk_in_sdk() {
    local sdk="$1" latest=""
    [[ -n "$sdk" && -d "$sdk/ndk" ]] || return 1
    latest="$(ls -1 "$sdk/ndk" 2>/dev/null | sort -V | tail -n 1 || true)"
    [[ -n "$latest" && -d "$sdk/ndk/$latest" ]] || return 1
    is_ndk_dir "$sdk/ndk/$latest" || return 1
    printf '%s\n' "$sdk/ndk/$latest"
}

NDK_DIR=""
for cand in "$NDK_ARG" "${ANDROID_NDK_HOME:-}" "${ANDROID_NDK_ROOT:-}" "${ANDROID_NDK:-}"; do
    [[ -n "$cand" ]] || continue
    if is_ndk_dir "$cand"; then
        NDK_DIR="$cand"
        break
    fi
    die 3 "指定的 NDK 目录不可用：$cand
  判据：该目录下应存在 toolchains/llvm/prebuilt/<host>/bin/。
  排查：1) 路径是否指向 NDK 根目录（不是 SDK 根目录、不是 toolchains 目录）；
        2) 安装是否完整（sdkmanager --install \"ndk;27.3.13750724\" 是否跑完）；
        3) 用 -n 显式指定，或取消 ANDROID_NDK_HOME 让脚本去 \$ANDROID_HOME/ndk/ 里找。"
done

if [[ -z "$NDK_DIR" ]]; then
    for sdk in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}"; do
        [[ -n "$sdk" ]] || continue
        if found="$(latest_ndk_in_sdk "$sdk")"; then
            NDK_DIR="$found"
            break
        fi
    done
fi

if [[ -z "$NDK_DIR" ]]; then
    die 3 "未找到 Android NDK。任选一种方式修好：
  1) 设环境变量：export ANDROID_NDK_HOME=/path/to/ndk/27.3.13750724
  2) 装进 SDK：  sdkmanager --install \"ndk;27.3.13750724\"（需要 ANDROID_HOME 指向 SDK）
  3) 直接传参：  bash android/build_gateway.sh -n /path/to/ndk/27.3.13750724
  版本要求：NDK r26 及以上；本仓库用 r27.3（27.3.13750724）验证过。"
fi
NDK_DIR="$(cd -- "$NDK_DIR" && pwd -P)"
log "NDK：$NDK_DIR"

# ── 2) 找 Go 工具链 ──────────────────────────────────────────────────────────
command -v go >/dev/null 2>&1 || die 3 "未找到 go 命令，无法交叉编译网关。任选一种方式修好：
  1) 官方 tarball：curl -fsSL https://go.dev/dl/go1.22.12.linux-amd64.tar.gz | sudo tar -C /usr/local -xz
     然后 export PATH=/usr/local/go/bin:\$PATH
  2) 发行版包：sudo apt-get install -y golang-go（版本可能偏旧，需 >= 1.22）
  3) CI 里用 actions/setup-go@v5 配 go-version: '1.22.x'
  版本要求：Go 1.22+（panel 仓库 go.mod 若要求更高，Go 1.21+ 会自动下载对应工具链）。"

GO_VERSION_RAW="$(go version 2>/dev/null || echo 'unknown')"
log "Go  ：$GO_VERSION_RAW ($(command -v go))"

# 版本过低只警告不致命：go.mod 里的 go 指令可由 GOTOOLCHAIN 自动补工具链，
# 硬失败会把「其实能编」的环境挡在门外。
GO_VER_NUM="$(printf '%s' "$GO_VERSION_RAW" | sed -n 's/.*go\([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')"
if [[ -n "$GO_VER_NUM" ]]; then
    GO_MAJ="${GO_VER_NUM% *}"
    GO_MIN="${GO_VER_NUM#* }"
    if ((GO_MAJ < 1 || (GO_MAJ == 1 && GO_MIN < 22))); then
        warn "Go 版本低于 1.22（检测到 ${GO_MAJ}.${GO_MIN}）。若 panel 的 go.mod 要求更高，go build 会报 go.mod requires go >= x.y；升级 Go 或设置 GOTOOLCHAIN=auto。"
    fi
fi

# ── 3) 准备 Go 源码 ──────────────────────────────────────────────────────────
# 只认「含 cmd/server 且里面有 .go 文件」的目录，避免把任意目录当成源码根，
# 让报错停在 go build 阶段（信息晦涩）而不是这里（信息明确）。
is_panel_src() {
    local d="$1" f
    [[ -n "$d" && -d "$d" ]] || return 1
    [[ -d "$d/cmd/server" ]] || return 1
    for f in "$d"/cmd/server/*.go; do
        [[ -f "$f" ]] && return 0
    done
    return 1
}

SRC_DIR=""
if [[ -n "$SRC_ARG" ]]; then
    is_panel_src "$SRC_ARG" || die 3 "指定的 Go 源码目录不可用：$SRC_ARG
  判据：该目录是 workbuddy2api-panel 仓库根，需包含 cmd/server/*.go。
  排查：1) 是不是指到了仓库的父目录或内层子目录；
        2) 是否 clone 成功（git -C $SRC_ARG status）；
        3) 若只是想验证网关脚本，先手动 clone：git clone --depth 1 $PANEL_REPO_URL ../workbuddy2api-panel"
    SRC_DIR="$(cd -- "$SRC_ARG" && pwd -P)"
elif [[ -n "${WORKBUDDY_PANEL_SRC:-}" ]]; then
    is_panel_src "$WORKBUDDY_PANEL_SRC" || die 3 "环境变量 WORKBUDDY_PANEL_SRC 指向的目录不可用：$WORKBUDDY_PANEL_SRC
  判据：该目录是 workbuddy2api-panel 仓库根，需包含 cmd/server/*.go。
  排查：取消该环境变量即可让脚本自动 clone 上游仓库。"
    SRC_DIR="$(cd -- "$WORKBUDDY_PANEL_SRC" && pwd -P)"
else
    command -v git >/dev/null 2>&1 || die 3 "未找到 git，且没有用 -s/--source 或 WORKBUDDY_PANEL_SRC 指定 Go 源码。
  修法：1) 安装 git（apt-get install -y git）；或
        2) 自己准备好源码目录后传参：bash android/build_gateway.sh -s ../workbuddy2api-panel"
    log "==> 未指定 Go 源码，克隆上游到临时目录：$PANEL_REPO_URL"
    git clone --depth 1 -- "$PANEL_REPO_URL" "$TMP_WORK/panel" || die 3 "git clone 失败：$PANEL_REPO_URL
  常见原因：网络/代理、仓库名或分支名变更、仓库转为私有。
  修法：1) 本地先 clone 一次并用 -s 指定；2) CI 里检查是否需要 PAT（私有仓库）；
        3) 用 WORKBUDDY_PANEL_REPO_URL 换成可访问的镜像或 fork。"
    CLONED_SRC="$TMP_WORK/panel"
    is_panel_src "$CLONED_SRC" || die 3 "克隆到的仓库里没有 cmd/server/*.go：$PANEL_REPO_URL
  说明该仓库布局已变更（或 clone 的是文档仓库）。请用 -s 指定真正的 Go 网关源码根。"
    SRC_DIR="$CLONED_SRC"
    warn "上游 panel 的 main 分支已移除 DSH 指纹脱敏补丁（sanitizeHarnessRewrites），"
    warn "用自动 clone 的源码构建会重新出现 “content blocked” WARN。发行包请用 -s 指向已打补丁的本地仓库。"
fi

# ── 3.5) 应用本仓库的网关补丁 ─────────────────────────────────────────────────
# 为什么要有这一步：gateway 的行为缺陷（例如「扫描显示有待办、执行队列却说没有」）
# 只能在 Go 源码里修，而本仓库不存放 Go 源码。补丁随仓库一起版本化，构建时打到
# 上游源码上，既保证可复现，也让修复和 APK 的版本对得上。
PATCH_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/gateway-patches"
if [[ -d "$PATCH_DIR" ]]; then
    shopt -s nullglob
    patches=("$PATCH_DIR"/*.patch)
    shopt -u nullglob
    if ((${#patches[@]} > 0)); then
        for pf in "${patches[@]}"; do
            log "==> 应用网关补丁：$(basename -- "$pf")"
            if command -v git >/dev/null 2>&1 && [[ -d "$SRC_DIR/.git" ]]; then
                git -C "$SRC_DIR" apply --verbose "$pf" \
                    || die 4 "补丁应用失败：$(basename -- "$pf")
  修法：上游源码可能已变更（补丁上下文不匹配）。用 -s 指定匹配的源码版本，或更新该补丁。"
            else
                ( cd "$SRC_DIR" && patch -p1 --forward --batch < "$pf" ) \
                    || die 4 "补丁应用失败：$(basename -- "$pf")
  修法：同上；或安装 git 让脚本用 git apply（更能识别上下文）。"
            fi
        done
        # 打补丁后 go build 会看到与上游不同的源码，记录已有 rev 之外再加一行，
        # 免得事后分不清「这个 APK 的网关到底有没有修」。
        # basename 一次只能接一个参数：逐个转换再用逗号拼接（多参数会报
        # "extra operand" 把日志弄脏）。
        patch_names="$(for pf in "${patches[@]}"; do basename -- "$pf"; done | tr '\n' ',')"
        printf 'gateway_patches=%s\n' "$patch_names" >> "$TMP_WORK/provenance.txt"

        # 打完补丁立刻跑网关自身的单测：补丁是随仓库版本化的代码改动，
        # 必须和 APK 一起被验证，否则「编译通过但行为没修」会一路发到用户手上。
        if [[ "${GATEWAY_RUN_TESTS:-1}" == "1" ]]; then
            log "==> 运行网关单测（验证补丁行为）"
            ( cd "$SRC_DIR" && go test ./internal/panel/ ./internal/redisstore/ ./cmd/server/ -count=1 ) \
                || die 4 "网关单测失败：补丁可能未按预期生效（可用 GATEWAY_RUN_TESTS=0 跳过，仅限排障）"
        fi
    fi
fi

[[ -f "$SRC_DIR/go.mod" ]] || warn "$SRC_DIR 下没有 go.mod：go build 需要 module 根目录，下一步很可能失败。"

# 溯源：Go 源码的提交号打进日志（libwb2api.so 被 .gitignore 排除，
# 事后只能靠这行日志回答“这个 APK 用的是哪版网关”）。
SRC_REV=""
if command -v git >/dev/null 2>&1 && [[ -d "$SRC_DIR/.git" ]]; then
    SRC_REV="$(git -C "$SRC_DIR" rev-parse --short HEAD 2>/dev/null || true)"
fi
log "Go 源码：$SRC_DIR (rev=${SRC_REV:-未知})"
if [[ -n "$SRC_REV" ]]; then
    # 把 rev 写到构建日志同一份文件里，CI artifact 之外也能查
    printf 'gateway_source_rev=%s\ngateway_source_path=%s\n' "$SRC_REV" "$SRC_DIR" >> "$TMP_WORK/provenance.txt"
fi

# ── 4) 定位 NDK clang wrapper ────────────────────────────────────────────────
# NDK r23+ 的宿主机目录只有一个（linux-x86_64 / darwin-x86_64 / windows-x86_64），
# 这里按目录扫描而不是写死 host 三元组，macOS/ARM 主机也能用。
find_clang() {
    local ndk="$1" name="$2" h
    local -a hosts=()
    for h in "$ndk"/toolchains/llvm/prebuilt/*/; do
        [[ -d "$h" ]] || continue
        hosts+=("$h")
    done
    ((${#hosts[@]} > 0)) || return 1
    for h in "${hosts[@]}"; do
        [[ -x "${h}bin/${name}" ]] && { printf '%s\n' "${h}bin/${name}"; return 0; }
    done
    return 1
}

# ── 5) 交叉编译两个 ABI ──────────────────────────────────────────────────────
# abi:goarch:triple —— GoArch 用 amd64（不是 x86_64）。
TARGETS=(
    "arm64-v8a:arm64:aarch64-linux-android"
    "x86_64:amd64:x86_64-linux-android"
)

mkdir -p "$JNI_ROOT"
RESULT_LINES=()

for target in "${TARGETS[@]}"; do
    IFS=: read -r abi goarch triple <<<"$target"
    cc_name="${triple}${API_LEVEL}-clang"
    CC_BIN="$(find_clang "$NDK_DIR" "$cc_name")" || die 3 "NDK 里找不到编译器：$cc_name
  在 $NDK_DIR/toolchains/llvm/prebuilt/*/bin/ 下没有该文件。
  最常见原因：NDK 版本太旧（r23 之前没有统一 llvm 目录）或 --api-level 用了该 NDK 不支持的级别。
  排查：ls $NDK_DIR/toolchains/llvm/prebuilt/*/bin/ | grep ${triple}"
    CXX_BIN="$(find_clang "$NDK_DIR" "${cc_name}++" || true)"

    out_dir="$JNI_ROOT/$abi"
    out="$out_dir/libwb2api.so"
    tmp_out="$out_dir/.libwb2api.so.tmp"
    mkdir -p "$out_dir"

    log "==> $abi：GOARCH=$goarch API=$API_LEVEL"
    log "    CC=$CC_BIN"
    # 必须 cd 进 Go 源码根再 build：go build 以**当前目录**定位 module，
    # 传绝对包路径也不会去包所在目录找 go.mod（从仓库根执行会报 cannot find main module）。
    # 先写隐藏临时文件，成功后 mv：编译失败不会在 jniLibs 里留下半截 .so 被 gradle 打进 APK。
    (
        cd -- "$SRC_DIR"
        export CGO_ENABLED=1 GOOS=android GOARCH="$goarch" CC="$CC_BIN"
        # CXX 只影响 cgo 里 C++ 依赖的链接；NDK 一定有 clang++，取不到就交给 go 自己决定。
        if [[ -n "$CXX_BIN" ]]; then export CXX="$CXX_BIN"; fi
        go build -trimpath -tags timetzdata -ldflags "-s -w" -o "$tmp_out" ./cmd/server
    ) || die 4 "交叉编译失败：$abi（GOARCH=$goarch, CC=$CC_BIN）
  排查顺序：
    1) 直接看上面的第一条 go 报错；若是 gcc/clang 报错，多为 NDK 与 GOOS=android 不匹配；
    2) 若是 “cannot find main module”：$SRC_DIR 不是 module 根（缺 go.mod）；
    3) 若是 “go.mod requires go >= x.y”：升级 Go 或 export GOTOOLCHAIN=auto；
    4) 缺 C 头文件/链接错误：NDK 不完整，重装 ndk;27.3.13750724。"

    [[ -s "$tmp_out" ]] || die 5 "编译命令返回成功但没有产物：$tmp_out"
    mv -f "$tmp_out" "$out"

    # 产物自检 + 溯源信息（file 类型 / 大小 / sha256）
    size_bytes="$(wc -c <"$out" | tr -d ' ')"
    ((size_bytes > 1024)) || die 5 "产物过小（${size_bytes} bytes），不像是正常的 Go 网关：$out"
    sha="$(sha256sum "$out" | cut -d' ' -f1)"
    file_desc="(系统未安装 file 命令)"
    if command -v file >/dev/null 2>&1; then
        file_desc="$(file -b "$out")"
        case "$file_desc" in
            *ELF*) : ;;
            *) die 5 "产物不是 ELF 文件（$file_desc）：$out
  这说明 CC 没生效（退化成了宿主 cc）或写错了文件。检查 CC=$CC_BIN 是否可执行。" ;;
        esac
    fi
    log "    -> $out"
    log "    类型: $file_desc"
    log "    大小: $((size_bytes / 1024 / 1024)) MiB (${size_bytes} bytes)"
    log "    sha256: $sha"
    RESULT_LINES+=("$sha  jniLibs/$abi/libwb2api.so")
done

# ── 6) 汇总 + 下一步提示 ─────────────────────────────────────────────────────
log ""
log "===== 网关构建完成（Go 源码 rev=${SRC_REV:-未知}）====="
for line in "${RESULT_LINES[@]}"; do
    log "  $line"
done

# 降级路径提示：缺 DSH 产物不影响编译，但 APK 里没有 DSH 内核（详见 android/BUILD-LINUX.md）。
if [[ ! -f "$ANDROID_DIR/app/src/main/assets/payload-dsh.zip" ]]; then
    warn "未发现 android/app/src/main/assets/payload-dsh.zip：本次 APK 将**不含 DSH 内核**。"
    warn "  影响：App 可安装、网关可用，但 DSH 页会显示“未找到 node（libdshnode.so）”一类的失败状态。"
    warn "  要出完整体：在 Windows 上跑 pwsh android/dsh/pack_dsh.ps1（见 android/BUILD-LINUX.md）。"
fi
if [[ ! -f "$ANDROID_DIR/app/src/main/jniLibs/arm64-v8a/libdshnode.so" ]]; then
    warn "未发现 jniLibs/arm64-v8a/libdshnode.so：同上，仅影响 DSH 内核，不影响网关。"
fi

log ""
log "下一步："
log "  cd android && ./gradlew --no-daemon assembleRelease"
log "  产物：android/app/build/outputs/apk/release/app-release.apk"
