<p align="center"><img src="assets/photoweft-icon.png" alt="PhotoWeft 图标" width="128"></p>

# PhotoWeft

[English](README.md) · [简体中文](README.zh-CN.md)

**[下载 PhotoWeft v0.1.0 安装包](https://github.com/jsfbest/photoweft/releases/tag/v0.1.0)** · macOS 13 及以上 · Apple Silicon 与 Intel 通用版

> **这是未通过 Apple 公证的预发布测试版。** 当前仅使用本地 ad-hoc 签名，macOS 可能阻止打开。请先阅读下方安装说明；暂时没有公证正式版。

PhotoWeft 是 macOS 菜单栏应用，用于持续关联 Apple Photos 与既有 Immich 图库，并在明确开启后同步源照片的删除和恢复。

本项目 **fork 自 [Emery Silberman 的 ImmiBridge](https://github.com/emerysilb/immibridge)**，保留原项目历史及 [MIT 版权声明](LICENSE)。PhotoWeft 独立维护，不是 Immich 官方客户端，也不是原 ImmiBridge 的发行版。详见[来源说明](UPSTREAM.md)。

## 下载与安装

1. 前往 [v0.1.0 下载页面](https://github.com/jsfbest/photoweft/releases/tag/v0.1.0)，下载 **PhotoWeft-0.1.0-universal.dmg**。页面中的 Source code ZIP／tar.gz 是开发者源码，不是安装包。
2. 打开 DMG，把 **PhotoWeft.app** 拖到 **Applications／应用程序**。
3. 推出 DMG，从“应用程序”启动 PhotoWeft。
4. 如果 macOS 拦截未公证应用，且你已确认信任下载来源，可在首次尝试打开后，前往 **系统设置 → 隐私与安全性 → 仍要打开** 核对并确认。参阅 [Apple 官方说明](https://support.apple.com/en-us/102445)。不要关闭 Gatekeeper，也不要清除下载隔离属性；企业策略禁止时请等待公证版。

普通用户不需要安装 Xcode、编译源码或使用终端。DMG 内附中英文 INSTALL.txt 和许可证，Release 同时提供 SHA-256 校验文件。

## 首次使用

1. 允许 PhotoWeft 完整读取照片库，确保 iCloud 在 Mac 上完成你需要同步的变化。
2. 在“连接”中填写自己的 Immich 地址，使用应用支持的账号密码或 API Key 连接。浏览器中的登录与 App 登录独立。
3. 开始关联。程序读取资源并计算校验值，与当前 Immich 账号的内部图库资产核对。文件名相同不会直接建立删除关联。
4. 在“关联”中查看进度、未关联原因及 Live Photo 配对状态。100% 表示本轮读取／核对完成，不保证所有资源版本都已上传或匹配。
5. 核对无误后，如需同步删除，在“删除与恢复”中明确开启该功能，并检查滚动窗口等保护设置。

**新增上传通常由官方 Immich 客户端负责。Mac 上传／补传是独立功能，默认关闭。删除许可默认关闭，App 进程重启后也会关闭。** 可靠匹配会自动纳入管理，但关联成功本身不会触发删除。

## 同步什么

| 操作 | PhotoWeft 的行为 |
| --- | --- |
| 手机／iPad 新增照片 | 通常由官方 Immich 客户端上传；本工具持续关联已上传资源 |
| Apple Photos 删除照片，并同步到 Mac | 有明确删除证据、删除已开启且检查通过后，对应 Immich 资产移入回收站 |
| Apple Photos 恢复照片 | 仅恢复本工具此前移入回收站且仍通过核验的资产 |
| Immich 删除照片 | 不反向删除 Apple Photos，当前没有 Photos 写入路径 |
| 关闭窗口 | 菜单栏后台继续运行；需要退出时使用 Quit／退出 |

保留原 ImmiBridge 的导出和上传功能，但它们不随关联或删除自动开启。Live Photo 会核验实际视频配对关系；未选中的连拍附帧单独分类。

## 状态与保护

界面分为总览、关联、删除与恢复、连接、高级及设置，支持跟随系统、中文及 English。可以查看状态和失败详情，暂停、停止、重启的是本机引擎，不会操作 NAS 上的 Immich 服务。

- 权限、账号、网络、持久化或核验异常会停止后续删除，并记录脱敏失败详情。
- 只读临时故障最多尝试 3 次；删除和恢复写请求绝不自动重发，结果不明须先核验。
- 短时间大量删除冻结整组清单等待审核。默认滚动窗口为 10 分钟、严格超过健康基线 1%；可以调整窗口和百分比。
- 24 小时累计保护默认开启，可修改或关闭；关闭不影响短窗口和异常保护。没有固定单批 25 张／短窗口 50 个远端资源限制。
- 只允许移入 Immich 回收站，回收站需开启并至少保留 7 天，没有永久删除或清空回收站功能。
- 作废预览不会解除已有安全暂停；解决原因后使用“检查并继续删除…”。大量删除仍须审核具体清单。
- 数据库升级保留校验缓存、映射及操作历史，不需要每次重新关联。

回收站不是永久备份。请保持独立备份，先在可丢弃测试图库中熟悉操作。测试覆盖不等于所有环境的绝对安全保证。详见[安全设计](docs/deletion-safety.md)和[测试范围](docs/acceptance-tests.md)。

## 旧安装升级注意

公开 DMG 的 bundle ID 为 `org.photoweft.app`。不同身份的旧安装必须继续使用原身份，或经过明确的数据与 Keychain 迁移。此安装包不会自动导入其他身份的数据库；已有可用旧安装不要直接替换。

## 开发者：从源码构建

使用 DMG 不需要以下工具。源码构建需要 macOS 13+、Xcode 及 Python 3。

```bash
git clone https://github.com/jsfbest/photoweft.git
cd photoweft
./scripts/build_formal_app.sh
./scripts/package_dmg.sh
```

生成的 App／DMG 在 build 目录；脚本不会安装、启动或自动发布。默认源码／Xcode 构建为隔离模式；正式构建脚本启用 IMMIBRIDGE_FORMAL。只读模式 IMMIBRIDGE_READ_ONLY 锁定写入。公开包不沿用上游发布签名或更新源。

可选 CLI 与 GUI 共用同一引擎，参见 [CLI 文档](docs/cli.md)。日常图形界面使用不需要 CLI。

```bash
swift test
./tests/safety/run.sh
./tests/formal/run.sh
./tests/readonly/run.sh
./tests/immich/run.sh
```

最后一项创建可丢弃的本机 Docker Immich 服务；不要使用正式凭据进行破坏性测试。当前集成测试覆盖 v2.5.6、v3.0.3、v3.1.0，不代表所有服务器版本和 macOS／iCloud 场景都已验收。

## 反馈与贡献

在本项目 [Issues](https://github.com/jsfbest/photoweft/issues) 提交脱敏反馈，注明系统和服务器版本、复现步骤及错误信息。不要上传密码、API Key、登录会话、私人数据库或未脱敏的照片标识。通用修复会单独回馈 ImmiBridge，参见[贡献说明](CONTRIBUTING.md)。

## 许可证

MIT，保留原 ImmiBridge 版权声明，见 [LICENSE](LICENSE)。
