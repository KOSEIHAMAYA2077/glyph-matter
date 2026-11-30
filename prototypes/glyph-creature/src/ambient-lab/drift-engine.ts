export type ComparisonMode = 'association' | 'periodic' | 'trace';
export type MotionKind = 'pulse' | 'flap' | 'undulate' | 'spin' | 'sway' | 'breathe';

export interface MoodState {
  energy: number;
  organic: number;
  expansion: number;
  elevation: number;
}

export interface CatalogShapeMeta {
  index: number;
  id: string;
  nameJa: string;
  category: string;
  generator: string;
  motionKind?: MotionKind;
}

export interface ShapeCandidate {
  index: number;
  id: string;
  nameJa: string;
  category: string;
  score: number;
}

export interface MoodAxes {
  energy: number[];
  organic: number[];
  expansion: number[];
  elevation: number[];
}

export interface DriftConfig {
  decay?: number;
  inputWeight?: number;
  moodEma?: number;
  cooldownSeconds?: number;
  periodicIntervalSeconds?: number;
  switchMargin?: number;
  momentumGain?: number;
  traceBaseIndex?: number;
}

export interface DriftSnapshot {
  primaryIndex: number;
  secondaryIndex: number;
  secondaryWeight: number;
  crystallization: number;
  momentum: number;
  mood: MoodState;
  topCandidates: ShapeCandidate[];
  pinnedIndex: number | null;
  mode: ComparisonMode;
  lastReason: string;
}

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));

function dot(a: ArrayLike<number>, b: ArrayLike<number>): number {
  let sum = 0;
  for (let i = 0; i < a.length; i++) sum += a[i] * b[i];
  return sum;
}

function normalizeInto(vec: Float32Array): Float32Array {
  let sq = 0;
  for (let i = 0; i < vec.length; i++) sq += vec[i] * vec[i];
  const norm = Math.sqrt(sq);
  if (norm > 1e-8) {
    for (let i = 0; i < vec.length; i++) vec[i] /= norm;
  }
  return vec;
}

export class SemanticDriftEngine {
  readonly dims: number;
  readonly shapeCount: number;
  readonly embeddings: Float32Array;
  readonly contextVec: Float32Array;
  private mood: MoodState = { energy: 0, organic: 0.2, expansion: 0, elevation: 0 };
  private mode: ComparisonMode = 'association';
  private pinnedIndex: number | null = null;
  private primaryIndex: number;
  private secondaryIndex: number;
  private secondaryWeight = 0;
  private crystallization = 0.25;
  private momentum = 0;
  private lastSwitchAt = -100;
  private lastPeriodicAt = 0;
  private periodicCursor = 0;
  private topCandidates: ShapeCandidate[] = [];
  private lastReason = '初期状態';
  private hasContext = false;

  private readonly decay: number;
  private readonly inputWeight: number;
  private readonly moodEma: number;
  private cooldownSeconds: number;
  private periodicIntervalSeconds: number;
  private readonly switchMargin: number;
  private readonly momentumGain: number;
  private readonly traceBaseIndex: number;

  constructor(
    readonly shapes: CatalogShapeMeta[],
    embeddingsInt8: Int8Array,
    readonly moodAxes: MoodAxes,
    dims = 128,
    config: DriftConfig = {},
  ) {
    this.dims = dims;
    this.shapeCount = shapes.length;
    if (embeddingsInt8.length !== this.shapeCount * dims) {
      throw new Error(`Expected ${this.shapeCount * dims} embedding bytes, got ${embeddingsInt8.length}`);
    }
    this.embeddings = new Float32Array(embeddingsInt8.length);
    for (let s = 0; s < this.shapeCount; s++) {
      const base = s * dims;
      let sq = 0;
      for (let d = 0; d < dims; d++) {
        const val = embeddingsInt8[base + d] / 127;
        this.embeddings[base + d] = val;
        sq += val * val;
      }
      const norm = Math.sqrt(sq) || 1;
      for (let d = 0; d < dims; d++) this.embeddings[base + d] /= norm;
    }

    this.contextVec = new Float32Array(dims);
    this.decay = config.decay ?? 0.78;
    this.inputWeight = config.inputWeight ?? 0.62;
    this.moodEma = config.moodEma ?? 0.45;
    this.cooldownSeconds = config.cooldownSeconds ?? 8;
    this.periodicIntervalSeconds = config.periodicIntervalSeconds ?? 18;
    this.switchMargin = config.switchMargin ?? 0.035;
    this.momentumGain = config.momentumGain ?? 0.46;
    const sphereIdx = shapes.findIndex((s) => s.id === 'sphere_pure' || s.id === 'quiet_core');
    this.traceBaseIndex = config.traceBaseIndex ?? (sphereIdx >= 0 ? sphereIdx : 0);
    this.primaryIndex = this.traceBaseIndex;
    this.secondaryIndex = this.traceBaseIndex;
    this.topCandidates = this.shapes.slice(0, 3).map((s) => ({
      index: s.index,
      id: s.id,
      nameJa: s.nameJa,
      category: s.category,
      score: 0,
    }));
  }

