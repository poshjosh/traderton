import { describe, it, expect, vi, afterEach } from 'vitest';
import type { ToolContext } from '@traderton/domain';
import { AGENT_MESSAGE_TYPES } from '@traderton/domain';
import { FillRepository, PositionRepository, PgJournal, DecisionRepository, DecisionFailureRepository, ConsumerNotificationRepository } from '@traderton/db';
import { botManagementTools } from './bots.js';

/** Minimal valid mechanical params (stopLossPct / takeProfitPct / positionSize are required). */
const MECH_PARAMS = { stopLossPct: 3, takeProfitPct: 8, positionSize: '5' };

const createBotTool = botManagementTools.find((t) => t.name === 'create_bot')!;
const adjustBotConfigTool = botManagementTools.find((t) => t.name === 'adjust_bot_config')!;
const listOwnerBotsTool = botManagementTools.find((t) => t.name === 'list_owner_bots')!;
const getOwnerBotStatusTool = botManagementTools.find((t) => t.name === 'get_owner_bot_status')!;
const getOwnerBotCostsTool = botManagementTools.find((t) => t.name === 'get_owner_bot_costs')!;
const getOwnerBotSessionsTool = botManagementTools.find((t) => t.name === 'get_owner_bot_sessions')!;
const getOwnerBotJournalSummaryTool = botManagementTools.find((t) => t.name === 'get_owner_bot_journal_summary')!;
const getOwnerBotJournalTool = botManagementTools.find((t) => t.name === 'get_owner_bot_journal')!;
const scanTradeEventsTool = botManagementTools.find((t) => t.name === 'scan_trade_events')!;
const getEventsByIdsTool = botManagementTools.find((t) => t.name === 'get_events_by_ids')!;
const getEventByIdTool = botManagementTools.find((t) => t.name === 'get_event_by_id')!;
const scanConsumerNotificationsTool = botManagementTools.find((t) => t.name === 'scan_consumer_notifications')!;
const deleteBotTool = botManagementTools.find((t) => t.name === 'delete_bot')!;
const instantiateBotTool = botManagementTools.find((t) => t.name === 'instantiate_bot')!;
const getAgentFillsTool = botManagementTools.find((t) => t.name === 'get_agent_fills')!;
const getAgentJournalEventsTool = botManagementTools.find((t) => t.name === 'get_agent_journal_events')!;
const getAgentPositionsTool = botManagementTools.find((t) => t.name === 'get_agent_positions')!;
const getAgentDecisionsTool = botManagementTools.find((t) => t.name === 'get_agent_decisions')!;
const getAgentDecisionFailuresTool = botManagementTools.find((t) => t.name === 'get_agent_decision_failures')!;
const getAgentVenueBindingTool = botManagementTools.find((t) => t.name === 'get_agent_venue_binding')!;
const getOwnerBotFillsTool = botManagementTools.find((t) => t.name === 'get_owner_bot_fills')!;
const getOwnerBotPositionsTool = botManagementTools.find((t) => t.name === 'get_owner_bot_positions')!;
const getOwnerFillsTool = botManagementTools.find((t) => t.name === 'get_owner_fills')!;
const getOwnerPositionsTool = botManagementTools.find((t) => t.name === 'get_owner_positions')!;
const getOwnerJournalTool = botManagementTools.find((t) => t.name === 'get_owner_journal')!;
const getOwnerBotReconciliationEventsTool = botManagementTools.find((t) => t.name === 'get_owner_bot_reconciliation_events')!;

function makeCtx(overrides: Partial<ToolContext> = {}): ToolContext {
  return {
    agentId: 'agent-1',
    sessionId: 'session-1',
    phase: 'scout',
    executionMode: 'paper',
    redis: {
      hset: vi.fn(async () => 1),
      hget: vi.fn(async () => null),
      hgetall: vi.fn(async () => null),
      hdel: vi.fn(async () => 0),
      publish: vi.fn(async () => 0),
    },
    publishToInbound: vi.fn(async () => undefined),
    ...overrides,
  };
}

function makeBotRecord(overrides: Partial<{
  id: string;
  status: string;
  config: Record<string, unknown>;
  venueAccountId: string;
  creatorType: string;
  creatorId: string;
  ownerId: string;
  startedAt: Date | null;
  stoppedAt: Date | null;
  createdAt: Date;
}> = {}) {
  return {
    id: 'bot-1',
    status: 'running',
    config: { execution: { mode: 'paper' }, symbol: 'SOL/USDC' },
    venueAccountId: 'va-1',
    creatorType: 'agent',
    creatorId: 'agent-1',
    ownerId: 'owner-1',
    startedAt: null,
    stoppedAt: null,
    createdAt: new Date(),
    ...overrides,
  };
}

// ── create_bot — synchronous botId + capability rejection (A1 / B1) ─────────

describe('create_bot — returns the synchronous botId (A1)', () => {
  const validConfig = {
    symbol: 'BTC-USDC',
    strategy: { type: 'momentum', decisionMode: 'mechanical', params: MECH_PARAMS },
    execution: { mode: 'paper' },
  };

  it('surfaces data.botId from the publishToInbound create result', async () => {
    const publishToInbound = vi.fn(async () => ({ botId: 'bot-created-1' }));
    const ctx = makeCtx({ publishToInbound });

    const result = await createBotTool.execute({ config: validConfig }, ctx);

    expect(result.success).toBe(true);
    expect(publishToInbound).toHaveBeenCalledTimes(1);
    const [type, payload] = publishToInbound.mock.calls[0];
    expect(type).toBe(AGENT_MESSAGE_TYPES.MANAGE_BOT);
    expect((payload as Record<string, unknown>).action).toBe('create_and_start');
    const data = result.data as { ok: boolean; botId?: string; note: string };
    expect(data.ok).toBe(true);
    expect(data.botId).toBe('bot-created-1');
    // The corrected note reflects that the row + id are synchronous — only the
    // actor start is deferred. It must NOT repeat the old misleading claim that
    // the bot only shows up (with no id) on the next tick.
    expect(data.note).not.toMatch(/see it in the bot list on the next tick/);
    expect(data.note).toMatch(/available now/i);
  });

  it('dryRun previews without creating (unchanged) — no publishToInbound', async () => {
    const publishToInbound = vi.fn(async () => ({ botId: 'should-not-happen' }));
    const ctx = makeCtx({ publishToInbound });

    const result = await createBotTool.execute({ config: validConfig, dryRun: true }, ctx);

    expect(result.success).toBe(true);
    expect(publishToInbound).not.toHaveBeenCalled();
    const data = result.data as { dryRun: boolean };
    expect(data.dryRun).toBe(true);
  });

  // B1: the drive path throws a dedicated `execution_capability.*` error for
  // paper+swap; create_bot surfaces it as a content-level failure (fault:false)
  // carrying the dedicated errorCode, so the boundary maps it to a 400
  // (validation.invalid_payload) with the paper_swap identity in details.errorCode.
  it('maps a paper+swap capability rejection to a fault:false failure with the dedicated code', async () => {
    const capError = new Error('Paper mode is not supported for swap venues — use shadow or live') as Error & { code?: string };
    capError.code = 'execution_capability.paper_swap_not_supported';
    const publishToInbound = vi.fn(async () => { throw capError; });
    const ctx = makeCtx({ publishToInbound });

    const result = await createBotTool.execute({ config: validConfig }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('execution_capability.paper_swap_not_supported');
    expect(result.error).toMatch(/paper mode is not supported for swap venues/i);
  });

  it('re-throws a non-capability error unchanged (→ boundary internal.non_retryable)', async () => {
    const publishToInbound = vi.fn(async () => { throw new Error('bot_limit_unavailable: not configured'); });
    const ctx = makeCtx({ publishToInbound });

    await expect(createBotTool.execute({ config: validConfig }, ctx)).rejects.toThrow(/bot_limit_unavailable/);
  });
});

describe('create_bot / adjust_bot_config — risk parameters use the strict BotRiskSchema', () => {
  const createBotTool = botManagementTools.find((t) => t.name === 'create_bot')!;
  const validConfig = {
    symbol: 'BTC-USDC',
    strategy: { type: 'momentum', decisionMode: 'mechanical', params: MECH_PARAMS },
    execution: { mode: 'paper' },
  };
  const unknownRiskKeys = { maxPositionSizeUsd: 100, stopLossBps: 50, takeProfitBps: 100 };

  it('create_bot rejects risk keys the boundary does not accept', () => {
    const parsed = createBotTool.parametersSchema.safeParse({ config: { ...validConfig, risk: unknownRiskKeys } });

    expect(parsed.success).toBe(false);
  });

  it('adjust_bot_config rejects risk keys the boundary does not accept', () => {
    const parsed = adjustBotConfigTool.parametersSchema.safeParse({ botId: 'bot-1', config: { risk: unknownRiskKeys } });

    expect(parsed.success).toBe(false);
  });

  it('create_bot accepts a known risk key', () => {
    const parsed = createBotTool.parametersSchema.safeParse({ config: { ...validConfig, risk: { maxOpenPositions: 2 } } });

    expect(parsed.success).toBe(true);
  });
});

describe('adjust_bot_config — mode-rank enforcement', () => {
  // ── Mode escalation rejections ─────────────────────────────────────────

  it('rejects paper agent adjusting bot to shadow mode', async () => {
    const ctx = makeCtx({
      executionMode: 'paper',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig: vi.fn(async () => undefined),
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'shadow' } } },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.error).toContain('shadow');
    expect(result.error).toContain('paper');
  });

  it('rejects paper agent adjusting bot to live mode', async () => {
    const ctx = makeCtx({
      executionMode: 'paper',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig: vi.fn(async () => undefined),
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'live' } } },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.error).toContain('live');
    expect(result.error).toContain('paper');
  });

  it('rejects shadow agent adjusting bot to live mode', async () => {
    const ctx = makeCtx({
      executionMode: 'shadow',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig: vi.fn(async () => undefined),
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'live' } } },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.error).toContain('live');
    expect(result.error).toContain('paper');
    expect(result.error).toContain('shadow');
  });

  // ── Allowed adjustments ────────────────────────────────────────────────

  it('allows paper agent adjusting bot to paper mode', async () => {
    const updateBotConfig = vi.fn(async () => undefined);
    const ctx = makeCtx({
      executionMode: 'paper',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig,
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'paper' } } },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(updateBotConfig).toHaveBeenCalledTimes(1);
  });

  it('allows shadow agent adjusting bot to shadow mode', async () => {
    const updateBotConfig = vi.fn(async () => undefined);
    const ctx = makeCtx({
      executionMode: 'shadow',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord({ config: { execution: { mode: 'shadow' }, symbol: 'SOL/USDC' } })),
        updateBotConfig,
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'shadow' } } },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(updateBotConfig).toHaveBeenCalledTimes(1);
  });

  it('allows shadow agent to downgrade bot to paper mode', async () => {
    const updateBotConfig = vi.fn(async () => undefined);
    const ctx = makeCtx({
      executionMode: 'shadow',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig,
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'paper' } } },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(updateBotConfig).toHaveBeenCalledTimes(1);
  });

  it('allows live agent adjusting bot to any mode', async () => {
    const updateBotConfig = vi.fn(async () => undefined);
    const ctx = makeCtx({
      executionMode: 'live',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig,
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'live' } } },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(updateBotConfig).toHaveBeenCalledTimes(1);
  });

  // ── No execution.mode in adjustment ─────────────────────────────────────

  it('no-op when execution.mode is absent from the adjustment', async () => {
    const updateBotConfig = vi.fn(async () => undefined);
    const ctx = makeCtx({
      executionMode: 'paper',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord()),
        updateBotConfig,
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { symbol: 'BTC/USDC' } },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(updateBotConfig).toHaveBeenCalledTimes(1);
  });

  // ── Ownership check (existing behaviour, unchanged) ────────────────────

  it('rejects when bot is not owned by the agent', async () => {
    const ctx = makeCtx({
      executionMode: 'paper',
      botRepo: {
        getBotById: vi.fn(async () => makeBotRecord({ creatorId: 'other-agent' })),
        updateBotConfig: vi.fn(async () => undefined),
      } as unknown as ToolContext['botRepo'],
    });

    const result = await adjustBotConfigTool.execute(
      { botId: 'bot-1', config: { execution: { mode: 'paper' } } },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.error).toContain('not owned');
  });
});

