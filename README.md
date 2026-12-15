<p align="center"><img src="assets/photoweft-icon.png" alt="PhotoWeft icon" width="128"></p>

# PhotoWeft

[English](README.md) · [简体中文](README.zh-CN.md)

**[Download PhotoWeft v0.1.0 DMG](https://github.com/jsfbest/photoweft/releases/tag/v0.1.0)** · macOS 13+ · Apple Silicon & Intel

> **Preview release — not notarized by Apple.** This build is ad-hoc signed. macOS may block it; read the installation instructions below before downloading. A notarized release is not available yet.

PhotoWeft is a macOS menu-bar app that links Apple Photos to an existing [Immich](https://immich.app) library and synchronizes source deletions and restores.

**Forked from [Emery Silberman’s ImmiBridge](https://github.com/emerysilb/immibridge).** PhotoWeft is an independent downstream project, not an official Immich client or an upstream ImmiBridge release. The upstream Git history and [MIT license](LICENSE) are preserved. See [provenance](UPSTREAM.md).

## How it works

1. Upload new photos and videos with an official Immich client.
2. PhotoWeft reads Apple Photos and associates assets using checksums and account ownership, including Live Photo resource variants and burst selection.
3. After you explicitly enable deletion sync, confirmed Apple Photos deletions move verified corresponding Immich assets into its trash.
4. Restoring a source photo can restore an asset previously trashed by PhotoWeft, subject to safety checks.

Reverse deletion into Apple Photos is not implemented. Mac upload/export functionality is retained from ImmiBridge; its upload switch is independent and defaults **off**. Associations automatically join management; matching alone never authorizes deletion.

## Safety and operation

- Explicit PhotoKit deletion evidence, account/library scope, checksum and reference checks are required.
- Unexpected errors stop subsequent deletions. Read-only transient requests get at most three attempts; writes are never automatically resent.
- Bulk deletion freezes the entire plan for review. Rolling window/percentage and optional daily safeguards are configurable.
- Only soft deletion is exposed; Immich trash must retain assets for at least seven days. Trash is not a backup.
- Requests are journalled before sending; uncertain outcomes require reconciliation.
- Restarting the app disables deletion permission. Discarding a preview preserves safety pauses.
- State, mappings and hashes survive upgrades. Existing installations must retain their bundle identity or use an explicit migration.

The interface supports English and Simplified Chinese, with Overview, Association, Deletion & Recovery, Connection, Advanced and Settings pages. GUI and CLI control one engine over a private local socket. See [CLI usage](docs/cli.md), [safety design](docs/deletion-safety.md) and [testing](docs/acceptance-tests.md).

## Install and get started

1. Open the [v0.1.0 release](https://github.com/jsfbest/photoweft/releases/tag/v0.1.0) and download **PhotoWeft-0.1.0-universal.dmg**. The ZIP/tar.gz files labelled “Source code” are for developers, not installers.
2. Open the DMG and drag **PhotoWeft.app** onto **Applications**.
3. Eject the DMG and launch PhotoWeft from Applications.
4. If macOS blocks this unnotarized preview and you trust the download, review the app in **System Settings → Privacy & Security → Open Anyway** after first attempting to open it. See [Apple’s guidance](https://support.apple.com/en-us/102445). Do not disable Gatekeeper or remove quarantine attributes. If organizational policy disallows this, wait for a notarized release.
5. Grant full Photos access. In **Connection**, sign into your own Immich account using the supported account/password or API-key option. Browser login is independent.
6. Start association and review the progress and diagnostics. New uploads normally stay with the official Immich client; **Mac upload defaults off**.
7. After reviewing the associations and safeguards, explicitly enable deletion/restore sync if wanted. **Deletion starts off**, and app restart disables its execution permission. Use **Check and Resume Deletion** after resolving a safety pause.

Keep independent backups. Immich trash is not a permanent backup. Closing the window leaves the menu-bar app running; use Quit to exit it. The CLI is optional; ordinary use does not require Terminal.

The DMG contains INSTALL.txt and LICENSE.txt. A SHA-256 checksum file accompanies the release.

### Existing installations

The public app uses `org.photoweft.app`. Existing installations with a different bundle identity must retain that identity or use an explicit migration; this DMG does not silently import their database or Keychain. Do not replace a working legacy installation without a migration plan.

## Build from source (developers)

Requires macOS 13+, Xcode and Python 3. You do not need these tools to use the DMG.

```bash
git clone https://github.com/jsfbest/photoweft.git
cd photoweft
./scripts/build_formal_app.sh
./scripts/package_dmg.sh
```

The formal script builds a universal `build/PhotoWeft.app` without installing or starting it; the packaging script creates the DMG and checksum. New-install identity defaults to `org.photoweft.app`. Existing compatible installations can set `BUNDLE_ID` and `OUTPUT_APP_DIR` for their own build; the public packaging script intentionally requires the public identity.

Default Xcode/source builds use an isolated test boundary. `IMMIBRIDGE_READ_ONLY` permits production reads but locks mutations; `IMMIBRIDGE_FORMAL` enables production-capable behavior with runtime safety controls. Local ad-hoc signing can require Photos and Keychain authorization again after updates. Developer ID signing and notarization remain separate distribution work.

For optional CLI usage, see [docs/cli.md](docs/cli.md).

## Tests

```bash
swift test
./tests/safety/run.sh
./tests/formal/run.sh
./tests/readonly/run.sh
./tests/immich/run.sh
```

The last command creates disposable loopback Docker services. Never use production credentials or a production Photos library for destructive tests. Current integration fixtures cover Immich v2.5.6, v3.0.3 and v3.1.0. Passing tests does not guarantee every media, OS, permission or server scenario.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). General fixes suitable for ImmiBridge should be proposed separately upstream; the deletion-sync product direction stays in PhotoWeft. Please do not attach credentials, private databases or unredacted photo identifiers to issues.

## 中文说明

PhotoWeft 从 ImmiBridge 派生，用于持续关联 Apple Photos 和既有 Immich 图库，并在明确开启后同步 Apple Photos 的删除与恢复。新增上传通常交给官方 Immich 客户端，Mac 上传独立且默认关闭。删除只移入回收站，异常停删，大量删除需审核；不会把 Immich 删除反向写入 Apple Photos。升级保留数据库，进程重启后需重新许可删除。请先备份，并阅读安全与测试文档。

## License

MIT. Original ImmiBridge copyright notices are preserved; see [LICENSE](LICENSE).
