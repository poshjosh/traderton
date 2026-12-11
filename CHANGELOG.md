# Changelog

All notable changes to this project will be documented in this file.

Format based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## 0.4.0-2026.12.11
### Added
- **Nightly Postgres/Redis backups to AWS S3 for every environment, created by Terraform.** `main.tf` provisions the bucket `traderton-<env>-backups` (private, versioned, SSE-S3, TLS-only policy, lifecycle retention, `prevent_destroy`) and a backup-only IAM user, gated by `backup_bucket_enabled` (true for production, false in `staging.tfvars`). `scripts/deploy.sh` generates `.env.backup.<env>` from the Terraform outputs. Backup units are `@ENV@` templates rendered per env by `deploy-on-host.sh` (previously hard-coded to staging, so production never had a working backup; restic is no longer used). Restore: `infra/hetzner/docs/restore-backup.md`. See `docs/bug-reports/2026/12/05/001-backup-units-hard-coded-to-staging.md`.
- **`infra/hetzner/scripts/destroy.sh`** tears down one environment (explicit `--env`, typed confirmations, exact-plan apply, refuses plans that contain the backup bucket). Staging was destroyed with it on 2026-12-05; production is the only provisioned environment.

### Changed
- **Mechanical strategy params are a strict, published contract.** `MechanicalParamsSchema` (with the indicator and sentiment sub-schemas) moved from `packages/domain/src/config/schema.ts` into `@poshjosh/contracts`, which re-exports it. Domain keeps a re-export so existing imports still work. `stopLossPct`, `takeProfitPct` and `positionSize` are required, and unknown keys are rejected rather than stripped. `intervalMs` is DCA-only and is no longer a mechanical param. The `create_bot` and `adjust_bot_config` strategy params in `tool-schemas.ts` now advertise the real runtime keys instead of the removed `lookbackPeriod`/`signalThreshold`, and their versions are bumped to `1.1.0`. A test parses each advertised example through `MechanicalParamsSchema`. Contracts version is unchanged; a publish is needed before consumers outside this repo see the move.

## 0.3.3-2026.12.05

## 0.3.2-2026.12.05

## 0.3.1-2026.12.02

### Added

- Configurable database and redis port

## 0.3.0-2026.12.02

### Fixed

- **`create_bot` and `adjust_bot_config` advertise only the risk keys the boundary accepts.** The published `config.risk` schema was hand-written with `.passthrough()` and listed `takeProfitPct` and `maxLeverage`, which `BotRiskSchema` rejects, so agents sent invented keys and every bot creation was rejected as `internal.non_retryable`. Both entries are now generated from `BotRiskSchema`. Runtime validation is unchanged. See `docs/bug-reports/2026/11/29/001-create-bot-advertised-risk-keys-rejected-by-boundary.md`.

## 0.2.3-2026.11.22
### Changed
- **Tool text no longer calls initial capital "available capital".** `submit_decision` guidance, the `submit_decision.targetSize` schema entry and the `get_account_summary` no-equity fallback now tell agents to size from `equity` or `availableCapital`, and describe `initialCapital` as the configured allocation. Wording only. See `docs/bug-reports/2026/11/21/001-get-account-summary-returns-initial-capital-no-equity-or-pnl.md`; follow-ups `003` (funding) and `004` (agent shadow limit orders).
### Fixed
- **`get_account_summary` reports real equity and P&L.** It returned the static profile capital as available capital. It now returns `initialCapital`, `lifetimeRealizedPnl`, `pnlSinceCapitalChange`, `unrealizedPnlUsd`, `equity`, `availableCapital` (equity minus 1x margin, floored at 0), `drawdown`, `returnPct`, per-position marks, `fundingIncluded: false` and `asOf`, using the same `EquityTracker` math as the risk gate. The bare `capital`/`capitalAvailable` fields are removed (breaking for consumers; herobids updated). New nullable `agent_trading_profiles.capital_changed_at` (migration 0010) restarts the P&L/drawdown period on a capital edit. `get_risk_limits` drawdown now comes from the same view (dead Redis `equity:{agentId}` reader removed); `get_analytics` gains `allTime` and venue-account scoping. See `docs/bug-reports/2026/11/21/001-get-account-summary-returns-initial-capital-no-equity-or-pnl.md`.
- **`list_strategy_presets` and `change_strategy_preset` now work over the boundary.** Both always returned "preset assessment not available in this context" for a consumer call, because the boundary builds the preset-assessment context only when a venue account reaches it and the dispatcher strips payload keys a tool schema does not declare. `list_strategy_presets` now reads the venue-independent preset catalog (the same source as `get_strategy_presets`), so it needs no account and also works before an owner has one; when the catalog is missing it answers "preset catalog not available in this context". `change_strategy_preset` now declares an optional consumer-injected `venueAccountId`, as `assess_strategy_preset` already does; the tool never reads it. The LLM-facing `get_schema` entry hides the field, but the tool's `parameters` schema served over MCP `tools/list` still lists it, described as "Never an LLM input", the same as for `assess_strategy_preset`. Both changes are additive. See `docs/bug-reports/2026/11/21/002-list-and-change-strategy-preset-unavailable-without-venue-account.md`.