  setMode(mode: ComparisonMode, nowSeconds = 0) {
    this.mode = mode;
    if (mode === 'trace' && this.pinnedIndex === null) {
      this.primaryIndex = this.traceBaseIndex;
      this.secondaryIndex = this.traceBaseIndex;
      this.secondaryWeight = 0;
      this.lastReason = 'Traceモード（形固定）';
    } else if (mode === 'periodic') {
      this.lastPeriodicAt = nowSeconds;
      this.lastReason = 'Periodicモード（内容非連動の定期変化）';
    } else {
      this.lastReason = 'Associationモード（時間窓の曖昧連想）';
    }
  }

  setCooldown(seconds: number) {
    this.cooldownSeconds = Math.max(0.5, seconds);
  }

  setPeriodicInterval(seconds: number) {
    this.periodicIntervalSeconds = Math.max(2, seconds);
  }

  pinShape(index: number | null) {
    if (index === null) {
      this.pinnedIndex = null;
      this.lastReason = 'ピン留め解除';
      return;
    }
    const clamped = Math.max(0, Math.min(this.shapeCount - 1, Math.floor(index)));
    this.pinnedIndex = clamped;
    this.primaryIndex = clamped;
    this.secondaryIndex = clamped;
    this.secondaryWeight = 0;
    this.crystallization = Math.max(this.crystallization, 0.85);
    this.lastReason = `手動固定: ${this.shapes[clamped].nameJa}`;
  }

  reset(nowSeconds = 0) {
    this.contextVec.fill(0);
    this.hasContext = false;
    this.mood = { energy: 0, organic: 0.2, expansion: 0, elevation: 0 };
    this.pinnedIndex = null;
    this.primaryIndex = this.traceBaseIndex;
    this.secondaryIndex = this.traceBaseIndex;
    this.secondaryWeight = 0;
    this.crystallization = 0.25;
    this.momentum = 0;
    this.lastSwitchAt = nowSeconds - this.cooldownSeconds;
    this.lastPeriodicAt = nowSeconds;
    this.lastReason = 'リセット';
  }

