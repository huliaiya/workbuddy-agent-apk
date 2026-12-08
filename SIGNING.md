# 签名与包名基线（不可变）

本仓库的 APK **签名与包名永久固定**。任何改动都会让老用户无法覆盖安装、丢失本地数据，
因此两者都写进了 CI 的硬校验，构建时会直接失败。

## 基线

| 项 | 值 | 校验位置 |
|---|---|---|
| 包名 applicationId | `com.workbuddy2api.panel` | `apk.yml`「解析版本号」步骤 |
| 签名证书 SHA-256 | `a40e19649d5b7e97dce8adb1688795d6cb1326afc50dae347f13c64caa8e513f` | `apk.yml` `EXPECTED_SIGNER_SHA256` + 「校验 APK 签名」步骤 |
| 证书 DN | `CN=WorkBuddy Fork, O=huliaiya, C=CN` | 同上 |
| 有效期 | 到 2126-11-14 | — |
| keystore 位置 | 仓库变量 `DEBUG_KEYSTORE_B64`（base64 的 PKCS#12） | `apk.yml`「还原固定 debug.keystore」步骤 |
| alias / 口令 | `androiddebugkey` / `android` | `android/app/build.gradle.kts` 的 `signingConfigs.forkDebug` |

## 为什么必须固定

- **签名变了**：Android 拒绝覆盖安装（`INSTALL_FAILED_UPDATE_INCOMPATIBLE`），用户必须卸载 →
  本地账号凭证、Redis 配置、网关 Key 全部丢失。
- **包名变了**：等于换了一个 App，数据目录不同，同样全丢。
- **versionCode 没递增**：安装器判定为降级，同样拒绝。

## 换签名（仅限万不得已）

1. 生成新 keystore 并更新仓库变量 `DEBUG_KEYSTORE_B64`
2. 同步修改 `apk.yml` 里的 `EXPECTED_SIGNER_SHA256`
3. **必须在 release notes 里明确写出「本版需要卸载重装，本地数据会丢失」**
4. 提醒用户先用旧版的「导出凭证」备份

## 用户侧备份习惯

设置 → 账号 → 「导出凭证」→ 存到手机 Download。重装后从「导入」选回该文件即可恢复。
（导出/导入格式已对齐，v3.13.9 起闭环可用。）