## 0.2.2-2026.10.16

## 0.2.0-2026.10.16

### Changed

- **An agent profile created without a mode or capital now gets operator
  defaults.** `set_agent_trading_profile` supplies `testProvisioningDefaults.defaultTestMode`
  (`paper` or `shadow`; swap venues fall back to `shadow`) and `defaultTestCapital`
  when the profile row is first created. Updates, explicit clears and replays of the
  same operation are never filled, and capital is never defaulted for a live profile.

### Removed

- `testProvisioningDefaults.defaultTestProvider` and `generatedWalletTestSetupAllowed`:
  nothing enforced them once herobids stopped creating wallets for agents.

### Fixed

- **`provision_venue_account` generate mode now stores the new wallet address
  for every venue.** Hyperliquid and 1inch accounts used to save no address, so
  `get_funding_info` returned `fundingAddress: null`. See
  `docs/bug-reports/2026/10/14/001-generate-mode-hyperliquid-funding-address-not-stored.md`.

## 0.1.6-2026.10.12

### Fixed

- Strategy preset assessment

## 0.1.5-2026.10.12

### Removed

- **The parity-drift check wrapper and CI job.** The herobids manifest reached
  zero entries, so traderton's `scripts/check-parity-drift.mjs` wrapper, the
  `parity-drift` CI job (`.github/workflows/slow-tests.yml`), the `test:slow`
  script, and the `--bump-parity-pin` / parity-gate steps in `release.sh` are all
  removed. See herobids ADR 018 and
  `docs/features/2026/10/10/001-eliminate-parity-check/000-roadmap.md`.

### Added

- **`get_strategy_presets` full-preset read tool (D2-a).** Traderton is now the
  sole authority for the strategy preset definitions. The new venue-independent
  `get_strategy_presets` read tool returns the complete `PresetEntry` catalog
  (grouped by style tier) so herobids can derive agent config without holding its
  own copy of the preset YAML. The preset wire/type surface
  (`PresetEntrySchema`, `PresetEntry`, `StyleKey`, `isStyleKey`,
  `agentStyleToPresetStyle`) moved to `@poshjosh/contracts@0.3.0`; the derivation
  (`applyPresetToAgent`, `computePresetBehaviorVersion`, `extractBehaviorFields`)
  stays local in `packages/domain/src/config/presets.ts`.

### Changed

- **`@poshjosh/contracts` v0.2.0 + v0.3.0.** Added `ScannerCandleTarget`,
  `SwapExecutionIdentity`, `scannerTargetKey`, `PriceCandle` (v0.2.0) and the
  preset wire/type surface (v0.3.0).

## 0.1.4-2026.10.12

### Added