  ingestEmbedding(vec: ArrayLike<number>, nowSeconds: number): DriftSnapshot {
    if (vec.length !== this.dims) {
      throw new Error(`Expected ${this.dims}-dim vector, got ${vec.length}`);
    }
    // 1. Update decaying time-window context vector
    if (!this.hasContext) {
      for (let d = 0; d < this.dims; d++) this.contextVec[d] = vec[d];
      this.hasContext = true;
    } else {
      for (let d = 0; d < this.dims; d++) {
        this.contextVec[d] = this.contextVec[d] * this.decay + vec[d] * this.inputWeight;
      }
    }
    normalizeInto(this.contextVec);

    // 2. Project continuous mood axes smoothly
    const rawMood: MoodState = {
      energy: Math.tanh(dot(this.contextVec, this.moodAxes.energy) * 3.4),
      organic: Math.tanh(dot(this.contextVec, this.moodAxes.organic) * 3.4),
      expansion: Math.tanh(dot(this.contextVec, this.moodAxes.expansion) * 3.4),
      elevation: Math.tanh(dot(this.contextVec, this.moodAxes.elevation) * 3.4),
    };
    this.mood = {
      energy: this.mood.energy + (rawMood.energy - this.mood.energy) * this.moodEma,
      organic: this.mood.organic + (rawMood.organic - this.mood.organic) * this.moodEma,
      expansion: this.mood.expansion + (rawMood.expansion - this.mood.expansion) * this.moodEma,
      elevation: this.mood.elevation + (rawMood.elevation - this.mood.elevation) * this.moodEma,
    };

    // 3. Score all 360 shapes against time-window context vector
    const scores = new Float32Array(this.shapeCount);
    const ranked = new Int32Array(this.shapeCount);
    for (let s = 0; s < this.shapeCount; s++) {
      const base = s * this.dims;
      let sum = 0;
      for (let d = 0; d < this.dims; d++) {
        sum += this.contextVec[d] * this.embeddings[base + d];
      }
      scores[s] = sum;
      ranked[s] = s;
    }
    ranked.sort((a, b) => scores[b] - scores[a]);

    this.topCandidates = [0, 1, 2].map((rank) => {
      const idx = ranked[rank];
      const meta = this.shapes[idx];
      return {
        index: idx,
        id: meta.id,
        nameJa: meta.nameJa,
        category: meta.category,
        score: scores[idx],
      };
    });

    const top1Idx = ranked[0];
    const top2Idx = ranked[1];
    const top1Score = scores[top1Idx];
    const top2Score = scores[top2Idx];
    const rank10Score = scores[ranked[Math.min(9, this.shapeCount - 1)]];

    // Crystallization rises when the context theme focuses around specific concepts
    const targetCrystal = clamp((top1Score - 0.2) * 1.45 + (top1Score - rank10Score) * 2.2, 0.12, 1.0);
    this.crystallization += (targetCrystal - this.crystallization) * 0.45;

    // 4. Respect manual pin first
    if (this.pinnedIndex !== null) {
      this.primaryIndex = this.pinnedIndex;
      this.secondaryIndex = this.pinnedIndex;
      this.secondaryWeight = 0;
      return this.getSnapshot();
    }

    if (this.mode === 'trace') {
      this.primaryIndex = this.traceBaseIndex;
      this.secondaryIndex = this.traceBaseIndex;
      this.secondaryWeight = 0;
      this.momentum = 0;
      return this.getSnapshot();
    }

    if (this.mode === 'periodic') {
      return this.tick(nowSeconds);
    }

    // 5. Hysteresis + cooldown for Association mode
    const currentScore = scores[this.primaryIndex];
    if (top1Idx !== this.primaryIndex && top1Score > currentScore + this.switchMargin) {
      const advantage = clamp((top1Score - currentScore) / 0.18, 0.25, 1.0);
      this.momentum = clamp(this.momentum + this.momentumGain * advantage, 0, 1);
      if (this.momentum >= 0.99 && nowSeconds - this.lastSwitchAt >= this.cooldownSeconds) {
        this.primaryIndex = top1Idx;
        this.lastSwitchAt = nowSeconds;
        this.momentum = 0;
        this.lastReason = `連想遷移 → ${this.shapes[top1Idx].nameJa}`;
      } else {
        this.lastReason = `気配が蓄積中 (${this.shapes[top1Idx].nameJa} ${(this.momentum * 100).toFixed(0)}%)`;
      }
    } else {
      this.momentum = Math.max(0, this.momentum - 0.22);
      this.lastReason = `現在形を維持: ${this.shapes[this.primaryIndex].nameJa}`;
    }

    // Ambiguous secondary blend if runner-up is close to primary
    const partnerIdx = top1Idx === this.primaryIndex ? top2Idx : top1Idx;
    const partnerScore = scores[partnerIdx];
    const gap = Math.max(0, scores[this.primaryIndex] - partnerScore);
    this.secondaryIndex = partnerIdx;
    this.secondaryWeight = partnerScore > 0.25 ? clamp(0.42 * Math.exp(-gap * 14), 0, 0.42) : 0;

    return this.getSnapshot();
  }

  tick(nowSeconds: number): DriftSnapshot {
    if (this.pinnedIndex === null && this.mode === 'periodic') {
      if (nowSeconds - this.lastPeriodicAt >= this.periodicIntervalSeconds) {
        this.periodicCursor = (this.periodicCursor + 1) % this.shapeCount;
        // Spread periodic jumps deterministically across categories
        const nextIdx = (this.periodicCursor * 37 + 11) % this.shapeCount;
        this.primaryIndex = nextIdx;
        this.secondaryIndex = (nextIdx + 1) % this.shapeCount;
        this.secondaryWeight = 0.15;
        this.crystallization = 0.78;
        this.lastPeriodicAt = nowSeconds;
        this.lastReason = `Periodic遷移 → ${this.shapes[nextIdx].nameJa}`;
      }
    }
    return this.getSnapshot();
  }

  getSnapshot(): DriftSnapshot {
    return {
      primaryIndex: this.primaryIndex,
      secondaryIndex: this.secondaryIndex,
      secondaryWeight: this.secondaryWeight,
      crystallization: this.crystallization,
      momentum: this.momentum,
      mood: { ...this.mood },
      topCandidates: this.topCandidates.map((c) => ({ ...c })),
      pinnedIndex: this.pinnedIndex,
      mode: this.mode,
      lastReason: this.lastReason,
    };
  }
}
