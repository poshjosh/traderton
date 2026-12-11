import { describe, it, expect } from 'vitest';
import { BotRiskSchema, MechanicalParamsSchema } from './config/schema.js';
import { getToolSchema } from './tool-schemas.js';

describe('mechanical strategy tool examples', () => {
  it.each(['create_bot.config.strategy', 'create_bot.config.strategy.params', 'adjust_bot_config.config.strategy.params'])(
    '%s example parses through MechanicalParamsSchema',
    (name) => {
      const example = getToolSchema(name)!.example as Record<string, unknown>;
      const parsed = MechanicalParamsSchema.safeParse(
        name === 'adjust_bot_config.config.strategy.params'
          ? { stopLossPct: 3, takeProfitPct: 5, positionSize: '2', ...example }
          : (example.params ?? example),
      );
      expect(parsed.success).toBe(true);
    },
  );
});

describe('bot risk tool schemas', () => {
  it.each(['create_bot.config.risk', 'adjust_bot_config.config.risk'])(
    '%s advertises exactly the keys BotRiskSchema accepts',
    (name) => {
      const advertised = Object.keys(
        (getToolSchema(name)!.schema as { properties: Record<string, unknown> }).properties,
      ).sort();
      const accepted = Object.keys(BotRiskSchema.shape).sort();
      expect(advertised).toEqual(accepted);
      expect((getToolSchema(name)!.schema as { additionalProperties?: boolean }).additionalProperties).toBe(false);
    },
  );

  it('create_bot.config.risk example is accepted by BotRiskSchema', () => {
    const example = getToolSchema('create_bot.config.risk')!.example;
    expect(() => BotRiskSchema.parse(example)).not.toThrow();
  });
});
