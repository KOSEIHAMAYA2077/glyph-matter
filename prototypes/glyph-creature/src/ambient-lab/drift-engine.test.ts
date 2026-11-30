import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';
// @ts-ignore Plain JS module shared with runtime
import { createStaticEncoder } from '../task-student-v1/static-runtime/encoder.mjs';
import { createBakedLibraryFromBuffers, type BakedCatalogJSON } from './baked-surface';
import { SemanticDriftEngine } from './drift-engine';

const LAB_DIR = path.resolve(__dirname, '../../public/ambient-lab');
const STATIC_ASSETS_DIR = path.resolve(__dirname, '../../../../experiments/bonsai-task-student-v1/static-candidate/assets');

function loadRealTestContext() {
  const catalog = JSON.parse(fs.readFileSync(path.join(LAB_DIR, 'baked-catalog.json'), 'utf8')) as BakedCatalogJSON;
  const shapesRaw = fs.readFileSync(path.join(LAB_DIR, 'baked-shapes.bin'));
  const embRaw = fs.readFileSync(path.join(LAB_DIR, 'baked-embeddings.bin'));
  const lib = createBakedLibraryFromBuffers(
    catalog,
    shapesRaw.buffer.slice(shapesRaw.byteOffset, shapesRaw.byteOffset + shapesRaw.byteLength),
    embRaw.buffer.slice(embRaw.byteOffset, embRaw.byteOffset + embRaw.byteLength),
  );
  const tokenizerJSON = JSON.parse(fs.readFileSync(path.join(STATIC_ASSETS_DIR, 'tokenizer.json'), 'utf8'));
  const tableRaw = fs.readFileSync(path.join(STATIC_ASSETS_DIR, 'table-128-float16.bin'));
  const encoder = createStaticEncoder(
    tokenizerJSON,
    tableRaw.buffer.slice(tableRaw.byteOffset, tableRaw.byteOffset + tableRaw.byteLength),
  );
  return { lib, encoder };
}

describe('SemanticDriftEngine', () => {
  it('prevents single-sentence thrashing via hysteresis and switches after sustained thematic drift', () => {
    const { lib, encoder } = loadRealTestContext();
    const engine = new SemanticDriftEngine(
      lib.catalog.shapes,
      lib.embeddingsInt8,
      lib.catalog.moodAxes,
      lib.catalog.embeddingDims,
      { cooldownSeconds: 6, momentumGain: 0.48 },
    );

    const initialIndex = engine.getSnapshot().primaryIndex;
    const singleNoise = encoder.encode('深い海の底でクラゲがゆらゆら漂っている');
    expect(singleNoise.vector).toBeTruthy();

    // First single sentence should build momentum without snapping immediately if cooldown/hysteresis holds
    const snap1 = engine.ingestEmbedding(singleNoise.vector!, 1);
    expect(snap1.primaryIndex).toBe(initialIndex);
    expect(snap1.momentum).toBeGreaterThan(0);

    // Sustained thematic input past cooldown should crystallize & switch to jellyfish
    engine.ingestEmbedding(encoder.encode('光の届かない深海でクラゲの触手が揺れる').vector!, 4);
    const snap3 = engine.ingestEmbedding(encoder.encode('海月が水中を青く透明に漂う').vector!, 10);
    const jellyfishIdx = lib.catalog.shapes.findIndex((s) => s.id === 'jellyfish');
    expect(snap3.primaryIndex).toBe(jellyfishIdx);
    expect(snap3.crystallization).toBeGreaterThan(0.3);
    expect(snap3.topCandidates).toHaveLength(3);
  });

  it('projects continuous mood axes cleanly within [-1, 1]', () => {
    const { lib, encoder } = loadRealTestContext();
    const engine = new SemanticDriftEngine(
      lib.catalog.shapes,
      lib.embeddingsInt8,
      lib.catalog.moodAxes,
      lib.catalog.embeddingDims,
    );

    const energetic = encoder.encode('激しい嵐の雷鳴と火花が踊り回転する').vector!;
    const s1 = engine.ingestEmbedding(energetic, 1);
    const calm = encoder.encode('静寂の深海で穏やかに眠り佇む').vector!;
    const s2 = engine.ingestEmbedding(calm, 2);

    for (const m of [s1.mood, s2.mood]) {
      expect(m.energy).toBeGreaterThanOrEqual(-1);
      expect(m.energy).toBeLessThanOrEqual(1);
      expect(m.organic).toBeGreaterThanOrEqual(-1);
      expect(m.organic).toBeLessThanOrEqual(1);
      expect(m.expansion).toBeGreaterThanOrEqual(-1);
      expect(m.expansion).toBeLessThanOrEqual(1);
      expect(m.elevation).toBeGreaterThanOrEqual(-1);
      expect(m.elevation).toBeLessThanOrEqual(1);
    }
    expect(s1.mood.energy).toBeGreaterThan(s2.mood.energy);
  });

  it('respects trace, periodic, and manual pin priorities', () => {
    const { lib, encoder } = loadRealTestContext();
    const engine = new SemanticDriftEngine(
      lib.catalog.shapes,
      lib.embeddingsInt8,
      lib.catalog.moodAxes,
      lib.catalog.embeddingDims,
      { periodicIntervalSeconds: 4 },
    );

    const sphereIdx = engine.getSnapshot().primaryIndex;
    engine.setMode('trace', 0);
    const traceSnap = engine.ingestEmbedding(encoder.encode('花火が夜空に弾ける').vector!, 10);
    expect(traceSnap.primaryIndex).toBe(sphereIdx);

    engine.setMode('periodic', 0);
    const p1 = engine.tick(5);
    expect(p1.primaryIndex).not.toBe(sphereIdx);

    const targetPin = 42;
    engine.pinShape(targetPin);
    const pinnedSnap = engine.tick(20);
    expect(pinnedSnap.primaryIndex).toBe(targetPin);
    expect(pinnedSnap.pinnedIndex).toBe(targetPin);
  });
});