// ── Owner-scoped reads (list_owner_bots / get_owner_bot_status) ─────────────
//
// These scope on ctx.ownerId (the tenancy boundary), NOT ('agent', ctx.agentId).
// They return the SAME payload shapes as list_bots / get_bot_status.

describe('list_owner_bots — owner-scoped list', () => {
  it('scopes on ctx.ownerId and returns the list_bots parity payload', async () => {
    const getBotsByOwner = vi.fn(async () => [
      makeBotRecord({ id: 'bot-a', ownerId: 'owner-1', creatorType: 'agent' }),
      // A bot created by a different actor type still belongs to the owner —
      // owner-scoping does NOT filter by creatorType.
      makeBotRecord({ id: 'bot-b', ownerId: 'owner-1', creatorType: 'user', config: { symbol: 'BTC/USDC' } }),
    ]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: {
        getBotsByOwner,
        getBotsByCreator: vi.fn(),
      } as unknown as ToolContext['botRepo'],
    });

    const result = await listOwnerBotsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(getBotsByOwner).toHaveBeenCalledWith('owner-1', undefined);
    const data = result.data as { ok: boolean; bots: Array<Record<string, unknown>> };
    expect(data.ok).toBe(true);
    expect(data.bots).toHaveLength(2);
    // Owner-scoped shape (C): the list_bots parity fields PLUS the additive
    // creatorType + creatorId AND the additive venueAccountId + startedAt +
    // stoppedAt (the intentional divergence from agent-scoped list_bots —
    // 004 ruling 4).
    expect(Object.keys(data.bots[0]).sort()).toEqual(
      ['createdAt', 'creatorId', 'creatorType', 'id', 'startedAt', 'status', 'stoppedAt', 'strategyPreset', 'symbol', 'venueAccountId'].sort(),
    );
    expect(data.bots[0].id).toBe('bot-a');
    expect(data.bots[0].creatorType).toBe('agent');
    expect(data.bots[1].id).toBe('bot-b');
    expect(data.bots[1].symbol).toBe('BTC/USDC');
    // Owner-scoping does NOT filter by creatorType — a user-created bot surfaces
    // its own creatorType.
    expect(data.bots[1].creatorType).toBe('user');
    // The additive columns map straight from the bot record (makeBotRecord sets
    // venueAccountId: 'va-1', startedAt/stoppedAt: null). startedAt/stoppedAt are
    // ISO strings or null (matching the createdAt convention on the same map).
    expect(data.bots[0].venueAccountId).toBe('va-1');
    expect(data.bots[0].startedAt).toBeNull();
    expect(data.bots[0].stoppedAt).toBeNull();
  });

  it('passes a since date derived from days', async () => {
    const getBotsByOwner = vi.fn(async () => []);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
    });

    await listOwnerBotsTool.execute({ days: 7 }, ctx);

    expect(getBotsByOwner).toHaveBeenCalledTimes(1);
    const [ownerArg, sinceArg] = getBotsByOwner.mock.calls[0];
    expect(ownerArg).toBe('owner-1');
    expect(sinceArg).toBeInstanceOf(Date);
  });

  it('renders non-null startedAt/stoppedAt as ISO strings (matching createdAt)', async () => {
    const startedAt = new Date('2024-01-01T00:00:00.000Z');
    const stoppedAt = new Date('2024-01-02T00:00:00.000Z');
    const getBotsByOwner = vi.fn(async () => [
      makeBotRecord({ id: 'bot-a', ownerId: 'owner-1', venueAccountId: 'va-9', startedAt, stoppedAt }),
    ]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await listOwnerBotsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    const data = result.data as { bots: Array<Record<string, unknown>> };
    expect(data.bots[0].venueAccountId).toBe('va-9');
    expect(data.bots[0].startedAt).toBe(startedAt.toISOString());
    expect(data.bots[0].stoppedAt).toBe(stoppedAt.toISOString());
  });

  it('fails when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotsByOwner: vi.fn() } as unknown as ToolContext['botRepo'],
    });

    const result = await listOwnerBotsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails when direct db access is unavailable', async () => {
    // ownerId is set so this isolates the botRepo guard (not the ownerId guard).
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await listOwnerBotsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_bot_status — owner-scoped status', () => {
  it('resolves via getBotByIdForOwner and returns the get_bot_status parity payload', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await getOwnerBotStatusTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    const data = result.data as Record<string, unknown>;
    // Owner-scoped shape (C): the get_bot_status parity fields PLUS the additive
    // creatorType + creatorId AND the additive venueAccountId (the intentional
    // divergence from agent-scoped get_bot_status — 004 ruling 4).
    expect(Object.keys(data).sort()).toEqual(
      ['config', 'creatorId', 'creatorType', 'id', 'ok', 'startedAt', 'status', 'stoppedAt', 'strategyPreset', 'symbol', 'venueAccountId'].sort(),
    );
    expect(data.id).toBe('bot-1');
    expect(data.creatorType).toBe('agent');
    expect(data.creatorId).toBe('agent-1');
    // The additive venueAccountId maps straight from the bot record.
    expect(data.venueAccountId).toBe('va-1');
  });

  it('rejects when the bot does not belong to the owner (repo returns null)', async () => {
    const getBotByIdForOwner = vi.fn(async () => null);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await getOwnerBotStatusTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-x', 'owner-1');
    expect(result.error).toContain('not found or not owned');
  });

  it('fails when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
    });

    const result = await getOwnerBotStatusTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerBotStatusTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

// ── delete_bot — owner-scoped terminal delete (Wave A1, S1/S2/S3) ───────────
//
// Mirrors the owner-tool + deprovision patterns: owner-scoped existence via
// getBotByIdForOwner (→ not_found.resource), STATUS guard refusing a running bot
// (→ bot.running, mapped to 409 at the boundary), hard delete via
// deleteBotByIdForOwner, metadata-only success, and the owner/db guards
// (fault:true).

describe('delete_bot — owner-scoped hard delete', () => {
  it('is registered write-database and ownerScopedNoVenue (side-effecting, no venue)', () => {
    expect(deleteBotTool).toBeDefined();
    expect(deleteBotTool.category).toBe('write-database');
    expect(deleteBotTool.ownerScopedNoVenue).toBe(true);
  });

  it('deletes a stopped owned bot and returns metadata-only success', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1', status: 'stopped' }));
    const deleteBotByIdForOwner = vi.fn(async () => true);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner, deleteBotByIdForOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await deleteBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(deleteBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(result.data).toEqual({ ok: true, botId: 'bot-1', deleted: true });
  });

  it('returns not_found.resource for an absent/unowned bot (never deletes)', async () => {
    const getBotByIdForOwner = vi.fn(async () => null);
    const deleteBotByIdForOwner = vi.fn(async () => false);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner, deleteBotByIdForOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await deleteBotTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(result.error).toContain('not found or not owned');
    expect(deleteBotByIdForOwner).not.toHaveBeenCalled();
  });

  it('refuses to delete a running bot with the dedicated bot.running code (→ 409)', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1', status: 'running' }));
    const deleteBotByIdForOwner = vi.fn(async () => true);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner, deleteBotByIdForOwner } as unknown as ToolContext['botRepo'],
    });

    const result = await deleteBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('bot.running');
    expect(result.error).toMatch(/stop it first/i);
    // A running bot is never deleted.
    expect(deleteBotByIdForOwner).not.toHaveBeenCalled();
  });

  it('fails closed (fault:true) when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn(), deleteBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
    });

    const result = await deleteBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(true);
    expect(result.errorCode).toBe('bot.owner_unavailable');
  });

  it('fails closed (fault:true) when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await deleteBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(true);
    expect(result.errorCode).toBe('bot.db_unavailable');
  });
});

