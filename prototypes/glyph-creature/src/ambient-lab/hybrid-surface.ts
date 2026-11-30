import type { Vec3 } from '../model';
import type { CustomSurfaceProvider } from '../scene';
import { BakedSurfaceSampler, orthonormalizePair } from './baked-surface';
import type { DriftSnapshot } from './drift-engine';
import { SdfSurfaceSampler } from './sdf-surface';

export type EngineMode = 'hybrid' | 'baked' | 'sdf';

const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));

export class HybridSurfaceSampler implements CustomSurfaceProvider {
  private engineMode: EngineMode = 'hybrid';
  private targetBlend = 0.25;
  private currentBlend = 0.25;
  private rimEnhance = true;

  private sdfPos: Vec3 = [0, 0, 0];
  private sdfX: Vec3 = [1, 0, 0];
  private sdfY: Vec3 = [0, 1, 0];

  private bakedPos: Vec3 = [0, 0, 0];
  private bakedX: Vec3 = [1, 0, 0];
  private bakedY: Vec3 = [0, 1, 0];

  constructor(
    readonly baked: BakedSurfaceSampler,
    readonly sdf: SdfSurfaceSampler,
  ) {}

  setRimEnhance(enabled: boolean) {
    this.rimEnhance = enabled;
    this.baked.setRimEnhance(enabled);
    this.sdf.setRimEnhance(enabled);
  }

  useRimEnhance(): boolean {
    return this.rimEnhance;
  }

  setEngineMode(mode: EngineMode) {
    this.engineMode = mode;
    if (mode === 'baked') this.targetBlend = 1;
    else if (mode === 'sdf') this.targetBlend = 0;
  }

  getEngineMode(): EngineMode {
    return this.engineMode;
  }

  getBlendFactor(): number {
    return this.currentBlend;
  }

  syncFromDrift(snapshot: DriftSnapshot, contextVec: ArrayLike<number> | null) {
    this.baked.setTargets(
      snapshot.primaryIndex,
      snapshot.secondaryIndex,
      snapshot.secondaryWeight,
      snapshot.mood,
    );
    this.sdf.updateTarget(contextVec, snapshot.mood);

    if (this.engineMode === 'baked') {
      this.targetBlend = 1;
    } else if (this.engineMode === 'sdf') {
      this.targetBlend = 0;
    } else {
      // Smoothstep crystallization curve: keeps forms sculptural rather than lingering in a muddy 50/50 cloud
      const c = clamp(snapshot.crystallization, 0, 1);
      const s = c * c * (3 - 2 * c);
      this.targetBlend = clamp(0.12 + 0.86 * s, 0, 1);
    }
  }

  beginFrame(time: number, dt: number): void {
    this.baked.beginFrame(time, dt);
    this.sdf.beginFrame(time, dt);
    const step = dt > 0 ? 1 - Math.exp(-dt * 2.0) : 0.25;
    this.currentBlend += (this.targetBlend - this.currentBlend) * step;
  }

  sample(id: number, index: number, time: number, seed: number, outPos: Vec3, outX: Vec3, outY: Vec3): number {
    if (this.engineMode === 'baked' || this.currentBlend > 0.995) {
      return this.baked.sample(id, index, time, seed, outPos, outX, outY);
    }
    if (this.engineMode === 'sdf' || this.currentBlend < 0.005) {
      return this.sdf.sample(id, index, time, seed, outPos, outX, outY);
    }

    const fwSdf = this.sdf.sample(id, index, time, seed, this.sdfPos, this.sdfX, this.sdfY);
    const fwBaked = this.baked.sample(id, index, time, seed, this.bakedPos, this.bakedX, this.bakedY);

    const w = this.currentBlend;
    const iw = 1 - w;
    for (let k = 0; k < 3; k++) {
      outPos[k] = this.sdfPos[k] * iw + this.bakedPos[k] * w;
      outX[k] = this.sdfX[k] * iw + this.bakedX[k] * w;
      outY[k] = this.sdfY[k] * iw + this.bakedY[k] * w;
    }
    orthonormalizePair(outX, outY);
    return fwSdf * iw + fwBaked * w;
  }

  isClosed(): boolean {
    return false;
  }

  fitExtent(): number {
    return this.sdf.fitExtent() * (1 - this.currentBlend) + this.baked.fitExtent() * this.currentBlend;
  }
}
