import type { Vec3 } from '../model';
import type { CustomSurfaceProvider } from '../scene';
import type { CatalogShapeMeta, MoodAxes, MoodState, MotionKind } from './drift-engine';

export interface BakedCatalogJSON {
  version: number;
  shapeCount: number;
  samplesPerShape: number;
  surfaceCount?: number;
  featureCount?: number;
  posBound: number;
  embeddingDims: number;
  moodAxes: MoodAxes;
  shapes: CatalogShapeMeta[];
}

export interface BakedLibraryData {
  catalog: BakedCatalogJSON;
  embeddingsInt8: Int8Array;
  positions: Float32Array;
  normals: Float32Array;
  tangents: Float32Array;
}

const BYTES_PER_SAMPLE = 12;
const TAU = Math.PI * 2;
const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));

function hashU32(n: number): number {
  let x = (n + 0x9e3779b9) | 0;
  x = Math.imul(x ^ (x >>> 16), 0x21f0aaad);
  x = Math.imul(x ^ (x >>> 15), 0x735a2d97);
  return (x ^ (x >>> 15)) >>> 0;
}

export function createBakedLibraryFromBuffers(
  catalog: BakedCatalogJSON,
  shapesBuffer: ArrayBuffer,
  embeddingsBuffer: ArrayBuffer,
): BakedLibraryData {
  const totalSamples = catalog.shapeCount * catalog.samplesPerShape;
  const expectedBytes = totalSamples * BYTES_PER_SAMPLE;
  if (shapesBuffer.byteLength !== expectedBytes) {
    throw new Error(`Expected ${expectedBytes} bytes in baked-shapes.bin, got ${shapesBuffer.byteLength}`);
  }
  const embeddingsInt8 = new Int8Array(embeddingsBuffer);
  const expectedEmb = catalog.shapeCount * catalog.embeddingDims;
  if (embeddingsInt8.length !== expectedEmb) {
    throw new Error(`Expected ${expectedEmb} bytes in baked-embeddings.bin, got ${embeddingsInt8.length}`);
  }

  const view = new DataView(shapesBuffer);
  const positions = new Float32Array(totalSamples * 3);
  const normals = new Float32Array(totalSamples * 3);
  const tangents = new Float32Array(totalSamples * 3);

  const posScale = catalog.posBound / 32767;
  let offset = 0;
  for (let i = 0; i < totalSamples; i++) {
    const o3 = i * 3;
    positions[o3] = view.getInt16(offset, true) * posScale;
    positions[o3 + 1] = view.getInt16(offset + 2, true) * posScale;
    positions[o3 + 2] = view.getInt16(offset + 4, true) * posScale;

    normals[o3] = view.getInt8(offset + 6) / 127;
    normals[o3 + 1] = view.getInt8(offset + 7) / 127;
    normals[o3 + 2] = view.getInt8(offset + 8) / 127;

    tangents[o3] = view.getInt8(offset + 9) / 127;
    tangents[o3 + 1] = view.getInt8(offset + 10) / 127;
    tangents[o3 + 2] = view.getInt8(offset + 11) / 127;
    offset += BYTES_PER_SAMPLE;
  }

  return { catalog, embeddingsInt8, positions, normals, tangents };
}

export async function loadBakedLibrary(baseUrl = './ambient-lab'): Promise<BakedLibraryData> {
  const cleanBase = baseUrl.replace(/\/$/, '');
  const [catRes, shapesRes, embRes] = await Promise.all([
    fetch(`${cleanBase}/baked-catalog.json`),
    fetch(`${cleanBase}/baked-shapes.bin`),
    fetch(`${cleanBase}/baked-embeddings.bin`),
  ]);
  if (!catRes.ok || !shapesRes.ok || !embRes.ok) {
    throw new Error(`Failed loading baked library assets from ${cleanBase}`);
  }
  const [catalog, shapesBuffer, embeddingsBuffer] = await Promise.all([
    catRes.json() as Promise<BakedCatalogJSON>,
    shapesRes.arrayBuffer(),
    embRes.arrayBuffer(),
  ]);
  return createBakedLibraryFromBuffers(catalog, shapesBuffer, embeddingsBuffer);
}