// ── stop_bot — who may stop a bot (bug 2026-10-05/004 gap 2) ────────────────
//
// An agent subject may stop only a bot it created (unchanged). A user subject may
// stop any bot it owns, including its agent's bots (owner-scoped, as delete_bot).

describe('stop_bot — caller authorization', () => {
  const stopBotTool = botManagementTools.find((t) => t.name === 'stop_bot')!;

  function stopRepo(bot: ReturnType<typeof makeBotRecord> | null) {
    return {
      getBotById: vi.fn(async () => bot),
      getBotByIdForOwner: vi.fn(async (_id: string, ownerId: string) => (bot && bot.ownerId === ownerId ? bot : null)),
      markBotStopped: vi.fn(async () => undefined),
    };
  }

  it('lets an agent stop a bot it created', async () => {
    const repo = stopRepo(makeBotRecord({ creatorId: 'agent-1' }));
    const ctx = makeCtx({ agentId: 'agent-1', actorType: 'agent', ownerId: 'owner-1', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(repo.markBotStopped).toHaveBeenCalledWith('bot-1');
    expect(ctx.redis.publish).toHaveBeenCalledWith('bot:stop:bot-1', '1');
  });

  it("refuses an agent stopping another agent's bot, even under the same owner", async () => {
    const repo = stopRepo(makeBotRecord({ creatorId: 'agent-2', ownerId: 'owner-1' }));
    const ctx = makeCtx({ agentId: 'agent-1', actorType: 'agent', ownerId: 'owner-1', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(repo.markBotStopped).not.toHaveBeenCalled();
  });

  it("lets a user stop their own agent's running bot", async () => {
    const repo = stopRepo(makeBotRecord({ creatorId: 'agent-1', ownerId: 'owner-1' }));
    const ctx = makeCtx({ agentId: 'owner-1', actorType: 'user', ownerId: 'owner-1', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(repo.getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(repo.markBotStopped).toHaveBeenCalledWith('bot-1');
    expect(ctx.redis.publish).toHaveBeenCalledWith('bot:stop:bot-1', '1');
  });

  it("refuses a user stopping another owner's bot", async () => {
    const repo = stopRepo(makeBotRecord({ creatorId: 'agent-9', ownerId: 'owner-2' }));
    const ctx = makeCtx({ agentId: 'owner-1', actorType: 'user', ownerId: 'owner-1', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(repo.markBotStopped).not.toHaveBeenCalled();
  });

  it('refuses a user subject with no owner scope', async () => {
    const repo = stopRepo(makeBotRecord({ ownerId: 'owner-1' }));
    const ctx = makeCtx({ agentId: 'owner-1', actorType: 'user', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(repo.markBotStopped).not.toHaveBeenCalled();
  });

  it('keeps the agent-only rule when the actor type is unset (in-process contexts)', async () => {
    const repo = stopRepo(makeBotRecord({ creatorId: 'agent-2', ownerId: 'owner-1' }));
    const ctx = makeCtx({ agentId: 'owner-1', ownerId: 'owner-1', botRepo: repo as unknown as ToolContext['botRepo'] });

    const result = await stopBotTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(repo.getBotByIdForOwner).not.toHaveBeenCalled();
    expect(repo.markBotStopped).not.toHaveBeenCalled();
  });
});

// ── Owner-scoped bot read-wave (Wave A2) ────────────────────────────────────
//
// The 4 read tools UN-QUARANTINE + adapt the herobids aggregation into
// owner-scoped tools. These mirror the owner-tool test pattern: owner-scoped
// not-found via getBotByIdForOwner, payload shape, and (for the journal tool)
// that type/limit/offset pass through. The aggregation tools drive a stubbed
// Drizzle `ctx.db` returning fixture fills/events and assert the grouped/paired
// output.

/**
 * Build a stub Drizzle `db` whose `select().from()...<terminal>` chain resolves
 * to each queued result in call order (one result per `select()` call). Every
 * chain method returns a thenable so any terminal (`where`, `groupBy`, `limit`,
 * `offset`, `orderBy`) resolves to that select's result — matching the copied
 * aggregation queries and PgJournal's internal query chain.
 */
function makeReadDb(results: unknown[]): ToolContext['db'] {
  let call = 0;
  const makeChain = (result: unknown) => {
    const chain: Record<string, unknown> = {
      then: (resolve: (v: unknown) => unknown) => Promise.resolve(result).then(resolve),
    };
    for (const method of ['from', 'where', 'groupBy', 'orderBy', 'limit', 'offset', 'innerJoin', 'leftJoin']) {
      chain[method] = () => chain;
    }
    return chain;
  };
  return {
    select: vi.fn(() => makeChain(results[call++] ?? [])),
  } as unknown as ToolContext['db'];
}

describe('get_owner_bot_costs — owner-scoped fee grouping', () => {
  it('groups fills.fee by feeCurrency for the owned bot', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[
        { feeCurrency: 'USDC', total: '1.50' },
        { feeCurrency: 'SOL', total: '0.02' },
      ]]),
    });

    const result = await getOwnerBotCostsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(result.data).toEqual({
      ok: true,
      botId: 'bot-1',
      feesByCurrency: { USDC: '1.50', SOL: '0.02' },
    });
  });

  it('maps a null feeCurrency to "unknown" and a null total to "0"', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[{ feeCurrency: null, total: null }]]),
    });

    const result = await getOwnerBotCostsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect((result.data as { feesByCurrency: Record<string, string> }).feesByCurrency).toEqual({ unknown: '0' });
  });

  it('returns not_found.resource for an absent/unowned bot (never queries fills)', async () => {
    const getBotByIdForOwner = vi.fn(async () => null);
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerBotCostsTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(result.error).toContain('not found or not owned');
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotCostsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerBotCostsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_bot_sessions — owner-scoped session pairing', () => {
  it('pairs instance.started / instance.stopped events into sessions (newest first)', async () => {
    const t0 = new Date('2026-01-01T00:00:00Z');
    const t1 = new Date('2026-01-01T01:00:00Z'); // +1h
    const t2 = new Date('2026-01-01T02:00:00Z');
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      // Ascending order: a closed session (t0→t1) then a still-running one (t2).
      db: makeReadDb([[
        { id: 'ev-1', type: 'instance.started', createdAt: t0 },
        { id: 'ev-2', type: 'instance.stopped', createdAt: t1 },
        { id: 'ev-3', type: 'instance.started', createdAt: t2 },
      ]]),
    });

    const result = await getOwnerBotSessionsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    const data = result.data as { ok: boolean; botId: string; sessions: Array<Record<string, unknown>>; limit: number; offset: number };
    expect(data.ok).toBe(true);
    expect(data.limit).toBe(20);
    expect(data.offset).toBe(0);
    expect(data.sessions).toHaveLength(2);
    // Newest first: the currently-running session (started t2, no end).
    expect(data.sessions[0]).toEqual({
      startedAt: t2,
      endedAt: null,
      durationMs: null,
      startEventId: 'ev-3',
      endEventId: null,
    });
    // The closed session, with a computed duration of 1h.
    expect(data.sessions[1]).toEqual({
      startedAt: t0,
      endedAt: t1,
      durationMs: 60 * 60 * 1000,
      startEventId: 'ev-1',
      endEventId: 'ev-2',
    });
  });

  it('clamps limit to 100 and passes offset through', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotSessionsTool.execute({ botId: 'bot-1', limit: 500, offset: 5 }, ctx);

    expect(result.success).toBe(true);
    const data = result.data as { limit: number; offset: number };
    expect(data.limit).toBe(100);
    expect(data.offset).toBe(5);
  });

  it('returns not_found.resource for an absent/unowned bot', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotSessionsTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
  });
});

describe('get_owner_bot_journal_summary — owner-scoped trade summary', () => {
  it('returns the trade count and fees grouped by currency', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      // First select() → count row; second select() → fee-group rows.
      db: makeReadDb([
        [{ tradeCount: 7 }],
        [{ feeCurrency: 'USDC', total: '3.25' }],
      ]),
    });

    const result = await getOwnerBotJournalSummaryTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({
      ok: true,
      botId: 'bot-1',
      tradeCount: 7,
      feesByCurrency: { USDC: '3.25' },
    });
  });

  it('defaults tradeCount to 0 when the count row is absent', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[], []]),
    });

    const result = await getOwnerBotJournalSummaryTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    const data = result.data as { tradeCount: number; feesByCurrency: Record<string, string> };
    expect(data.tradeCount).toBe(0);
    expect(data.feesByCurrency).toEqual({});
  });

  it('returns not_found.resource for an absent/unowned bot', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[], []]),
    });

    const result = await getOwnerBotJournalSummaryTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
  });
});

