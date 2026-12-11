# Bug Report: bot strategy params are not validated at creation, and halts hide the cause from the agent

- **Status:** FIXED in code (2026-12-11), in both repos. Not yet live. The boundary image must be rebuilt and the local stack reset before the fix takes effect. Not verified against the running stack (Postgres was down during verification).
- **Severity:** High. Every bot created with the advertised params halts within seconds. The agent gets only a generic reason and cannot tell what to fix.
- **Date:** 2026-12-11
- **Environment:** local docker compose stack (`herobids-worker-1`, Traderton boundary). Agent `3f1e3560-f58e-47df-bbba-c4ec6d2ea028`, three bots.
- **Related:**
  - `traderton/docs/bug-reports/2026/11/29/001-create-bot-advertised-risk-keys-rejected-by-boundary.md` (the same drift pattern for `risk`).
  - `herobids/docs/bug-reports/2026/11/29/002-create-bot-reports-success-before-validation.md` (OPEN. `create_bot` still returns success before the boundary validates, so rejections at create time never reach the agent).

## Summary
The agent created three bots with `strategy.params` that the runtime cannot use. `create_bot` accepted them. Each bot halted on its first tick with `bot_halted_error_limit`. The agent reported that the `$500 max order notional` was the likely cause. The docker logs show the real cause was `strategy.config_invalid`, with the circuit-breaker threshold for that code set to 1.

Four things combined:
1. The params the agent was told to use (`get_schema("strategy-schemas")` and the herobids `create_bot` schema) used keys that do not exist in the runtime contract.
2. The mechanical params schema silently stripped unknown keys, so the bot was accepted with required fields missing.
3. Creation did not validate the mechanical params. Only the generic path ran.
4. On halt, the cause message was dropped. The agent only saw `bot_halted_error_limit`.

## Root Cause
1. **Advertised params drifted from the runtime contract.**
   - herobids `packages/domain/src/tool-schemas.ts` advertised `lookbackPeriod`, `signalThreshold` and `rsiPeriod` for `create_bot.config.strategy.params`. None is a runtime key. Required keys `stopLossPct` and `positionSize` were not listed.
   - herobids `apps/api/src/routes/strategy-schemas.ts` (`get_schema("strategy-schemas")`) advertised the same wrong keys for momentum, range, contrarian, swing and scalper. It described the params as "use these to populate create_bot.config.strategy.params".
   - herobids `apps/api/src/__tests__/functional/bots-lifecycle.test.ts` used `lookbackPeriods` in its fixtures.
2. **Unknown keys were stripped, not rejected.**
   - traderton `packages/domain/src/config/schema.ts` `MechanicalParamsSchema` was a non-strict `z.object`. Zod removes unknown keys without an error, so `emaFast`, `emaSlow`, `emaTrend`, `adxMin` and `rsiPeriod` were dropped silently.
   - Its nested `indicators` used the lenient `IndicatorConfigSchema`.
3. **Creation did not run the mechanical param checks.**
   - `StrategySchema` already ran `validateStrategyParams`. `MechanicalStrategySchema`, which `BotConfigSchema` uses for bots, did not.
   - `create_bot` in traderton `packages/worker/src/tools/bots.ts` (~L1201) only ran the generic parse, so bots with missing required params were persisted.
4. **The halt cause was dropped.**
   - traderton `packages/worker/src/trading-actor.ts` (~L1766) produced a Zod message with field paths, but `onHalted` took only the bot id.
   - `create-trading-runtime.ts` `onHalted` therefore sent `bot_status` with only the reason, and the herobids relay and agent state had no field for the cause.

## Facts & Evidence
- Docker log for each of the three bots, repeated on every start: `strategy.config_invalid` with `consecutiveErrors: 1, threshold: 1`, then `bot_halted_error_limit`. The `$500` max order notional was not involved.
- Stored `strategy.params` for the agent's bots were `{adxMin, emaFast, emaSlow, emaTrend, rsiPeriod, takeProfitPct}`.
  - Missing required: `stopLossPct`, `positionSize`.
  - `emaFast`, `emaSlow`, `emaTrend` and `adxMin` belong to the agent-side `RegimeParamsSchema`, not to the mechanical runtime.
  - `rsiPeriod` should be `indicators.rsi.period`.
- Secondary WARN, not the halt cause: `fetchTicker` failed with `hyperliquid does not have market symbol ETH`. The symbol contract at create time is still unresolved (see Follow-ups).
- Config: `config/default.yaml` sets the `strategy.config_invalid` threshold to 1 and `execution_error` to 5. The first config error halts the bot.
- Verified the unknown-key claim: unknown keys are stripped with no error under the old schema. All three shipped preset YAMLs (`config/strategy-presets/{economy,standard,premium}.yaml`) use only valid keys, so the fix does not break them.