function orthonormalizeFromNormal(
  nx: number, ny: number, nz: number,
  tx: number, ty: number, tz: number,
  outX: Vec3, outY: Vec3,
) {
  const nLen = Math.hypot(nx, ny, nz);
  if (nLen < 1e-6) {
    outX[0] = 1; outX[1] = 0; outX[2] = 0;
    outY[0] = 0; outY[1] = 1; outY[2] = 0;
    return;
  }
  nx /= nLen; ny /= nLen; nz /= nLen;
  const dotTN = tx * nx + ty * ny + tz * nz;
  let ux = tx - nx * dotTN;
  let uy = ty - ny * dotTN;
  let uz = tz - nz * dotTN;
  let uLen = Math.hypot(ux, uy, uz);
  if (uLen < 1e-5) {
    const ax = Math.abs(nx) < 0.8 ? 1 : 0;
    const ay = ax === 0 ? 1 : 0;
    const d = ax * nx + ay * ny;
    ux = ax - nx * d; uy = ay - ny * d; uz = -nz * d;
    uLen = Math.hypot(ux, uy, uz) || 1;
  }
  ux /= uLen; uy /= uLen; uz /= uLen;
  outX[0] = ux; outX[1] = uy; outX[2] = uz;
  // outY = normal x outX so outX x outY = normal
  outY[0] = ny * uz - nz * uy;
  outY[1] = nz * ux - nx * uz;
  outY[2] = nx * uy - ny * ux;
}

export function orthonormalizePair(outX: Vec3, outY: Vec3) {
  let xLen = Math.hypot(outX[0], outX[1], outX[2]);
  if (xLen < 1e-6 || !Number.isFinite(xLen)) {
    outX[0] = 1; outX[1] = 0; outX[2] = 0;
    xLen = 1;
  }
  outX[0] /= xLen; outX[1] /= xLen; outX[2] /= xLen;

  const proj = outX[0] * outY[0] + outX[1] * outY[1] + outX[2] * outY[2];
  outY[0] -= outX[0] * proj;
  outY[1] -= outX[1] * proj;
  outY[2] -= outX[2] * proj;

  let yLen = Math.hypot(outY[0], outY[1], outY[2]);
  if (yLen < 1e-6 || !Number.isFinite(yLen)) {
    const ax = Math.abs(outX[0]) < 0.8 ? 1 : 0;
    const ay = ax === 0 ? 1 : 0;
    const d = ax * outX[0] + ay * outX[1];
    outY[0] = ax - outX[0] * d;
    outY[1] = ay - outX[1] * d;
    outY[2] = -outX[2] * d;
    yLen = Math.hypot(outY[0], outY[1], outY[2]) || 1;
  }
  outY[0] /= yLen; outY[1] /= yLen; outY[2] /= yLen;
}

