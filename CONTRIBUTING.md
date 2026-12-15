# Contributing to PhotoWeft

PhotoWeft is an independent fork of [ImmiBridge](https://github.com/emerysilb/immibridge). Report downstream bugs here. General ImmiBridge fixes can be submitted as separate upstream PRs.

Build with Xcode or `./scripts/build_formal_app.sh`; read README.md before choosing a build boundary. Default source builds are isolated. Do not test deletion against a real photo library or production server.

Use focused branches and draft pull requests. Explain the trigger, changed behavior, compatibility and test results. Preserve existing state, user switches, safety pauses and uncertain request logs. Never add blind retries for writes or infer source deletion from errors. Follow AGENTS.md.

Run `swift test` and relevant checks in `tests/`. For safety changes, run `tests/safety/run.sh`, `tests/formal/run.sh`, `tests/readonly/run.sh` and `tests/immich/run.sh`. The integration suite creates disposable local Docker stacks; it must not be pointed at a production endpoint.

When filing a bug, include macOS/Immich versions, build flavor and redacted steps/errors. Do not include passwords, API keys, sessions, Photos databases or unredacted asset identifiers. Public source builds are not notarized releases.