describe('get_owner_bot_journal — owner-scoped journal query (serves /events + /journal)', () => {
  it('passes actorId + type/limit/offset through to the journal query', async () => {
    const events = [{ id: 'ev-1', type: 'decision.made', actorId: 'bot-1', createdAt: new Date() }];
    // Capture the args the PgJournal chain is invoked with. PgJournal builds
    // select().from().where().orderBy().limit(N).offset(M); we assert on the
    // clamped/threaded limit + offset via the terminal calls.
    const limitSpy = vi.fn();
    const offsetSpy = vi.fn();
    const chain: Record<string, unknown> = {
      then: (resolve: (v: unknown) => unknown) => Promise.resolve(events).then(resolve),
    };
    chain.from = () => chain;
    chain.where = () => chain;
    chain.orderBy = () => chain;
    chain.limit = (n: number) => { limitSpy(n); return chain; };
    chain.offset = (n: number) => { offsetSpy(n); return chain; };
    const db = { select: vi.fn(() => chain) } as unknown as ToolContext['db'];

    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerBotJournalTool.execute({ botId: 'bot-1', type: 'decision.made', limit: 25, offset: 10 }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events });
    // PgJournal.query threads limit/offset straight to the query.
    expect(limitSpy).toHaveBeenCalledWith(25);
    expect(offsetSpy).toHaveBeenCalledWith(10);
  });

  it('works with only a limit (the /events call shape)', async () => {
    const events: unknown[] = [];
    const chain: Record<string, unknown> = {
      then: (resolve: (v: unknown) => unknown) => Promise.resolve(events).then(resolve),
    };
    for (const m of ['from', 'where', 'orderBy', 'limit', 'offset']) chain[m] = () => chain;
    const db = { select: vi.fn(() => chain) } as unknown as ToolContext['db'];

    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerBotJournalTool.execute({ botId: 'bot-1', limit: 50 }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: [] });
  });

  it('returns not_found.resource for an absent/unowned bot (never queries the journal)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerBotJournalTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotJournalTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.error).toContain('owner scope');
  });
});

// ── Agent-scoped evidence reads (D1-c1 Sub-step 2) ──────────────────────────
//
// Unlike the get_owner_bot_* family, these are AGENT-scoped: no botId param, no
// ownerId/getBotByIdForOwner. They delegate to the Sub-step 1 loaders
// (FillRepository.loadAgentFills / PositionRepository.loadAgentPositions /
// PgJournal.loadAgentJournalEvents) over ctx.db, scoped by ctx.agentId. The
// tests spy on the loader prototype methods to assert (a) delegation with the
// agent id, (b) ISO date params are parsed to Date and threaded into opts, and
// use a stubbed ctx.db so the constructed repo/journal is real but never hits a
// DB. Guards mirror get_owner_bot_costs: !ctx.db and !ctx.agentId → fault:false.

// A stubbed Drizzle `db` sufficient to construct the repos/journal. The loader
// methods are spied at the prototype level, so this handle is never queried.
const stubDb = { select: vi.fn() } as unknown as ToolContext['db'];

afterEach(() => {
  vi.restoreAllMocks();
});