- **Preset assessment, data-only and free (004 "Preset assessment becomes data-only and free").**
  Traderton now owns the preset-assessment and preset-change tools in the
  `crypto-trading` skill: `list_strategy_presets`, `assess_strategy_preset`
  (computed data only — evidence, per-preset scorecards and flags, no LLM ranking,
  no narrative, no billing), and `change_strategy_preset` (agent-driven
  `active_strategy` write with `source:'agent'`, a required reason, and the
  creator's preset policy enforced). The agent trading profile gains a
  creator-authored `preset_policy` (written by herobids, read-only to the agent).
  New `market_assessment_requests` (cooldown/cache bookkeeping, no billing) and
  `agent_strategy_changes` (audit trail + review-screen source) tables; the
  `market_assessment_artifacts` table drops its LLM-only columns and gains
  `evidence`/`presets`/`current_strategy`. Consumer-only read tools
  `list_agent_strategy_changes` and `get_assessment_artifact` power the review
  screen. See `docs/features/2026/10/04/004-preset-assessment-data-only/001-plan.md`.

### Changed

- **Dropped the two herobids-local worker thresholds from `agentRiskDefaults` (parity-drift epic, B4.2).**
  `agentDecisionNoContextThreshold` and `agentDecisionSwapInstrumentFormatThreshold`
  are herobids worker decision-handler hardening knobs, not traderton risk defaults.
  Removed from `AgentRiskDefaultsSchema` and `config/default.yaml` so the
  `agent-risk-defaults` parity entry stays byte-identical with herobids (15 fields).
  See `docs/features/2026/10/10/001-eliminate-parity-check/plans/B4-agent-risk-defaults-boundary-cache.md`
  (herobids path).

### Added

- **Agent-path execution-capability guard (parity-drift epic, B1.2).**
  `set_agent_trading_profile` now rejects `paper` + swap for the agent path with the
  dedicated `execution_capability.paper_swap_not_supported` code, mirroring the check
  herobids dropped from `routes/agents.ts`. The venue type derives from the venue
  account's `venue`; the check runs before any DB write.

### Removed

- **Actor-health dead copy removed (parity-drift epic, B2.2).**
  `packages/domain/src/trading/actor-health.ts` (+ test), `packages/worker/src/actor-health-publisher.ts`
  (+ test), and the quarantined `_deferred-authoring/api-routes/actor-health.ts` deleted;
  the `_deferred-authoring/README.md` row removed. No non-test importers.

- **Deleted the `tick-gates` cluster (parity-drift epic, milestone A10).**
  `packages/worker/src/tick-gates.ts`, `tick-gate-state.ts`, `tick-gate-state.test.ts`,
  `tick-message-types.test.ts` and the quarantined `_deferred-config/tick-gates.test.ts`
  had no non-test importers in traderton (herobids is the sole executor of the gating).
  The `_deferred-config/README.md` bullet naming `tick-gates.test.ts` was removed.

- **Deleted three dead domain copies (parity-drift epic, milestone A9).**
  `packages/domain/src/cost-profile.ts`, `packages/domain/src/values/instrument.ts`
  and `packages/domain/src/pagination.ts` had no non-test importers in traderton
  (the `Instrument` type, `PaginatedResponse<T>`, and the `AgentCostProfile*` /
  `resolveAgentCostProfile` symbols are unused). Barrels `packages/domain/src/index.ts`
  and `packages/domain/src/values/index.ts` pruned. The herobids parity pin in
  `.github/workflows/slow-tests.yml` is bumped to `v0.6.7`.

## 0.1.3-2026.10.09

## 0.1.2-2026.10.09

### Fixed
- **Staging and production Terraform runs no longer trip over each other on the operator machine.** `terraform_output` (used by `scripts/deploy.sh`) and `plan-apply.sh` re-inited the shared `infra/hetzner/.terraform/` with the env's state key. `init` then rejected the other env's leftover workspace selection (`Currently selected workspace "production" does not exist`). Both now use a per-env data dir, `infra/hetzner/.terraform-envs/<env>/` (gitignored), and ignore inherited `TF_WORKSPACE` / `TF_CLI_ARGS*`. `terraform_output` no longer creates a missing workspace; it tells you to run `plan-apply.sh` first. New offline test `infra/hetzner/tests/terraform-env-isolation.sh`. See `docs/bug-reports/2026/10/08/001-terraform-output-shares-data-dir-across-envs.md`.

## 0.1.1-2026.10.07
## 0.1.0-2026.10.06

### Added

- **Legal pages on the public site.** `site/legal/privacy-policy.html` and `site/legal/user-agreement.html` carry the trading-specific legal clauses (trading data, venue disclosures, regulatory retention, trading decisions/risk, no-advice/no-guarantees, Test/Live execution-mode definitions, limitation of liability) so Traderton — as the actual trading-infrastructure provider — owns this disclosure rather than the operator platform (herobids). Linked from the footer of every site page; a `legal/index.html` avoids a raw directory listing. `infra/hetzner/tests/site-isolation.sh` asserts both routes return 200. A clause-by-clause mapping against herobids' `trading-wording-audit.md` rows #47–#60 is recorded in `docs/features/pending/trading-legal-pages-and-wording-receiver/002-clause-mapping.md`, confirming full coverage so herobids can safely remove the equivalent clauses from its own legal pages.

### Fixed

- **Protective `watch_token` calls now link to positions opened through `submit_decision`.** Auto-link (no `coverage.targetPosition`) used to match only on canonical instrument identity, which production positions never carry (`instrument_id` is null; `instruments.id` is a UUID), so `stop_loss` / `take_profit` / `exit` watches without an explicit target were rejected. It now falls back to venue + symbol on the venue the watch is priced on, narrowed by the side the purpose implies (`stop_loss` below = long, above = short; `take_profit` the reverse), and links only on exactly one match. An explicit `coverage.targetPosition.instrumentId` no longer vetoes a match when the stored position has none. Protective rejections now list the caller's open positions (`venue symbol side`) to retry with. Tool descriptions are updated to match. No schema, database or position-writer change; swap-venue positions still need an explicit `coverage.targetPosition`. See `docs/bug-reports/2026/10/06/001-protective-watch-cannot-link-decision-intake-positions.md`.

## 0.0.4-2026.10.05

### Changed
- **The MCP route (`POST /internal/v1/mcp`) is always mounted; `BOUNDARY_MCP_ENABLED` is removed.** herobids discovers each skill's tools over MCP `tools/list`, so a boundary started without the route (the old default) gave agents no trading tools. That was the staging failure in herobids bug 005. Tool calls still use REST. A leftover `BOUNDARY_MCP_ENABLED` in an env now has no effect; remove it from staging/prod envs (the transitional startup warning has been removed now that it's safe to assume no deployment still needs it).

