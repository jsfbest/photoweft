# PhotoWeft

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

## Build

Requires macOS 13+, Xcode and Python 3. No signed/notarized PhotoWeft release is available yet; upstream ImmiBridge downloads are a different product.

```bash
git clone https://github.com/jsfbest/photoweft.git
cd photoweft
./scripts/build_formal_app.sh
```

This creates `build/PhotoWeft.app`; it does not install or start it. A formal build can access production services, but runtime deletion and upload controls still apply. New installations default to `org.photoweft.app`.

```bash
# For your own identity or a compatible existing installation:
BUNDLE_ID=org.example.PhotoWeft OUTPUT_APP_DIR=build/PhotoWeft.app ./scripts/build_formal_app.sh
```

Default Xcode/source builds use an isolated test boundary. `IMMIBRIDGE_READ_ONLY` permits production reads but locks mutations; `IMMIBRIDGE_FORMAL` enables production-capable behavior. Local ad-hoc signing can require Photos and Keychain authorization again after updates. Developer ID signing and notarization remain separate distribution work.

```bash
./scripts/photoweft status --json
./scripts/photoweft settings get
```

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