describe('get_agent_fills — agent-scoped fills read', () => {
  it('is registered read-database', () => {
    expect(getAgentFillsTool).toBeDefined();
    expect(getAgentFillsTool.category).toBe('read-database');
  });

  it('delegates to FillRepository.loadAgentFills with ctx.agentId and returns { fills }', async () => {
    const fillRows = [{ id: 'f-1' }, { id: 'f-2' }];
    const spy = vi.spyOn(FillRepository.prototype, 'loadAgentFills').mockResolvedValue(fillRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentFillsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, fills: fillRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [agentIdArg, optsArg] = spy.mock.calls[0];
    expect(agentIdArg).toBe('agent-1');
    // No from/to provided → both undefined.
    expect(optsArg).toEqual({ from: undefined, to: undefined });
    // Scope invariant: the tool must NEVER thread botIds (that would let a caller
    // widen scope beyond the context agent).
    expect(optsArg).not.toHaveProperty('botIds');
  });

  it('parses ISO from/to into Date and passes them to the loader', async () => {
    const spy = vi.spyOn(FillRepository.prototype, 'loadAgentFills').mockResolvedValue([] as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    await getAgentFillsTool.execute(
      { from: '2024-01-01T00:00:00.000Z', to: '2024-02-01T00:00:00.000Z' },
      ctx,
    );

    const [, optsArg] = spy.mock.calls[0];
    const opts = optsArg as { from?: Date; to?: Date };
    expect(opts.from).toBeInstanceOf(Date);
    expect(opts.to).toBeInstanceOf(Date);
    expect(opts.from?.toISOString()).toBe('2024-01-01T00:00:00.000Z');
    expect(opts.to?.toISOString()).toBe('2024-02-01T00:00:00.000Z');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentFillsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    // agentId is required by ToolContext; clear it to exercise the guard.
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentFillsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

describe('get_agent_journal_events — agent-scoped journal read', () => {
  it('is registered read-database', () => {
    expect(getAgentJournalEventsTool).toBeDefined();
    expect(getAgentJournalEventsTool.category).toBe('read-database');
  });

  it('delegates to PgJournal.loadAgentJournalEvents with ctx.agentId and returns { events }', async () => {
    const eventRows = [{ id: 'ev-1' }];
    const spy = vi.spyOn(PgJournal.prototype, 'loadAgentJournalEvents').mockResolvedValue(eventRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentJournalEventsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: eventRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [agentIdArg, optsArg] = spy.mock.calls[0];
    expect(agentIdArg).toBe('agent-1');
    expect(optsArg).toEqual({ from: undefined, to: undefined });
    expect(optsArg).not.toHaveProperty('botIds');
  });

  it('parses ISO from/to into Date and passes them to the loader', async () => {
    const spy = vi.spyOn(PgJournal.prototype, 'loadAgentJournalEvents').mockResolvedValue([] as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    await getAgentJournalEventsTool.execute(
      { from: '2024-03-01T00:00:00.000Z', to: '2024-04-01T00:00:00.000Z' },
      ctx,
    );

    const [, optsArg] = spy.mock.calls[0];
    const opts = optsArg as { from?: Date; to?: Date };
    expect(opts.from?.toISOString()).toBe('2024-03-01T00:00:00.000Z');
    expect(opts.to?.toISOString()).toBe('2024-04-01T00:00:00.000Z');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentJournalEventsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentJournalEventsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

describe('get_agent_positions — agent-scoped positions read', () => {
  it('is registered read-database', () => {
    expect(getAgentPositionsTool).toBeDefined();
    expect(getAgentPositionsTool.category).toBe('read-database');
  });

  it('delegates to PositionRepository.loadAgentPositions with ctx.agentId and returns { positions }', async () => {
    const positionRows = [{ id: 'p-1' }];
    const spy = vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue(positionRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentPositionsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, positions: positionRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [agentIdArg, optsArg] = spy.mock.calls[0];
    expect(agentIdArg).toBe('agent-1');
    expect(optsArg).toEqual({ from: undefined, to: undefined, at: undefined });
    expect(optsArg).not.toHaveProperty('botIds');
  });

  it('returns rows untouched and keeps optsArg {from,to,at} when includeMarks is false', async () => {
    const positionRows = [{ id: 'p-1', venue: 'hyperliquid', symbol: 'BTC', side: 'long', size: '1', entryPrice: '100', closedAt: null }];
    const spy = vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue(positionRows as never);
    const priceService = { getPrice: vi.fn(async () => ({ ok: true, data: { priceUsd: 110, source: 'oracle', fetchedAt: '2024-01-01T00:00:00.000Z', stale: false } })) };
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb, priceService } as Partial<ToolContext>);

    const result = await getAgentPositionsTool.execute({ includeMarks: false }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, positions: positionRows });
    expect(priceService.getPrice).not.toHaveBeenCalled();
    const [, optsArg] = spy.mock.calls[0];
    expect(optsArg).toEqual({ from: undefined, to: undefined, at: undefined });
    expect(optsArg).not.toHaveProperty('includeMarks');
  });

  it('adds markPrice/unrealizedPnl/markedAt to every row when includeMarks is true (closed → nulls)', async () => {
    const positionRows = [
      { id: 'p-open', venue: 'hyperliquid', symbol: 'BTC', side: 'long', size: '2', entryPrice: '100', closedAt: null },
      { id: 'p-closed', venue: 'hyperliquid', symbol: 'ETH', side: 'flat', size: '0', entryPrice: '50', closedAt: new Date('2024-01-02T00:00:00.000Z') },
    ];
    vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue(positionRows as never);
    const priceService = { getPrice: vi.fn(async () => ({ ok: true, data: { priceUsd: 150, source: 'oracle', fetchedAt: '2024-01-03T00:00:00.000Z', stale: false } })) };
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb, priceService } as Partial<ToolContext>);

    const result = await getAgentPositionsTool.execute({ includeMarks: true }, ctx);

    expect(result.success).toBe(true);
    const positions = (result.data as { positions: Array<Record<string, unknown>> }).positions;
    // Open row marked: (150 - 100) * 2 = 100.
    expect(positions[0]).toMatchObject({ id: 'p-open', markPrice: '150', unrealizedPnl: '100', markedAt: '2024-01-03T00:00:00.000Z' });
    // Closed/flat row → nulls, but the fields are present.
    expect(positions[1]).toMatchObject({ id: 'p-closed', markPrice: null, unrealizedPnl: null, markedAt: null });
  });

  it('yields null marks on a price lookup failure while still succeeding', async () => {
    const positionRows = [{ id: 'p-open', venue: 'hyperliquid', symbol: 'BTC', side: 'long', size: '1', entryPrice: '100', closedAt: null }];
    vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue(positionRows as never);
    const priceService = { getPrice: vi.fn(async () => ({ ok: false, error: { code: 'price.source_failed', message: 'down' } })) };
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb, priceService } as Partial<ToolContext>);

    const result = await getAgentPositionsTool.execute({ includeMarks: true }, ctx);

    expect(result.success).toBe(true);
    const positions = (result.data as { positions: Array<Record<string, unknown>> }).positions;
    expect(positions[0]).toMatchObject({ markPrice: null, unrealizedPnl: null, markedAt: null });
  });

  it('yields null marks for every row when no priceService is present', async () => {
    const positionRows = [{ id: 'p-open', venue: 'hyperliquid', symbol: 'BTC', side: 'long', size: '1', entryPrice: '100', closedAt: null }];
    vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue(positionRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentPositionsTool.execute({ includeMarks: true }, ctx);

    expect(result.success).toBe(true);
    const positions = (result.data as { positions: Array<Record<string, unknown>> }).positions;
    expect(positions[0]).toMatchObject({ markPrice: null, unrealizedPnl: null, markedAt: null });
  });

  it('parses ISO from/to/at into Date and passes them to the loader', async () => {
    const spy = vi.spyOn(PositionRepository.prototype, 'loadAgentPositions').mockResolvedValue([] as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    await getAgentPositionsTool.execute(
      {
        from: '2024-05-01T00:00:00.000Z',
        to: '2024-06-01T00:00:00.000Z',
        at: '2024-05-15T00:00:00.000Z',
      },
      ctx,
    );

    const [, optsArg] = spy.mock.calls[0];
    const opts = optsArg as { from?: Date; to?: Date; at?: Date };
    expect(opts.from?.toISOString()).toBe('2024-05-01T00:00:00.000Z');
    expect(opts.to?.toISOString()).toBe('2024-06-01T00:00:00.000Z');
    expect(opts.at?.toISOString()).toBe('2024-05-15T00:00:00.000Z');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentPositionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentPositionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

describe('get_agent_decisions — agent-scoped decisions read', () => {
  it('is registered read-database', () => {
    expect(getAgentDecisionsTool).toBeDefined();
    expect(getAgentDecisionsTool.category).toBe('read-database');
  });

  it('delegates to DecisionRepository.loadAgentDecisions with ctx.agentId and returns { decisions }', async () => {
    // Rows already carry the derived `status` (attached by the loader).
    const decisionRows = [
      { id: 'd-1', status: 'completed' },
      { id: 'd-2', status: null },
    ];
    const spy = vi.spyOn(DecisionRepository.prototype, 'loadAgentDecisions').mockResolvedValue(decisionRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentDecisionsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, decisions: decisionRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [agentIdArg, optsArg] = spy.mock.calls[0];
    expect(agentIdArg).toBe('agent-1');
    // No from/to/limit provided → all undefined.
    expect(optsArg).toEqual({ from: undefined, to: undefined, limit: undefined });
    // Scope invariant: the tool must NEVER thread botIds (that would let a caller
    // widen scope beyond the context agent).
    expect(optsArg).not.toHaveProperty('botIds');
  });

  it('parses ISO from/to into Date and passes limit through to the loader', async () => {
    const spy = vi.spyOn(DecisionRepository.prototype, 'loadAgentDecisions').mockResolvedValue([] as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    await getAgentDecisionsTool.execute(
      { from: '2024-01-01T00:00:00.000Z', to: '2024-02-01T00:00:00.000Z', limit: 10 },
      ctx,
    );

    const [, optsArg] = spy.mock.calls[0];
    const opts = optsArg as { from?: Date; to?: Date; limit?: number };
    expect(opts.from).toBeInstanceOf(Date);
    expect(opts.to).toBeInstanceOf(Date);
    expect(opts.from?.toISOString()).toBe('2024-01-01T00:00:00.000Z');
    expect(opts.to?.toISOString()).toBe('2024-02-01T00:00:00.000Z');
    expect(opts.limit).toBe(10);
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentDecisionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentDecisionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

describe('get_agent_decision_failures — agent-scoped decision-failures read', () => {
  it('is registered read-database', () => {
    expect(getAgentDecisionFailuresTool).toBeDefined();
    expect(getAgentDecisionFailuresTool.category).toBe('read-database');
  });

  it('delegates to DecisionFailureRepository.query with actorType=agent + ctx.agentId and returns { failures }', async () => {
    const failureRows = [{ id: 'df-1' }];
    const spy = vi.spyOn(DecisionFailureRepository.prototype, 'query').mockResolvedValue(failureRows as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    const result = await getAgentDecisionFailuresTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, failures: failureRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [filterArg] = spy.mock.calls[0];
    // Agent-scope: actorType='agent' + actorId=ctx.agentId (equivalent to the
    // herobids route's actorId-only predicate; agent ids are unique).
    expect(filterArg).toEqual({ actorType: 'agent', actorId: 'agent-1', since: undefined, limit: undefined });
  });

  it('parses ISO since into Date and passes limit through', async () => {
    const spy = vi.spyOn(DecisionFailureRepository.prototype, 'query').mockResolvedValue([] as never);
    const ctx = makeCtx({ agentId: 'agent-1', db: stubDb });

    await getAgentDecisionFailuresTool.execute(
      { since: '2024-03-01T00:00:00.000Z', limit: 20 },
      ctx,
    );

    const [filterArg] = spy.mock.calls[0];
    const filter = filterArg as { actorType: string; actorId: string; since?: Date; limit?: number };
    expect(filter.actorType).toBe('agent');
    expect(filter.actorId).toBe('agent-1');
    expect(filter.since).toBeInstanceOf(Date);
    expect(filter.since?.toISOString()).toBe('2024-03-01T00:00:00.000Z');
    expect(filter.limit).toBe(20);
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentDecisionFailuresTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentDecisionFailuresTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

describe('get_agent_venue_binding — agent-scoped venue binding read', () => {
  // Builds a stub Drizzle handle whose `.select().from().where().limit()` chain
  // resolves to the queued result arrays in order. The tool issues up to two
  // sequential queries (bot lookup, then venue-account lookup); each shifts one
  // result off the queue.
  function makeSelectDb(results: unknown[][]): ToolContext['db'] {
    const queue = [...results];
    const chain = {
      from: () => chain,
      where: () => chain,
      limit: () => Promise.resolve(queue.shift() ?? []),
    };
    return { select: vi.fn(() => chain) } as unknown as ToolContext['db'];
  }

  it('is registered read-database', () => {
    expect(getAgentVenueBindingTool).toBeDefined();
    expect(getAgentVenueBindingTool.category).toBe('read-database');
  });

  it('returns derived binding { venueFamily, venueType } from the agent bot + venue account', async () => {
    const db = makeSelectDb([
      [{ venueAccountId: 'va-1' }],
      [{ venueFamily: 'hyperliquid', venueProfile: { venue: 'hyperliquid', venueType: 'orderbook', availableSymbols: [] } }],
    ]);
    const ctx = makeCtx({ agentId: 'agent-1', db });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, binding: { venueFamily: 'hyperliquid', venueType: 'orderbook' } });
  });

  it('maps a missing venueProfile.venueType to null', async () => {
    const db = makeSelectDb([
      [{ venueAccountId: 'va-1' }],
      [{ venueFamily: 'hyperliquid', venueProfile: { venue: 'hyperliquid', availableSymbols: [] } }],
    ]);
    const ctx = makeCtx({ agentId: 'agent-1', db });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, binding: { venueFamily: 'hyperliquid', venueType: null } });
  });

  it('returns binding:null when the agent has no agent-owned bot', async () => {
    const db = makeSelectDb([[]]);
    const ctx = makeCtx({ agentId: 'agent-1', db });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, binding: null });
  });

  it('returns binding:null when the bot has no venueAccountId', async () => {
    const db = makeSelectDb([[{ venueAccountId: null }]]);
    const ctx = makeCtx({ agentId: 'agent-1', db });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, binding: null });
  });

  it('returns binding:null when the venue account has no venueProfile', async () => {
    const db = makeSelectDb([
      [{ venueAccountId: 'va-1' }],
      [{ venueFamily: 'hyperliquid', venueProfile: null }],
    ]);
    const ctx = makeCtx({ agentId: 'agent-1', db });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, binding: null });
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ agentId: 'agent-1' });

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });

  it('fails fault:false when the agent scope is unavailable', async () => {
    const ctx = makeCtx({ db: stubDb });
    (ctx as { agentId?: string }).agentId = undefined;

    const result = await getAgentVenueBindingTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('agent scope');
  });
});

// ── Owner-scoped export read-wave (c4.2-tools) ──────────────────────────────
//
// Boundary READ tools the herobids export/views seam consumes. Single-bot tools
// mirror the get_owner_bot_* pattern (owner-scoped not-found via
// getBotByIdForOwner, raw-row payload, ISO date params → filledAt filter).
// Owner-wide tools resolve owned bots via getBotsByOwner (the same method
// list_owner_bots uses) and return [] when the owner has no bots.

describe('get_owner_bot_fills — owner-scoped bot fills read', () => {
  it('is registered read-database', () => {
    expect(getOwnerBotFillsTool).toBeDefined();
    expect(getOwnerBotFillsTool.category).toBe('read-database');
  });

  it('resolves via getBotByIdForOwner and returns the raw fill rows', async () => {
    const fillRows = [{ id: 'f-1' }, { id: 'f-2' }];
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([fillRows]),
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(result.data).toEqual({ ok: true, botId: 'bot-1', fills: fillRows });
  });

  it('parses ISO from/to into Date and threads them into the fills query', async () => {
    const selectSpy = vi.fn(() => {
      const chain: Record<string, unknown> = {
        then: (resolve: (v: unknown) => unknown) => Promise.resolve([]).then(resolve),
      };
      for (const m of ['from', 'where', 'orderBy', 'limit', 'offset']) chain[m] = () => chain;
      return chain;
    });
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    // from/to are ISO strings that must round-trip to Date without throwing.
    const result = await getOwnerBotFillsTool.execute(
      { botId: 'bot-1', from: '2024-01-01T00:00:00.000Z', to: '2024-02-01T00:00:00.000Z' },
      ctx,
    );

    expect(result.success).toBe(true);
    // Both bounds present → the query builder was driven (select called once).
    expect(selectSpy).toHaveBeenCalledTimes(1);
  });

  it('returns not_found.resource for an absent/unowned bot (never queries fills)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(result.error).toContain('not found or not owned');
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_bot_positions — owner-scoped bot positions read', () => {
  it('is registered read-database', () => {
    expect(getOwnerBotPositionsTool).toBeDefined();
    expect(getOwnerBotPositionsTool.category).toBe('read-database');
  });

  it('resolves via getBotByIdForOwner and returns all raw position rows', async () => {
    const positionRows = [{ id: 'p-open' }, { id: 'p-closed' }];
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([positionRows]),
    });

    const result = await getOwnerBotPositionsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(result.data).toEqual({ ok: true, botId: 'bot-1', positions: positionRows });
  });

  it('returns not_found.resource for an absent/unowned bot (never queries positions)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerBotPositionsTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotPositionsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerBotPositionsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_fills — owner-wide fills read', () => {
  it('is registered read-database', () => {
    expect(getOwnerFillsTool).toBeDefined();
    expect(getOwnerFillsTool.category).toBe('read-database');
  });

  it('resolves owned bots via getBotsByOwner and returns the raw fill rows', async () => {
    const fillRows = [{ id: 'f-1' }, { id: 'f-2' }];
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([fillRows]),
    });

    const result = await getOwnerFillsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(getBotsByOwner).toHaveBeenCalledWith('owner-1');
    expect(result.data).toEqual({ ok: true, fills: fillRows });
  });

  it('returns { fills: [] } when the owner has no bots (never queries fills)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => []) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerFillsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, fills: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('parses ISO from/to into Date without throwing', async () => {
    const selectSpy = vi.fn(() => {
      const chain: Record<string, unknown> = {
        then: (resolve: (v: unknown) => unknown) => Promise.resolve([]).then(resolve),
      };
      for (const m of ['from', 'where', 'orderBy', 'limit', 'offset']) chain[m] = () => chain;
      return chain;
    });
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerFillsTool.execute(
      { from: '2024-01-01T00:00:00.000Z', to: '2024-02-01T00:00:00.000Z' },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(selectSpy).toHaveBeenCalledTimes(1);
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotsByOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerFillsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerFillsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_positions — owner-wide positions read', () => {
  it('is registered read-database', () => {
    expect(getOwnerPositionsTool).toBeDefined();
    expect(getOwnerPositionsTool.category).toBe('read-database');
  });

  it('resolves owned bots via getBotsByOwner and returns the raw position rows', async () => {
    const positionRows = [{ id: 'p-1' }];
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([positionRows]),
    });

    const result = await getOwnerPositionsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(getBotsByOwner).toHaveBeenCalledWith('owner-1');
    expect(result.data).toEqual({ ok: true, positions: positionRows });
  });

  it('returns { positions: [] } when the owner has no bots (never queries positions)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => []) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerPositionsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, positions: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotsByOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerPositionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerPositionsTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_owner_journal — owner-wide journal read', () => {
  it('is registered read-database', () => {
    expect(getOwnerJournalTool).toBeDefined();
    expect(getOwnerJournalTool.category).toBe('read-database');
  });

  it('resolves owned bots via getBotsByOwner and returns the raw event rows', async () => {
    const eventRows = [{ id: 'ev-1' }];
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([eventRows]),
    });

    const result = await getOwnerJournalTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(getBotsByOwner).toHaveBeenCalledWith('owner-1');
    expect(result.data).toEqual({ ok: true, events: eventRows });
  });

  it('returns { events: [] } when the owner has no bots (never queries the journal)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => []) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerJournalTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotsByOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerJournalTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerJournalTool.execute({}, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

// ── c4.2-analytics: optional botIds / from / to / limit on the owner-wide reads ──
//
// A recording query stub that captures which chain methods fired (and their
// args) so the tests can assert the DB-side subset/window/limit/order — proving
// the filters are applied at the query, NOT moved in-app.
function makeRecordingDb(result: unknown) {
  const calls = { where: undefined as unknown, limit: undefined as unknown, offset: undefined as unknown, orderByFired: false };
  const chain: Record<string, unknown> = {
    then: (resolve: (v: unknown) => unknown) => Promise.resolve(result).then(resolve),
    from: () => chain,
    where: (arg: unknown) => { calls.where = arg; return chain; },
    orderBy: () => { calls.orderByFired = true; return chain; },
    limit: (arg: unknown) => { calls.limit = arg; return chain; },
    offset: (arg: unknown) => { calls.offset = arg; return chain; },
  };
  const db = { select: vi.fn(() => chain) } as unknown as ToolContext['db'];
  return { db, calls };
}

describe('get_owner_positions — optional subset / window / limit (c4.2)', () => {
  it('intersects botIds with the owner bots (an unowned botId is excluded)', async () => {
    const positionRows = [{ id: 'p-1' }];
    // Owner owns bot-1 + bot-2; the caller asks for bot-2 + bot-99 (not owned).
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const { db, calls } = makeRecordingDb(positionRows);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerPositionsTool.execute({ botIds: ['bot-2', 'bot-99'] }, ctx);

    expect(result.success).toBe(true);
    // Intersection is bot-2 only — bot-99 (unowned) never reaches the query.
    // The query DID run with a where filter (a non-empty intersection is queried,
    // vs the empty-intersection case below which short-circuits with NO select).
    expect(result.data).toEqual({ ok: true, positions: positionRows });
    expect(calls.where).toBeDefined();
  });

  it('short-circuits to [] when the requested subset shares no bot with the owner', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerPositionsTool.execute({ botIds: ['bot-99'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, positions: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('applies the limit when present', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'p-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerPositionsTool.execute({ limit: 10_000 }, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBe(10_000);
  });

  it('omitting all params reproduces the old behaviour (no limit, no orderBy)', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'p-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerPositionsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBeUndefined();
    expect(calls.orderByFired).toBe(false);
  });
});

describe('get_owner_journal — optional subset / window / limit (c4.2)', () => {
  it('intersects botIds with the owner bots (an unowned botId is excluded)', async () => {
    const eventRows = [{ id: 'ev-1' }];
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const { db, calls } = makeRecordingDb(eventRows);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerJournalTool.execute({ botIds: ['bot-2', 'bot-99'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: eventRows });
    // The query ran with a where filter (non-empty intersection); the empty-
    // intersection case below short-circuits with NO select.
    expect(calls.where).toBeDefined();
  });

  it('short-circuits to [] when the requested subset shares no bot with the owner', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerJournalTool.execute({ botIds: ['bot-99'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('applies limit AND orderBy(desc(createdAt)) when limit is present', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'ev-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerJournalTool.execute({ from: '2026-01-01T00:00:00.000Z', to: '2026-02-01T00:00:00.000Z', limit: 10_000 }, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBe(10_000);
    expect(calls.orderByFired).toBe(true);
  });

  it('omitting all params reproduces the old behaviour (no limit, no orderBy)', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'ev-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerJournalTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBeUndefined();
    expect(calls.orderByFired).toBe(false);
  });
});

// ── get_owner_fills additive params: subset / creatorAgentId / agentIds union /
//    window / pagination (mirrors the get_owner_positions + get_owner_journal
//    c4.2 blocks). The no-arg caller (the /export/trades parity) MUST stay
//    unchanged: bot-actor fills only, unordered, unlimited.
describe('get_owner_fills — optional subset / creatorAgentId / agentIds / pagination', () => {
  it('intersects botIds with the owner bots (an unowned botId is excluded)', async () => {
    const fillRows = [{ id: 'f-1' }];
    // Owner owns bot-1 + bot-2; caller asks for bot-2 + bot-99 (not owned).
    const getBotsByOwner = vi.fn(async () => [{ id: 'bot-1' }, { id: 'bot-2' }]);
    const { db, calls } = makeRecordingDb(fillRows);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute({ botIds: ['bot-2', 'bot-99'] }, ctx);

    expect(result.success).toBe(true);
    // Non-empty intersection (bot-2) is queried; bot-99 (unowned) never reaches it.
    expect(result.data).toEqual({ ok: true, fills: fillRows });
    expect(calls.where).toBeDefined();
  });

  it('short-circuits to [] when the requested subset shares no bot with the owner (and no agentIds)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerFillsTool.execute({ botIds: ['bot-99'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, fills: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('creatorAgentId restricts owner bots to those the agent created before taking their fills', async () => {
    const fillRows = [{ id: 'f-1' }];
    // Owner owns two bots; only bot-1 was created by agent-7.
    const getBotsByOwner = vi.fn(async () => [
      { id: 'bot-1', creatorType: 'agent', creatorId: 'agent-7' },
      { id: 'bot-2', creatorType: 'user', creatorId: 'owner-1' },
    ]);
    const { db, calls } = makeRecordingDb(fillRows);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute({ creatorAgentId: 'agent-7' }, ctx);

    expect(result.success).toBe(true);
    // bot-1 is in scope → the query runs; the agent's non-bot no-match short-circuit
    // is covered by the next test.
    expect(result.data).toEqual({ ok: true, fills: fillRows });
    expect(calls.where).toBeDefined();
  });

  it('short-circuits to [] when creatorAgentId matches no owner bot (and no agentIds)', async () => {
    const selectSpy = vi.fn();
    const getBotsByOwner = vi.fn(async () => [
      { id: 'bot-2', creatorType: 'user', creatorId: 'owner-1' },
    ]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerFillsTool.execute({ creatorAgentId: 'agent-nobody' }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, fills: [] });
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('unions agent-actor fills when agentIds is present (queries even with no owner bots)', async () => {
    const fillRows = [{ id: 'f-agent-1' }];
    // Owner has NO bots — the agentIds union must still query (agent-actor fills).
    const getBotsByOwner = vi.fn(async () => []);
    const { db, calls } = makeRecordingDb(fillRows);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute({ agentIds: ['agent-1'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, fills: fillRows });
    // The union half fired a query despite zero owner bots.
    expect(calls.where).toBeDefined();
  });

  it('applies limit + offset + orderBy(desc(filledAt)) when limit is present', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'f-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute(
      { from: '2026-01-01T00:00:00.000Z', to: '2026-02-01T00:00:00.000Z', limit: 50, offset: 100 },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(calls.limit).toBe(50);
    expect(calls.offset).toBe(100);
    expect(calls.orderByFired).toBe(true);
  });

  it('applies limit + orderBy but NOT offset when offset is absent', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'f-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute({ limit: 50 }, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBe(50);
    expect(calls.orderByFired).toBe(true);
    expect(calls.offset).toBeUndefined();
  });

  it('the no-arg caller (/export/trades parity) stays bot-actor fills only, unordered, unlimited', async () => {
    const { db, calls } = makeRecordingDb([{ id: 'f-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotsByOwner: vi.fn(async () => [{ id: 'bot-1' }]) } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerFillsTool.execute({}, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBeUndefined();
    expect(calls.offset).toBeUndefined();
    expect(calls.orderByFired).toBe(false);
  });
});

// ── get_owner_bot_fills additive pagination (limit/offset/desc tied to limit).
//    The no-arg caller (/bots/:id/export/trades parity) stays unordered/unlimited.
describe('get_owner_bot_fills — optional pagination (limit/offset/desc)', () => {
  it('applies limit + offset + orderBy(desc(filledAt)) when limit is present', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const { db, calls } = makeRecordingDb([{ id: 'f-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-1', limit: 50, offset: 100 }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(calls.limit).toBe(50);
    expect(calls.offset).toBe(100);
    expect(calls.orderByFired).toBe(true);
  });

  it('the no-arg caller stays unordered/unlimited', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const { db, calls } = makeRecordingDb([{ id: 'f-1' }]);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db,
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(calls.limit).toBeUndefined();
    expect(calls.offset).toBeUndefined();
    expect(calls.orderByFired).toBe(false);
  });

  it('returns not_found.resource for an unowned/absent bot (unchanged)', async () => {
    const getBotByIdForOwner = vi.fn(async () => null);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotFillsTool.execute({ botId: 'nope', limit: 10 }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
  });
});


describe('get_owner_bot_reconciliation_events — owner-scoped reconciliation read', () => {
  it('is registered read-database', () => {
    expect(getOwnerBotReconciliationEventsTool).toBeDefined();
    expect(getOwnerBotReconciliationEventsTool.category).toBe('read-database');
  });

  it('resolves the owned bot venue account then returns reconciliation events', async () => {
    const getBotByIdForOwner = vi.fn(async () => makeBotRecord({ id: 'bot-1', ownerId: 'owner-1' }));
    const events = [{ id: 'rec-1', venueAccountId: 'va-1', result: 'match' }];
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner } as unknown as ToolContext['botRepo'],
      // 1st select() → venueAccountId row; 2nd select() → reconciliation events.
      db: makeReadDb([[{ venueAccountId: 'va-1' }], events]),
    });

    const result = await getOwnerBotReconciliationEventsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(getBotByIdForOwner).toHaveBeenCalledWith('bot-1', 'owner-1');
    expect(result.data).toEqual({ ok: true, botId: 'bot-1', venueAccountId: 'va-1', events });
  });

  it('returns empty events when the owned bot has no venue account', async () => {
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => makeBotRecord({ ownerId: 'owner-1' })) } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[{ venueAccountId: null }]]),
    });

    const result = await getOwnerBotReconciliationEventsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, botId: 'bot-1', venueAccountId: null, events: [] });
  });

  it('returns not_found.resource for an absent/unowned bot (never queries)', async () => {
    const selectSpy = vi.fn();
    const ctx = makeCtx({
      ownerId: 'owner-1',
      botRepo: { getBotByIdForOwner: vi.fn(async () => null) } as unknown as ToolContext['botRepo'],
      db: { select: selectSpy } as unknown as ToolContext['db'],
    });

    const result = await getOwnerBotReconciliationEventsTool.execute({ botId: 'bot-x' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(selectSpy).not.toHaveBeenCalled();
  });

  it('fails fault:false when the owner scope is unavailable', async () => {
    const ctx = makeCtx({
      botRepo: { getBotByIdForOwner: vi.fn() } as unknown as ToolContext['botRepo'],
      db: makeReadDb([[]]),
    });

    const result = await getOwnerBotReconciliationEventsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('owner scope');
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({ ownerId: 'owner-1' });

    const result = await getOwnerBotReconciliationEventsTool.execute({ botId: 'bot-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

// ── instantiate_bot — stopped-create from a blueprint (c4.9d-FG) ────────────
//
// The STOPPED-CREATE contract: persists a caller-supplied id + blueprint lineage
// via insertStoppedBot, creatorType 'user', creatorId = the subject user id
// (ctx.ownerId), status 'stopped'. NEVER marks running, NEVER enqueues a start.
// Runs the copied trading-domain guards (capability, config, mode, swap-symbol)
// and the owner-scoped venue-account ownership check.

describe('instantiate_bot — stopped-create contract', () => {
  const validConfig = {
    symbol: 'BTC-USDC',
    strategy: { type: 'momentum', decisionMode: 'mechanical', params: MECH_PARAMS },
    execution: { mode: 'paper' },
    venue: 'hyperliquid',
    venueType: 'orderbook',
  };

  const lineage = {
    blueprintId: 'bp-1',
    blueprintRevisionId: 'rev-1',
    configSnapshot: { source: 'blueprint-payload' },
  };

  function makeInstantiateCtx(insertStoppedBot: ReturnType<typeof vi.fn>, venueRows: unknown[] = [{ id: 'va-1' }]) {
    return makeCtx({
      ownerId: 'owner-1',
      executionMode: 'live', // owner allows up to live so paper/shadow bots pass mode-escalation
      db: makeReadDb([venueRows]),
      botRepo: { insertStoppedBot } as unknown as ToolContext['botRepo'],
    });
  }

  it('is registered write-database and ownerScopedNoVenue (side-effecting, no venue)', () => {
    expect(instantiateBotTool).toBeDefined();
    expect(instantiateBotTool.category).toBe('write-database');
    expect(instantiateBotTool.ownerScopedNoVenue).toBe(true);
  });

  it('persists a stopped bot with id===actorId, creatorType user, creatorId=owner, venueAccount + lineage', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const ctx = makeInstantiateCtx(insertStoppedBot);

    const result = await instantiateBotTool.execute(
      {
        actorId: 'actor-123',
        venueAccountId: 'va-1',
        config: validConfig,
        ...lineage,
      },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ botId: 'actor-123', status: 'stopped' });

    expect(insertStoppedBot).toHaveBeenCalledTimes(1);
    const spec = insertStoppedBot.mock.calls[0]![0] as Record<string, unknown>;
    // caller-supplied id persisted (NOT generated)
    expect(spec.id).toBe('actor-123');
    expect(spec.creatorType).toBe('user');
    // creatorId = the subject user id (ctx.ownerId), NOT 'agent'/agentId
    expect(spec.creatorId).toBe('owner-1');
    expect(spec.ownerId).toBe('owner-1');
    // the specified venue account is honoured (not a default)
    expect(spec.venueAccountId).toBe('va-1');
    // lineage persisted
    expect(spec.blueprintId).toBe('bp-1');
    expect(spec.blueprintRevisionId).toBe('rev-1');
    expect(spec.configSnapshot).toEqual({ source: 'blueprint-payload' });
  });

  it('drives NO mark-running and NO lifecycle start enqueue', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const markBotRunning = vi.fn(async () => undefined);
    const publishToInbound = vi.fn(async () => undefined);
    const enqueueLifecycle = vi.fn(async () => undefined);
    const ctx = makeCtx({
      ownerId: 'owner-1',
      executionMode: 'live',
      publishToInbound,
      db: makeReadDb([[{ id: 'va-1' }]]),
      botRepo: { insertStoppedBot, markBotRunning } as unknown as ToolContext['botRepo'],
    });

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: validConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(true);
    // the deleted start steps: never mark running, never enqueue/publish a start
    expect(markBotRunning).not.toHaveBeenCalled();
    expect(publishToInbound).not.toHaveBeenCalled();
    expect(enqueueLifecycle).not.toHaveBeenCalled();
  });

  it('rejects a venue account not owned by the caller (not_found.resource, never persists)', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    // Empty venue-account rows → the owner-scoped ownership check fails.
    const ctx = makeInstantiateCtx(insertStoppedBot, []);

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-other', config: validConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('not_found.resource');
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });

  it('maps a paper+swap capability rejection to fault:false with the dedicated code (never persists)', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const ctx = makeInstantiateCtx(insertStoppedBot);
    const swapConfig = {
      symbol: 'ETH/USDC',
      strategy: { type: 'momentum', decisionMode: 'mechanical', params: MECH_PARAMS },
      execution: { mode: 'paper' },
      venue: 'jupiter',
      venueType: 'swap',
      swapAssets: { baseAsset: 'ETH', quoteAsset: 'USDC' },
    };

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: swapConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('execution_capability.paper_swap_not_supported');
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });

  it('rejects an invalid config (schema guard, never persists)', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const ctx = makeInstantiateCtx(insertStoppedBot);
    // Missing strategy → BotConfigSchema rejects.
    const badConfig = { symbol: 'BTC-USDC', execution: { mode: 'paper' }, venue: 'hyperliquid', venueType: 'orderbook' };

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: badConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('validation.invalid_payload');
    expect(result.error).toMatch(/bot config is invalid/i);
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });

  it('rejects a mode escalation beyond the owner mode (never persists)', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    // Owner is paper; a live bot escalates.
    const ctx = makeCtx({
      ownerId: 'owner-1',
      executionMode: 'paper',
      db: makeReadDb([[{ id: 'va-1' }]]),
      botRepo: { insertStoppedBot } as unknown as ToolContext['botRepo'],
    });
    const liveConfig = { ...validConfig, execution: { mode: 'live' } };

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: liveConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toMatch(/execution mode/i);
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });

  it('rejects a swap venue with a malformed symbol (swap-symbol guard, never persists)', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const ctx = makeInstantiateCtx(insertStoppedBot);
    // shadow mode on swap passes the capability guard + BotConfigSchema (symbol is
    // a plain string there), so the swap-symbol FORMAT guard is the one that runs.
    // A raw-address symbol passes the slash split but trips the address check.
    const swapConfig = {
      symbol: '0x1111111111111111111111111111111111111111/USDC',
      strategy: { type: 'momentum', decisionMode: 'mechanical', params: MECH_PARAMS },
      execution: { mode: 'shadow' },
      venue: 'jupiter',
      venueType: 'swap',
      swapAssets: { baseAsset: 'ETH', quoteAsset: 'USDC', baseDecimals: 18, quoteDecimals: 6 },
    };

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: swapConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.errorCode).toBe('validation.invalid_payload');
    expect(result.error).toMatch(/raw token address/i);
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });

  it('fails closed (fault:true) when the owner scope is unavailable', async () => {
    const insertStoppedBot = vi.fn(async () => ({ botId: 'actor-123' }));
    const ctx = makeCtx({
      db: makeReadDb([[{ id: 'va-1' }]]),
      botRepo: { insertStoppedBot } as unknown as ToolContext['botRepo'],
    });

    const result = await instantiateBotTool.execute(
      { actorId: 'actor-123', venueAccountId: 'va-1', config: validConfig, ...lineage },
      ctx,
    );

    expect(result.success).toBe(false);
    expect(result.fault).toBe(true);
    expect(result.errorCode).toBe('bot.owner_unavailable');
    expect(insertStoppedBot).not.toHaveBeenCalled();
  });
});

// ── Cross-owner trade-event feed reads (c4.9j) ──────────────────────────────
//
// scan_trade_events / get_events_by_ids / get_event_by_id are thin pass-throughs
// over PgJournal.scanAfter/getByIds/getById. They apply NO owner/actor filter
// (deliberate cross-owner). Tests spy on the PgJournal prototype to assert
// pass-through, the ISO→Date cursor parse, read-database category, and the
// ctx.db-absent guard. `stubDb` + afterEach(restoreAllMocks) are defined above.

describe('scan_trade_events — cross-owner cursor-based scan', () => {
  it('is registered read-database', () => {
    expect(scanTradeEventsTool).toBeDefined();
    expect(scanTradeEventsTool.category).toBe('read-database');
  });

  it('threads cursor (ISO→Date) / typePrefixes / limit through to PgJournal.scanAfter and returns { ok, events }', async () => {
    const eventRows = [{ id: 'ev-1' }, { id: 'ev-2' }];
    const spy = vi.spyOn(PgJournal.prototype, 'scanAfter').mockResolvedValue(eventRows as never);
    const ctx = makeCtx({ db: stubDb });

    const result = await scanTradeEventsTool.execute(
      {
        cursor: { createdAt: '2024-05-01T00:00:00.000Z', seenIds: ['a', 'b'] },
        typePrefixes: ['risk.', 'execution.failure'],
        limit: 200,
      },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: eventRows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [optsArg] = spy.mock.calls[0];
    const opts = optsArg as { cursor?: { createdAt: Date; seenIds: string[] }; typePrefixes?: string[]; limit: number };
    // Cursor createdAt reaches scanAfter as a Date (ISO→Date parsed).
    expect(opts.cursor?.createdAt).toBeInstanceOf(Date);
    expect(opts.cursor?.createdAt.toISOString()).toBe('2024-05-01T00:00:00.000Z');
    // seenIds passes verbatim; typePrefixes + limit thread through unchanged.
    expect(opts.cursor?.seenIds).toEqual(['a', 'b']);
    expect(opts.typePrefixes).toEqual(['risk.', 'execution.failure']);
    expect(opts.limit).toBe(200);
  });

  it('passes cursor: undefined when omitted', async () => {
    const spy = vi.spyOn(PgJournal.prototype, 'scanAfter').mockResolvedValue([] as never);
    const ctx = makeCtx({ db: stubDb });

    await scanTradeEventsTool.execute({ limit: 50 }, ctx);

    const [optsArg] = spy.mock.calls[0];
    const opts = optsArg as { cursor?: unknown; limit: number };
    expect(opts.cursor).toBeUndefined();
    expect(opts.limit).toBe(50);
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({});
    (ctx as { db?: unknown }).db = undefined;

    const result = await scanTradeEventsTool.execute({ limit: 10 }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_events_by_ids — cross-owner batch fetch by id', () => {
  it('is registered read-database', () => {
    expect(getEventsByIdsTool).toBeDefined();
    expect(getEventsByIdsTool.category).toBe('read-database');
  });

  it('threads ids through to PgJournal.getByIds and returns { ok, events }', async () => {
    const eventRows = [{ id: 'ev-1' }];
    const spy = vi.spyOn(PgJournal.prototype, 'getByIds').mockResolvedValue(eventRows as never);
    const ctx = makeCtx({ db: stubDb });

    const result = await getEventsByIdsTool.execute({ ids: ['ev-1', 'ev-2'] }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, events: eventRows });
    expect(spy).toHaveBeenCalledTimes(1);
    expect(spy.mock.calls[0][0]).toEqual(['ev-1', 'ev-2']);
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({});
    (ctx as { db?: unknown }).db = undefined;

    const result = await getEventsByIdsTool.execute({ ids: ['ev-1'] }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

describe('get_event_by_id — cross-owner single fetch by id', () => {
  it('is registered read-database', () => {
    expect(getEventByIdTool).toBeDefined();
    expect(getEventByIdTool.category).toBe('read-database');
  });

  it('threads id through to PgJournal.getById and returns { ok, event }', async () => {
    const eventRow = { id: 'ev-1', type: 'risk.breach' };
    const spy = vi.spyOn(PgJournal.prototype, 'getById').mockResolvedValue(eventRow as never);
    const ctx = makeCtx({ db: stubDb });

    const result = await getEventByIdTool.execute({ id: 'ev-1' }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, event: eventRow });
    expect(spy).toHaveBeenCalledTimes(1);
    expect(spy.mock.calls[0][0]).toBe('ev-1');
  });

  it('returns { ok, event: null } when the row is absent', async () => {
    vi.spyOn(PgJournal.prototype, 'getById').mockResolvedValue(null as never);
    const ctx = makeCtx({ db: stubDb });

    const result = await getEventByIdTool.execute({ id: 'missing' }, ctx);

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, event: null });
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({});
    (ctx as { db?: unknown }).db = undefined;

    const result = await getEventByIdTool.execute({ id: 'ev-1' }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});

// ── Cross-owner consumer-notification outbox scan (Wave E / E3-T T5) ─────────
//
// scan_consumer_notifications is a thin pass-through over
// ConsumerNotificationRepository.scanAfter (asc createdAt, id), mirroring
// scan_trade_events. It applies NO owner/actor filter (deliberate cross-owner):
// the system subject supplies `types` as the only narrowing filter. The fence is
// actor-type-only at the boundary (allowedActorTypes:['system']), so — like
// scan_trade_events — the tool itself only guards ctx.db-absent, not actor type.
// The consumer-only guarantee (absence from any skill tools/list) is asserted in
// the boundary skill-tool-map test.

describe('scan_consumer_notifications — cross-owner cursor-based scan', () => {
  it('is registered read-database', () => {
    expect(scanConsumerNotificationsTool).toBeDefined();
    expect(scanConsumerNotificationsTool.category).toBe('read-database');
  });

  it('returns notifications after the cursor for a system subject, threading cursor (ISO→Date) / types / limit through to scanAfter', async () => {
    const rows = [{ id: 'n-1' }, { id: 'n-2' }];
    const spy = vi.spyOn(ConsumerNotificationRepository.prototype, 'scanAfter').mockResolvedValue(rows as never);
    const ctx = makeCtx({ db: stubDb });

    const result = await scanConsumerNotificationsTool.execute(
      {
        cursor: { createdAt: '2024-05-01T00:00:00.000Z', seenIds: ['a', 'b'] },
        types: ['scan_completed', 'bot_status'],
        limit: 200,
      },
      ctx,
    );

    expect(result.success).toBe(true);
    expect(result.data).toEqual({ ok: true, notifications: rows });
    expect(spy).toHaveBeenCalledTimes(1);
    const [optsArg] = spy.mock.calls[0];
    const opts = optsArg as { cursor?: { createdAt: Date; seenIds: string[] }; types?: string[]; limit: number };
    // Cursor createdAt reaches scanAfter as a Date (ISO→Date parsed).
    expect(opts.cursor?.createdAt).toBeInstanceOf(Date);
    expect(opts.cursor?.createdAt.toISOString()).toBe('2024-05-01T00:00:00.000Z');
    // seenIds passes verbatim; types + limit thread through unchanged.
    expect(opts.cursor?.seenIds).toEqual(['a', 'b']);
    expect(opts.types).toEqual(['scan_completed', 'bot_status']);
    expect(opts.limit).toBe(200);
  });

  it('passes cursor: undefined when omitted', async () => {
    const spy = vi.spyOn(ConsumerNotificationRepository.prototype, 'scanAfter').mockResolvedValue([] as never);
    const ctx = makeCtx({ db: stubDb });

    await scanConsumerNotificationsTool.execute({ limit: 50 }, ctx);

    const [optsArg] = spy.mock.calls[0];
    const opts = optsArg as { cursor?: unknown; limit: number };
    expect(opts.cursor).toBeUndefined();
    expect(opts.limit).toBe(50);
  });

  it('rejects a limit above the 500 cap at schema parse time', () => {
    const parsed = scanConsumerNotificationsTool.parametersSchema.safeParse({ limit: 501 });
    expect(parsed.success).toBe(false);
  });

  it('fails fault:false when direct db access is unavailable', async () => {
    const ctx = makeCtx({});
    (ctx as { db?: unknown }).db = undefined;

    const result = await scanConsumerNotificationsTool.execute({ limit: 10 }, ctx);

    expect(result.success).toBe(false);
    expect(result.fault).toBe(false);
    expect(result.error).toContain('direct db access');
  });
});
