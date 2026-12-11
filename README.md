# JHenTai Aria2 Patch & Auto-Release

基于上游 [jiangtian616/JHenTai](https://github.com/jiangtian616/JHenTai) 的**无 Fork 自动化补丁与多平台构建发布仓库**，为 JHenTai 归档下载增加 **Aria2 JSON-RPC 推送支持**，并自动跟踪上游正式版发布全平台产物。

## 特性亮点

- **归档推送至 Aria2**：支持官方归档源与 Archive Bot（含原图与重采样）一键推送至 Aria2 RPC，提供专用设置页、连接测试、默认勾选与自定义文件名模板。
- **Android 双开共存与原地覆盖升级**：
  - Android 包名为 `top.jtmonster.jhentai.aria2`（桌面显示名 `JHenTai Aria2`），同步修正 `FileProvider` 权限为 `${applicationId}.provider`，可与官方原版 `top.jtmonster.jhentai` 无冲突双开共存。
  - 使用持久化 Release Keystore 签名，后续所有 `JHenTai Aria2` 版本均可直接覆盖安装升级，不丢数据。
- **全自动跟踪上游 + 动态工具链 + 6 平台 8 产物**：
  - 每 6 小时自动检测 `jiangtian616/JHenTai` 最新正式版 Release，通过全量克隆 + `git am --3way` 三路合入补丁并执行 `flutter analyze` 语义编译门禁。
  - 动态解析上游对应 Tag 的 `build_publish.yml` 获取 Flutter/Java 版本及 Runner 配置，并行构建全部 8 个安装包（Android 3 ABI APK、Windows ZIP、Linux x64/arm64 DEB、macOS DMG、iOS 无签名 IPA），确认全部非空后再将 Draft Release 原子转正发布。
  - 每月 1 日与 15 日自动运行 `keepalive.yml` 双向重置定时任务活跃计时器，防止 60 天无提交导致 Cron 休眠。

## GitHub Secrets 配置说明

| Secret 名称 | 是否必填 | 说明 |
| :--- | :---: | :--- |
| `ENCODED_KEYSTORE` | 必填 | 持久化 Android 签名密钥 `upload-keystore.jks` 的 Base64 编码 |
| `KEY_PROPERTIES` | 必填 | `android/key.properties` 内容（包含 `storePassword`、`keyPassword`、`keyAlias=upload`、`storeFile=upload-keystore.jks`） |
| `JH_API_SECRET_CONFIG` | 可选 | 留空即可；留空时自动保留代码自带空桩，不影响 APK 签名与任何核心功能 |

## 冲突日一键维护流程（Windows PowerShell 5.1）

当未来上游大幅重构导致自动三路合并或 `flutter analyze` 失败时，CI 会自动创建一个去重的 `[Patch Conflict] <tag>` Issue。在本地执行以下 3 步即可修复并自动触发重编与自动关闭 Issue：

```powershell
# 1. 拉取上游对应 Tag 并尝试三路应用补丁（如有冲突会暂停在 .upstream-cache）
.\scripts\update-patch.ps1 -Tag "<tag>"

# 2. 在 .upstream-cache 中解决提示的冲突文件，随后自动校验并导出纯净 --full-index 补丁
.\scripts\update-patch.ps1 -Continue

# 3. 提交并推送补丁，GitHub Actions 将自动构建发布并关闭冲突 Issue
git add patches/0001-feat-aria2-archive-push.patch ; git commit -m "chore(patch): update aria2 patch for <tag>" ; git push
```
