# PhotoWeft contributor instructions

- Keep changes small and preserve existing user data and installation identities.
- Never use production Photos or Immich credentials for destructive tests; use synthetic adapters or disposable loopback fixtures.
- Do not modify Photos private databases. Source deletion requires explicit PhotoKit evidence, never a filesystem difference or failed request.
- Keep Mac upload independent and off by default; reverse deletion into Photos is not implemented.
- Preserve safety pauses, uncertain request journals, scope binding and rolling budgets across cancellations and upgrades. Never automatically retry mutation requests.
- Prefer additive optional state fields. Upgrades must preserve hashes, mappings, history and user settings.
- Run relevant tests; deletion/mapping changes also require formal, readonly and isolated Immich validation. Do not edit sources while they compile.
- Do not commit private databases, credentials, diagnostic reports, build artifacts or personal installation details.
- Keep upstream attribution and MIT copyright notices. Make upstream contributions small and independently testable.
- See README.md, docs/deletion-safety.md and docs/acceptance-tests.md.