## 0.0.3-2026.10.05

### Added

- **Wave E — actor events + lifecycle (Traderton side).** Restores the actor callbacks that were stubbed when trading moved out of herobids.
  - **E2 — bot status truth + restart survival:** explicit `stop_bot`/drive-target stops mark the row stopped before enqueuing; one shared running-bot loader rehydrates `running` bots on boot (worker + boundary); bot failure callbacks persist status (`onStartFailed`/`onCrashed` → crashed, `onHalted` → stopped), while graceful shutdown leaves rows `running` (resume ruling); the boundary now shuts down cleanly on SIGTERM/SIGINT.
  - **E3-T — consumer event channel (producer side):** a dedicated `consumer_notifications` outbox table + repository, a best-effort notifier wired into the agent and bot actors (scan completions, wakes, forwarded journal events, bot/agent status), the system-only `scan_consumer_notifications` read tool, and a retention prune loop.
  - **E1-T — agent scan loop + lifecycle:** the agent trading profile gains a creator/active strategy ownership split (`scan_mode`/`creator_strategy`/`active_strategy`, parity-tested against herobids preset resolution); an `agentScanner` operator config block; `agent_scan_candidates`/`agent_scan_metrics` persistence with retention; the hybrid technical scan loop wired into the agent actor; and consumer-only `start_agent_actor`/`stop_agent_actor` tools backed by an `agent_actor_runs` table with cascade-stop, boot rehydrate, and an orphan sweep.
  - Herobids-side relay/profile wiring (E3-H, E1-H) is gated behind a human go and not included. See `docs/features/2026/10/04/001-wave-e-actor-events-and-lifecycle/`.
