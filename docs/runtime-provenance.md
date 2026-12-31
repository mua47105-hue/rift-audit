# Runtime provenance — what was taken, from where

The quota-engine runtime in this repository (everything under `.github/scripts/`,
`.github/workflows/wazi-*`, `docs/01`–`docs/06`, `tasks/example-task.md`) is a
**verbatim copy** of the upstream template below. RIFT does not modify it until
Phase 1, and every later change is recorded here so the copy can be diffed
against upstream at any time.

| Field | Value |
|---|---|
| Upstream | <https://github.com/ranigain2-web/wazi-code-actions-template> |
| Commit | `c909c57e8618ce2c5bdfd72fc54986c44d0bc195` (2026-12-30, "Add .gitignore; drop stray __pycache__ artifacts") |
| Files | 18 (see list below) |
| Upstream license | **None.** The template ships no LICENSE file. The project owner authorized its use; this repository adds MIT (see `LICENSE`) with this attribution. |

## Files taken verbatim

```
.github/scripts/factory_common.sh          shared library: attached engine call, heal, model policy
.github/scripts/install_wazi_cli.sh        tarball download + SHA-256 gate + patch + layout
.github/scripts/run_agent_task.sh          multi-turn autonomous runner (filesystem = memory)
.github/scripts/start_wazi_app.sh          Xvfb + Electron lifecycle: start / bounce / heal / status
.github/scripts/test_wazi_patch_cli.py     patcher unit tests (synthetic binary, 3 tests)
.github/scripts/wazi_patch_cli.py          Windows build-path patcher (byte-length preserving)
.github/scripts/wazi_quota_smoke.sh        e2e quota hammer: marker per call, heal-retry-same-call
.github/workflows/wazi-agent-task.yml      240-min autonomous task workflow
.github/workflows/wazi-quota-smoke.yml     90-min quota smoke workflow
.gitignore                                 (__pycache__/, *.pyc)
README.md                                  -> kept at docs/runtime-README.md (unchanged content)
docs/01-ARCHITECTURE.md
docs/02-QUOTA-MODEL.md
docs/03-USAGE.md
docs/04-PATCH-NOTES.md
docs/05-TROUBLESHOOTING.md
docs/06-ADVANCED-FACTORY.md
tasks/example-task.md
```

## Change log (upstream -> RIFT)

| Phase | File | Change | Why |
|---|---|---|---|
| (import) | `README.md` | moved to `docs/runtime-README.md` | root README describes RIFT; the template's own README is kept intact |
| (import) | `.gitignore` | appended RIFT ignores | `.100x/` run state, local scratch |
| 0 | — | none | Phase 0 wires both workflows **unchanged**. Note: the import commit (`16f98c9`) named the upstream commit but not the missing upstream license; that note is in the license commit (`5d5b021`), in `LICENSE` and here, because pushed history is not rewritten. |
