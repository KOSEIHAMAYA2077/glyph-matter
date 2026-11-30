import { describe, expect, it } from 'vitest';
import type { Vec3 } from '../model';
import { SdfSurfaceSampler, evaluateSdfRecipe, smin, synthesizeSdfRecipe } from './sdf-surface';

describe('SdfSurfaceSampler', () => {
  it('smooth minimum stays finite and strictly below or equal to min(a, b)', () => {
    expect(smin(0.4, 0.5, 0.2)).toBeLessThanOrEqual(0.4);
    expect(smin(0.4, 0.5, 0.0)).toBe(0.4);
  });

  it('keeps 512 glyphs finite, bounded, and moving tangentially under extreme moods', () => {
    const extremeMood = { energy: 1, organic: 1, expansion: 1, elevation: -1 };
    const sampler = new SdfSurfaceSampler(extremeMood);
    const fakeVec = Float32Array.from({ length: 128 }, (_, i) => Math.sin(i * 0.7));
    sampler.updateTarget(fakeVec, extremeMood);

    const recipe = synthesizeSdfRecipe(fakeVec, extremeMood);
    expect(Number.isFinite(evaluateSdfRecipe([0, 0, 0], recipe))).toBe(true);

    const firstPositions: Vec3[] = [];
    const pos: Vec3 = [0, 0, 0];
    const x: Vec3 = [1, 0, 0];
    const y: Vec3 = [0, 1, 0];

    sampler.beginFrame(0, 0.033);
    for (let i = 0; i < 512; i++) {
      const fw = sampler.sample(i, i, 0, 1, pos, x, y);
      expect(fw).toBeGreaterThanOrEqual(0);
      expect(fw).toBeLessThanOrEqual(1);
      expect(pos.every(Number.isFinite)).toBe(true);
      expect(Math.hypot(pos[0], pos[1], pos[2])).toBeLessThanOrEqual(2.21);
      expect(Math.hypot(x[0], x[1], x[2])).toBeCloseTo(1, 3);
      expect(Math.hypot(y[0], y[1], y[2])).toBeCloseTo(1, 3);
      firstPositions.push([...pos]);
    }

    // Advance 30 frames and ensure stability + tangential drift
    let movedCount = 0;
    for (let frame = 1; frame <= 30; frame++) {
      const t = frame * 0.033;
      sampler.beginFrame(t, 0.033);
      for (let i = 0; i < 512; i++) {
        sampler.sample(i, i, t, 1, pos, x, y);
        expect(pos.every(Number.isFinite)).toBe(true);
        expect(Math.hypot(pos[0], pos[1], pos[2])).toBeLessThanOrEqual(2.21);
        if (frame === 30) {
          const dist = Math.hypot(
            pos[0] - firstPositions[i][0],
            pos[1] - firstPositions[i][1],
            pos[2] - firstPositions[i][2],
          );
          if (dist > 1e-4) movedCount++;
        }
      }
    }
    expect(movedCount).toBeGreaterThan(450);
  });
});