- **Agent-actor lease + owner routing — multi-replica boundary safety (Wave E E4).** Running more than one `boundary` replica is now safe for agent actors (as it already was for bots). Each agent actor is owned by exactly one replica via a Redis lease (`lease:instance:agent:{agentId}`, 30s TTL, auto-renewed); the lazy ensure, boot rehydrate, and orphan sweep acquire it before constructing, and a replica that loses the race is a no-op. A `submit_decision` for a non-owned agent is forwarded to the owner's command list (`agent-actor:cmd:{workerId}`) and the owner writes the reply on the shared reply key the tool already waits on; an `agent-actor:stop:*` subscriber mirrors the bot stop signal. On owner death the lease expires and a surviving replica's sweep takes over within ≤ TTL + sweep interval. Proven by a two-replica integration test over real Redis + Postgres. See `docs/features/2026/10/04/002-agent-actor-lease-and-routing/001-plan.md`.
- **`journal_events` retention + partitioning (Wave E E5).** The append-only audit log is now RANGE-partitioned by month on `created_at` (composite PK `(id, created_at)`, a DEFAULT catch-all partition), with a boundary maintenance loop — single-flight across replicas via a dedicated Redis lease — that provisions future partitions ahead and, only when `journal.retention.auditRetentionMonths` is set, drops whole-month partitions past the cutoff (optionally archiving each to a gzip CSV first). Backtest-bearing partitions are exempt unless `backtestRetentionMonths` is set. Defaults keep everything (`null`), so the mechanism ships without waiting on the retention-policy decision. Operator config under `journal.retention.*`; ops docs in `007`. See `docs/features/2026/10/04/003-journal-retention/001-plan.md`.
- **Opt-in position marks on `get_agent_positions`.** New `includeMarks?: boolean` param (default `false`). When `true`, every returned row carries `markPrice`, `unrealizedPnl` (full precision) and `markedAt` (ISO); only open, non-flat rows are marked, and closed/flat/unmarkable rows get nulls. Marking is best-effort (bounded by a short internal deadline, deduped per asset) and never fails the read — base rows stay byte-identical when the param is absent or `false`. See `packages/worker/src/tools/position-marks.ts` and `docs/features/initial/005-consumer-boundary-contract.md`.
- **Canonical trading reference docs (herobids Phase 2, Step 6).** `docs/reference/*` now owns the trading venue guides (Hyperliquid/Bybit/Jupiter/1inch + funding-wallets), the crypto-ecosystem reference, and a trading glossary — moved from the herobids host platform so Traderton owns the trading product's reference material.
- **Minimal public site (Step 7).** Static `staging.traderton.com` site under `site/` (product identity, docs/venue guides, service status) with a local-only serving stack (`infra/hetzner/compose.site-local.yaml`) and an execution-boundary isolation test (`infra/hetzner/tests/site-isolation.sh`). Publishing (DNS/TLS/deploy) is prepared but not executed — see `docs/features/2026/10/01/001-minimal-public-site/002-publish-prep.md`.
- infrastructure code to infra/hetzner
- Live signed-call integration suite (`packages/boundary/src/boundary.live.integration.test.ts`) + runner `scripts/shell/tests/run-live-boundary.sh` — drives the full signed contract (HMAC auth, envelope validation, deadline, status, `submit_decision` dry-run) against a deployed boundary over HTTPS.

### Fixed

- Staging `boundary` container could not reach Postgres — `DATABASE_URL` was derived in `deploy.sh` but never injected into the `boundary` compose service (only `migrate` had it), so DB-touching calls fell back to `config/default.yaml`'s `localhost:5432` and failed with `ECONNREFUSED`. See `docs/bug-reports/2026/09/26/001-boundary-missing-database-url.md`.

## 0.0.2-2026.09.24

### Changed

- Split env files by role: `.env.example` (boundary/runtime), `.env.ops.*.example` (operator/test/validator credentials). Local test/validator scripts now default to `.env.ops.dev`.
- `validate-1inch-launch.ts` emits a WARN (not FAIL) when `ONEINCH_ROUTER_ADDRESS` is unset.
- `run-extra-tests.sh` summary distinguishes executed vs skipped vs failed suites.

### Added

- Drift test coverage for the `.env.ops.*.example` twins.
- CHANGELOG.md

## 0.0.1

### Added

- initial commit