function applyArchetypeMotion(kind: MotionKind, pos: Vec3, time: number, mood: MoodState) {
  const speed = 1.0 + 0.55 * (0.5 + 0.5 * mood.energy);
  const t = time * speed;
  if (kind === 'pulse') {
    const bellPhase = Math.sin(t * 1.45);
    if (pos[1] > 0.05) {
      const k = 1 + 0.1 * bellPhase;
      pos[0] *= k;
      pos[2] *= k;
      pos[1] += 0.06 * Math.cos(t * 1.45);
    } else {
      const lag = -pos[1] * 1.5;
      const sway = 0.09 * Math.sin(t * 1.45 - lag);
      pos[0] += sway;
      pos[2] += 0.07 * Math.cos(t * 1.25 - lag);
    }
    return;
  }
  if (kind === 'flap') {
    const span = Math.abs(pos[2]);
    if (span > 0.14) {
      pos[1] += 0.22 * span * Math.sin(t * 2.4 - span * 1.35);
    }
    pos[1] += 0.04 * Math.sin(t * 2.4);
    return;
  }
  if (kind === 'undulate') {
    const wave = Math.sin(t * 1.9 + pos[0] * 2.6 + pos[1] * 1.8);
    pos[2] += 0.11 * wave;
    pos[1] += 0.05 * Math.cos(t * 1.9 + pos[0] * 2.2);
    return;
  }
  if (kind === 'spin') {
    const a = t * 0.35;
    const c = Math.cos(a);
    const s = Math.sin(a);
    const nx = pos[0] * c - pos[2] * s;
    const nz = pos[0] * s + pos[2] * c;
    pos[0] = nx;
    pos[2] = nz;
    return;
  }
  if (kind === 'sway') {
    const heightFactor = Math.max(0, pos[1] + 0.85) * 0.5;
    pos[0] += 0.09 * heightFactor * Math.sin(t * 1.15 + pos[1] * 1.2);
    pos[2] += 0.05 * heightFactor * Math.cos(t * 0.95 + pos[0] * 1.1);
    return;
  }
  const breath = 1 + 0.045 * Math.sin(t * 1.25);
  pos[0] *= breath;
  pos[1] *= breath;
  pos[2] *= breath;
}

export class BakedSurfaceSampler implements CustomSurfaceProvider {
  private targetPrimary = 0;
  private targetSecondary = 0;
  private targetSecondaryWeight = 0;

  private activePrimary = 0;
  private prevPrimary = 0;
  private transitionProgress = 1;
  private rimEnhance = true;
  private mood: MoodState = { energy: 0, organic: 0.2, expansion: 0, elevation: 0 };

  private scratchX1: Vec3 = [1, 0, 0];
  private scratchY1: Vec3 = [0, 1, 0];
  private scratchX2: Vec3 = [1, 0, 0];
  private scratchY2: Vec3 = [0, 1, 0];

  constructor(readonly library: BakedLibraryData) {}

  setRimEnhance(enabled: boolean) {
    this.rimEnhance = enabled;
  }

  useRimEnhance(): boolean {
    return this.rimEnhance;
  }

  setTargets(primaryIndex: number, secondaryIndex: number, secondaryWeight: number, mood: MoodState) {
    const maxIdx = this.library.catalog.shapeCount - 1;
    const p = clamp(Math.floor(primaryIndex), 0, maxIdx);
    const s = clamp(Math.floor(secondaryIndex), 0, maxIdx);
    if (p !== this.targetPrimary) {
      this.prevPrimary = this.activePrimary;
      this.targetPrimary = p;
      this.activePrimary = p;
      this.transitionProgress = 0;
    }
    this.targetSecondary = s;
    this.targetSecondaryWeight = clamp(secondaryWeight, 0, 0.45);
    this.mood = { ...mood };
  }

  beginFrame(_time: number, dt: number): void {
    if (this.transitionProgress < 1) {
      this.transitionProgress = Math.min(1, this.transitionProgress + Math.max(0.008, dt * 0.65));
    }
  }

