import { z } from 'zod';

// --- Indicator sub-schemas (shared by TechnicalConfig and MechanicalParams) ---

export const RsiParamsSchema = z.object({
  enabled: z.boolean().default(true),
  period: z.number().int().min(2).default(14),
  healthyMin: z.number().default(40),
  healthyMax: z.number().default(70),
  overbought: z.number().default(80),
  weakBelow: z.number().default(30),
}).default({});

export const MacdParamsSchema = z.object({
  enabled: z.boolean().default(true),
  fast: z.number().int().default(12),
  slow: z.number().int().default(26),
  signal: z.number().int().default(9),
}).default({});

export const VolumeParamsSchema = z.object({
  enabled: z.boolean().default(true),
  strongRatio: z.number().default(1.5),
  weakRatio: z.number().default(0.5),
  recentBars: z.number().int().default(4),
  avgBars: z.number().int().default(20),
}).default({});

export const ChochParamsSchema = z.object({
  enabled: z.boolean().default(false),
  swingLookback: z.number().int().default(5),
  minSwingPct: z.number().default(0.01),
  minSwings: z.number().int().default(4),
  confirmBars: z.number().int().default(2),
  rejectOnBearish: z.boolean().default(false),
}).default({});

export const SupportResistanceParamsSchema = z.object({
  enabled: z.boolean().default(false),
  lookback: z.number().int().default(50),
  breakoutThreshold: z.number().default(0.005),
}).default({});

export const VwapParamsSchema = z.object({
  enabled: z.boolean().default(false),
  period: z.number().int().min(2).default(24),
}).default({});

export const PriceActionParamsSchema = z.object({
  enabled: z.boolean().default(true),
  minChange24hPct: z.number().default(3),
  maxChange24hPct: z.number().default(50),
}).default({});

export const ConfidenceWeightsSchema = z.object({
  rsiWeight: z.number().default(0.15),
  macdCrossoverWeight: z.number().default(0.20),
  macdIncreasingWeight: z.number().default(0.10),
  volumeWeight: z.number().default(0.15),
  breakoutWeight: z.number().default(0.15),
  chochBullishWeight: z.number().default(0.15),
  chochBearishPenalty: z.number().default(0.10),
  priceActionWeight: z.number().default(0.10),
  vwapWeight: z.number().default(0),
  minConfidence: z.number().default(0.45),
  minReasons: z.number().int().default(2),
}).default({});

export const IndicatorConfigSchema = z.object({
  rsi: RsiParamsSchema,
  macd: MacdParamsSchema,
  volume: VolumeParamsSchema,
  choch: ChochParamsSchema,
  supportResistance: SupportResistanceParamsSchema,
  vwap: VwapParamsSchema,
  priceAction: PriceActionParamsSchema,
  confidence: ConfidenceWeightsSchema,
});

export const SentimentConfigSchema = z.object({
  enabled: z.boolean().default(false),
  minDataPoints: z.number().int().min(1).default(5),
  positiveThreshold: z.number().min(0).max(1).default(0.2),
  negativeThreshold: z.number().min(-1).max(0).default(-0.2),
  maxBoost: z.number().min(0).max(0.5).default(0.1),
}).default({});

// Strict: an unrecognised key (e.g. a regime key like `emaFast`, or `rsiPeriod`
// instead of `indicators.rsi.period`) must fail validation rather than be
// silently stripped, otherwise the bot is accepted but runs with missing config.
export const MechanicalParamsSchema = z.object({
  // Candle fetching
  candleInterval: z.enum(['5m', '15m', '1h', '4h', '1d']).default('15m'),
  candleLimit: z.number().int().min(20).max(500).default(48),
  minCandleCount: z.number().int().min(5).default(20),

  // Exit targets (strategy-level, not risk guards)
  stopLossPct: z.number().min(0).max(100),
  takeProfitPct: z.number().min(0),
  trailingStopPct: z.number().min(0).max(100).nullable().default(null),

  // Indicator suite (strict here only; IndicatorConfigSchema is shared with the
  // agent-side TechnicalConfigSchema and stays lenient).
  indicators: IndicatorConfigSchema.strict().default({}),

  // Signal interpretation
  signalBias: z.enum(['trend-following', 'mean-reverting']).default('trend-following'),

  // Sentiment
  sentiment: SentimentConfigSchema,

  // Position sizing
  positionSize: z.string().min(1),
  positionSizeMode: z.enum(['fixed', 'percent_equity']).default('fixed'),
}).strict();
