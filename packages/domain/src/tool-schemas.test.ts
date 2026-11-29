import { describe, it, expect } from 'vitest';
import { BotRiskSchema } from './config/schema.js';
import { getToolSchema } from './tool-schemas.js';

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