  private sampleSingleShape(
    shapeIdx: number,
    id: number,
    time: number,
    seed: number,
    outPos: Vec3,
    outX: Vec3,
    outY: Vec3,
  ): number {
    const N = this.library.catalog.samplesPerShape;
    const surfaceCount = this.library.catalog.surfaceCount ?? Math.floor(N * 0.72);
    const featureCount = this.library.catalog.featureCount ?? (N - surfaceCount);

    const h1 = hashU32(id * 2654435761 + seed * 31);
    const h2 = hashU32(id * 1597334677 + seed * 17);
    const isFeature = (h1 % 100) < 28 && featureCount > 0;
    const sampleIdx = isFeature
      ? surfaceCount + (h2 % featureCount)
      : (h2 % surfaceCount);
    const base = (shapeIdx * N + sampleIdx) * 3;

    const px = this.library.positions[base];
    const py = this.library.positions[base + 1];
    const pz = this.library.positions[base + 2];

    const nx = this.library.normals[base];
    const ny = this.library.normals[base + 1];
    const nz = this.library.normals[base + 2];

    const tx = this.library.tangents[base];
    const ty = this.library.tangents[base + 1];
    const tz = this.library.tangents[base + 2];

    orthonormalizeFromNormal(nx, ny, nz, tx, ty, tz, outX, outY);

    // Feature-edge glyphs stay closer to the contour while gently flowing along the edge tangent
    const phase = (h2 / 4294967296) * TAU;
    const speed = 0.28 + 0.35 * (0.5 + 0.5 * this.mood.energy);
    const baseWobble = isFeature ? 0.016 : 0.044;
    const wobble = baseWobble * (0.7 + 0.6 * (0.5 + 0.5 * this.mood.organic));
    const du = wobble * Math.sin(time * speed + phase);
    const dv = (isFeature ? wobble * 0.35 : wobble) * Math.cos(time * speed * 0.87 + phase * 1.3);

    const radialScale = 1 + 0.11 * this.mood.expansion + 0.02 * Math.sin(time * (0.6 + 0.4 * this.mood.energy) + phase);
    const lift = 0.05 * this.mood.elevation;

    outPos[0] = (px + outX[0] * du + outY[0] * dv) * radialScale;
    outPos[1] = (py + outX[1] * du + outY[1] * dv) * radialScale + lift;
    outPos[2] = (pz + outX[2] * du + outY[2] * dv) * radialScale;

    const motionKind = this.library.catalog.shapes[shapeIdx]?.motionKind ?? 'breathe';
    applyArchetypeMotion(motionKind, outPos, time, this.mood);

    return isFeature ? 1 : 0;
  }

  sample(id: number, _index: number, time: number, seed: number, outPos: Vec3, outX: Vec3, outY: Vec3): number {
    const fw = this.sampleSingleShape(this.activePrimary, id, time, seed, outPos, outX, outY);

    // Blend with secondary candidate if ambiguous
    if (this.targetSecondaryWeight > 0.02 && this.targetSecondary !== this.activePrimary) {
      const p2: Vec3 = [0, 0, 0];
      this.sampleSingleShape(this.targetSecondary, id, time, seed, p2, this.scratchX1, this.scratchY1);
      const w = this.targetSecondaryWeight;
      const iw = 1 - w;
      outPos[0] = outPos[0] * iw + p2[0] * w;
      outPos[1] = outPos[1] * iw + p2[1] * w;
      outPos[2] = outPos[2] * iw + p2[2] * w;
      for (let k = 0; k < 3; k++) {
        outX[k] = outX[k] * iw + this.scratchX1[k] * w;
        outY[k] = outY[k] * iw + this.scratchY1[k] * w;
      }
    }

    // Smooth cross-fade from previous primary shape on transition
    if (this.transitionProgress < 0.999 && this.prevPrimary !== this.activePrimary) {
      const t = this.transitionProgress;
      const smoothT = t * t * (3 - 2 * t);
      const pPrev: Vec3 = [0, 0, 0];
      this.sampleSingleShape(this.prevPrimary, id, time, seed, pPrev, this.scratchX2, this.scratchY2);
      const inv = 1 - smoothT;
      outPos[0] = pPrev[0] * inv + outPos[0] * smoothT;
      outPos[1] = pPrev[1] * inv + outPos[1] * smoothT;
      outPos[2] = pPrev[2] * inv + outPos[2] * smoothT;
      for (let k = 0; k < 3; k++) {
        outX[k] = this.scratchX2[k] * inv + outX[k] * smoothT;
        outY[k] = this.scratchY2[k] * inv + outY[k] * smoothT;
      }
    }
    orthonormalizePair(outX, outY);
    return fw;
  }

  isClosed(): boolean {
    return false;
  }

  fitExtent(): number {
    return 0.24 + Math.max(0, this.mood.expansion) * 0.1;
  }
}
