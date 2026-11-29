# Bug Report: `create_bot` advertises risk keys the boundary rejects, so every bot creation fails

- **Status:** FIXED in code (2026-11-29), in both repos. Not yet live: the Traderton boundary container runs a prebuilt image and must be rebuilt before the fix takes effect. Not verified against the running stack.
- **Severity:** High. Bot creation is the core coordinator action and fails on every attempt with no workaround. The agent loops on `list_bots` and `create_bot`.
- **Date:** 2026-11-29
- **Environment:** local docker compose stack (`traderton_xstack-boundary-1`, `herobids-worker-1`). Agent `crypto-trading-bot-coord` (`4530be90-88a7-47ab-88fa-79b402e8e2f1`).
- **Companion reports:**
  - `herobids/docs/bug-reports/2026/11/29/002-create-bot-reports-success-before-validation.md` (failures never reach the agent).
  - `herobids/docs/bug-reports/2026/11/29/001-ai-config-generator-suggests-takeprofitpct-under-risk.md` (the generator's risk suggestion, same drift).

## Summary
The published tool schema for `create_bot.config.risk` (and `adjust_bot_config.config.risk`) did not match the strict `BotRiskSchema` the boundary validates against. The schema allowed unknown keys (`.passthrough()`) and advertised `takeProfitPct` and `maxLeverage`, which the boundary rejects. The model followed the schema but also invented `maxPositionSizeUsd`, `stopLossBps` and `takeProfitBps`. The boundary rejected every call.

## Root Cause
1. **The advertised risk schema drifted from the validator.**
   - `packages/domain/src/tool-schemas.ts`: the `create_bot.config.risk` and `adjust_bot_config.config.risk` entries were hand-written as `z.object({ maxPositionSizePct, stopLossPct, takeProfitPct, maxDrawdownPct, maxLeverage }).passthrough()`.
   - `packages/domain/src/config/schema.ts` `BotRiskSchema` (~L739-750) is `.strict()` and has no `takeProfitPct` or `maxLeverage`. Its keys are `maxPositionSizePct`, `maxOpenPositions`, `stopLossPct`, `stopLossCooldownMs`, `dailyMaxLossPct`, `maxDrawdownPct`, `maxNewPositionsPerDay`, `avoidParabolicMovePct`, `maxOrderNotional`.
   - `.passthrough()` told the model that extra keys were allowed. The validator then rejected them.
2. **The model invented keys.** Requests carried `maxPositionSizeUsd`, `stopLossBps` and `takeProfitBps`. These names appear nowhere in the repos. The schema gave no clear list of accepted keys to copy from.
3. **Rejection is non-retryable.** The boundary returned `internal.non_retryable`, so the same call was repeated without change.

## Evidence
Boundary log (ANSI codes stripped), repeated on every attempt:
```
Bot create_bot rejected by trading boundary: Bot config is invalid: risk: Unrecognized key(s) in object: 'maxPositionSizeUsd', 'stopLossBps', 'takeProfitBps' (internal.non_retryable)
```
Worker log (`herobids-worker-1`): `[ERROR] (agent-message-broker): Message processing failed` with the same message.
Coordinator log for the session: 83 `list_bots` calls and 15 `create_bot` calls in one tick. `child_agent_limit = 0`, so the coordinator could not delegate.

## Why it was not caught
- `BotRiskSchema` is strict, but the advertised schema was a separate hand-written copy with `.passthrough()`. No test compared the two.
- The boundary rejects at runtime, so the advertised schema looked valid to any reviewer.

## Fix
- `packages/domain/src/tool-schemas.ts`: both `risk` entries are now generated from `BotRiskSchema` with `zodToJsonSchemaSimple(BotRiskSchema)`. The hand-written copies and `.passthrough()` are removed. The descriptions list the accepted keys. The example uses only accepted keys (`maxOrderNotional` replaces `takeProfitPct`).
- Herobids agents do not read this copy. They get `get_schema` from herobids `packages/domain/src/tool-schemas.ts`, which had the same drift. It is fixed the same way there: both `risk` entries use `BotRiskSchema`. The herobids worker's `create_bot` and `adjust_bot_config` tool parameters also validate `config.risk` with `BotRiskSchema` (they were `z.record(z.unknown())`), so a bad key fails before dispatch, in the same turn. Regression tests: herobids `apps/worker/src/tools/bots.test.ts` and `schema.test.ts`.
- `packages/domain/src/tool-schemas.test.ts` (new, 3 tests): the advertised keys match `BotRiskSchema.shape` for both risk entries, and the create example parses against `BotRiskSchema`.
- Runtime validation is unchanged. `BotRiskSchema` was already strict. Only the advertised schema changed, so models stop being told that unknown keys are allowed.

## Files Changed
- `packages/domain/src/tool-schemas.ts` (modified)
- `packages/domain/src/tool-schemas.test.ts` (new)
- `CHANGELOG.md` (Unreleased entry)

## Verification
- `packages/domain`: `npx vitest run` on `tool-schemas`, `schema` and `preset-assessment` tests: 91/91 pass, including the 3 new tests.
- `packages/domain`: `npx tsc --noEmit` exit 0. Root `pnpm lint` (`tsc --noEmit`) clean.
- `packages/worker`: `bots.test.ts` and `drive-target.test.ts`: 188/188 pass.
- Not verified live. The boundary image must be rebuilt, then the coordinator's `create_bot` should succeed or return a clear schema error.

## Follow-ups
- Rebuild and restart the Traderton boundary service (`docker compose build boundary` then up) to deploy the fix.
- Add a guard that fails the build when a published tool schema is not derived from its validator (or add a test per entry for every tool that wraps a strict validator).
- Herobids side: failures still do not reach the agent. See herobids `002`.