## Decision
- The mechanical params contract is strict. Anything that does not meet the schema is rejected, not stripped.
- Creation validates mechanical params with field-level messages.
- The halt reason includes the cause code and message, and the agent sees it.
- The advertised schema is derived from the real contract. One mechanical contract covers every non-DCA strategy type, because the runtime has one.

## Fix
Traderton:
- `packages/domain/src/config/schema.ts`:
  - `MechanicalParamsSchema` is `.strict()`. Its `indicators` is `IndicatorConfigSchema.strict()`. The shared `IndicatorConfigSchema` is unchanged, so the agent-side schema is unaffected.
  - `MechanicalStrategySchema` has a `.superRefine` that calls `validateStrategyParams` for non-DCA types. `BotConfigSchema` therefore rejects bad params at creation.
- `packages/worker/src/trading-actor.ts`: exports `BotHaltDetail {code, message}`. `onHalted(botId, detail)` passes the code and the Zod message.
- `packages/worker/src/composition/create-trading-runtime.ts` and `consumer-notifier.ts`: `bot_status` carries optional `errorCode` and `errorMessage`.
- Tests: `mechanical-only.test.ts` (three new rejection and acceptance cases), `schema.test.ts` fixtures, `create-trading-runtime.test.ts` halt assertions, and `bots.test.ts` and `drive-target.test.ts` fixtures now carry valid params.

herobids:
- `packages/domain/src/tool-schemas.ts`: `create_bot` and `adjust_bot_config` `strategy.params` now describe the real contract. Required `stopLossPct`, `takeProfitPct`, `positionSize`. `additionalProperties: false`. Version 1.1.0.
- `apps/api/src/routes/strategy-schemas.ts`: one `MECHANICAL_PARAMS_SCHEMA` and `MECHANICAL_PRESET` shared by the five non-DCA types. Each entry keeps its own description. DCA is unchanged.
- `apps/api/src/__tests__/functional/bots-lifecycle.test.ts`: fixtures use real keys.
- `packages/domain/src/agent-protocol.ts` (`InstanceStatusPayloadSchema`) and `apps/worker/src/agents/actor-event-relay.ts`: optional `errorCode` and `errorMessage`, forwarded from the bot_status event.
- `apps/worker/src/runtime-composition.ts`: the `instance.status` summary becomes `Platform status: <reason> (<code>: <message>)`.
- Test: `actor-event-relay.test.ts` covers the forwarding of `errorCode` and `errorMessage`.

## Verification
- herobids: `pnpm lint` (`tsc --noEmit`) clean. Passing: `actor-event-relay.test.ts` (15), `agent-protocol.test.ts` (53), `bots.test.ts` (28), `blueprints.test.ts` (54), `tools.test.ts` (42).
- Traderton: `tsc --build` clean. Vitest for `packages/domain/src/config`, `packages/worker/src/tools/bots.test.ts` and `packages/worker/src/composition` pass (11 files, 358 tests).
- Not verified live. Postgres was down, so the stored-bot read path and the create-time rejection were not exercised against the running stack.

## Known gaps and follow-ups
1. **Create-time feedback to the agent (herobids 002).** `create_bot` still returns `success: true` before the boundary validates. A rejection at create time still does not reach the agent. This is the largest remaining gap. It needs the reply-channel fix (Option A in report 002).
2. **Symbol contract.** The agent passed `ETH`, but the market is `ETH/USDC:USDC` in unified format. Create-time symbol validation with candidate suggestions is not done. It needs a live check, because it depends on the venue market list.
3. **DCA registry.** `packages/domain/src/config/strategy-parameters.ts` registers DCA with an empty strict schema. The real `DcaParamsSchema` in `packages/strategy/src/dca-strategy.ts` requires `amountPerBuy`. DCA is skipped by the new refinement until these are reconciled.
4. **Nested indicator strictness.** Only the top-level `indicators` is strict. Keys inside `rsi`, `macd` and the rest remain lenient.
5. **Stored invalid bots.** `MechanicalParamsSchema` is now strict, so stored bots with invalid params fail the config read in `tools/bots.ts`, `create-trading-runtime.ts` and `drive-target.ts`. They were already non-startable. Decide whether to migrate or to reject them explicitly.
6. **Existing manage_bot rate-limit values.** Stored agent `toolPolicy` copies `manage_bot {maxPerMinute: 5}`. Changing the default does not change existing agents.
7. **Test fixtures.** Some unadvertised fixtures still use old keys (`bots.test.ts`, `agent-create-normalization.test.ts`, `schema.test.ts` in herobids). They do not affect the contract, so they were left alone.
8. **Pre-existing ENOENT failures.** `strategy-presets` path tests in `packages/domain` and `packages/worker` still fail because the YAML is not where the tests expect. They are unrelated to this fix.

## Next steps
- Rebuild the Traderton boundary image and the herobids images, reset the stack, and restart.
- Re-create the bots and confirm that bad params are rejected with field-level messages and that valid bots run.
