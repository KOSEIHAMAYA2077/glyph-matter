import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
import type { Vec3 } from '../model';
import { BakedSurfaceSampler, createBakedLibraryFromBuffers, type BakedCatalogJSON } from './baked-surface';

const LAB_DIR = path.resolve(__dirname, '../../public/ambient-lab');

describe('BakedSurfaceSampler', () => {
  it('loads 360 baked shapes with finite normalized samples and unit-length frames', () => {
    const catalog = JSON.parse(fs.readFileSync(path.join(LAB_DIR, 'baked-catalog.json'), 'utf8')) as BakedCatalogJSON;
    const shapesRaw = fs.readFileSync(path.join(LAB_DIR, 'baked-shapes.bin'));
    const embRaw = fs.readFileSync(path.join(LAB_DIR, 'baked-embeddings.bin'));

    const lib = createBakedLibraryFromBuffers(
      catalog,
      shapesRaw.buffer.slice(shapesRaw.byteOffset, shapesRaw.byteOffset + shapesRaw.byteLength),
      embRaw.buffer.slice(embRaw.byteOffset, embRaw.byteOffset + embRaw.byteLength),
    );

    expect(lib.catalog.shapeCount).toBe(360);
    expect(lib.catalog.samplesPerShape).toBe(512);
    expect(lib.catalog.surfaceCount).toBe(368);
    expect(lib.catalog.featureCount).toBe(144);
    expect(lib.catalog.shapes.every((s) => Boolean(s.motionKind))).toBe(true);

    const sampler = new BakedSurfaceSampler(lib);
    expect(sampler.useRimEnhance()).toBe(true);
    const mood = { energy: 0.3, organic: 0.5, expansion: 0.2, elevation: 0.1 };
    const pos: Vec3 = [0, 0, 0];
    const x: Vec3 = [1, 0, 0];
    const y: Vec3 = [0, 1, 0];

    let featureHits = 0;
    let surfaceHits = 0;
    // Check across shapes covering all motion archetypes
    for (let s = 0; s < 360; s += 15) {
      sampler.setTargets(s, (s + 1) % 360, 0.3, mood);
      sampler.beginFrame(1.5, 0.033);
      for (let g = 0; g < 32; g++) {
        const fw = sampler.sample(g * 31, g, 1.5, 1, pos, x, y);
        expect(fw === 0 || fw === 1).toBe(true);
        if (fw === 1) featureHits++;
        else surfaceHits++;
        expect(pos.every(Number.isFinite)).toBe(true);
        expect(Math.hypot(pos[0], pos[1], pos[2])).toBeLessThanOrEqual(2.2);
        expect(Math.hypot(x[0], x[1], x[2])).toBeGreaterThan(0.5);
        expect(Math.hypot(y[0], y[1], y[2])).toBeGreaterThan(0.5);
      }
    }
    expect(featureHits).toBeGreaterThan(0);
    expect(surfaceHits).toBeGreaterThan(0);
  });
});
