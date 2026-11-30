import type { Vec3 } from '../model';
import type { CustomSurfaceProvider } from '../scene';
import type { MoodState } from './drift-engine';

export type SdfPrimitiveKind = 'sphere' | 'capsule' | 'torus' | 'ellipsoid';

export interface SdfPrimitive {
  kind: SdfPrimitiveKind;
  center: Vec3;
  extent: Vec3;
  radius: number;
}

export interface SdfRecipe {
  smoothness: number;
  primitives: SdfPrimitive[];
}

const TAU = Math.PI * 2;
const clamp = (v: number, lo: number, hi: number) => Math.max(lo, Math.min(hi, v));
const fract = (x: number) => x - Math.floor(x);

export function smin(a: number, b: number, k: number): number {
  if (k <= 1e-5) return Math.min(a, b);
  const h = clamp(0.5 + 0.5 * (b - a) / k, 0, 1);
  return b * (1 - h) + a * h - k * h * (1 - h);
}

function sdPrimitive(p: Vec3, prim: SdfPrimitive): number {
  const x = p[0] - prim.center[0];
  const y = p[1] - prim.center[1];
  const z = p[2] - prim.center[2];

  if (prim.kind === 'sphere') {
    return Math.hypot(x, y, z) - prim.radius;
  }

  if (prim.kind === 'ellipsoid') {
    const rx = Math.max(0.08, prim.extent[0]);
    const ry = Math.max(0.08, prim.extent[1]);
    const rz = Math.max(0.08, prim.extent[2]);
    const k0 = Math.hypot(x / rx, y / ry, z / rz);
    if (k0 < 1e-6) return -Math.min(rx, ry, rz);
    const k1 = Math.hypot(x / (rx * rx), y / (ry * ry), z / (rz * rz));
    return k0 * (k0 - 1.0) / Math.max(1e-6, k1);
  }

  if (prim.kind === 'torus') {
    const majorR = Math.max(0.15, prim.extent[0]);
    const tilt = prim.extent[1];
    const c = Math.cos(tilt);
    const s = Math.sin(tilt);
    const ry = y * c - z * s;
    const rz = y * s + z * c;
    const qx = Math.hypot(x, rz) - majorR;
    return Math.hypot(qx, ry) - prim.radius;
  }

  // capsule along extent vector from -extent to +extent
  const ax = prim.extent[0];
  const ay = prim.extent[1];
  const az = prim.extent[2];
  const px = x + ax;
  const py = y + ay;
  const pz = z + az;
  const bax = ax * 2;
  const bay = ay * 2;
  const baz = az * 2;
  const baDot = bax * bax + bay * bay + baz * baz;
  const h = baDot < 1e-6 ? 0 : clamp((px * bax + py * bay + pz * baz) / baDot, 0, 1);
  return Math.hypot(px - bax * h, py - bay * h, pz - baz * h) - prim.radius;
}

export function evaluateSdfRecipe(p: Vec3, recipe: SdfRecipe): number {
  const list = recipe.primitives;
  if (!list.length) return Math.hypot(p[0], p[1], p[2]) - 0.85;
  let d = sdPrimitive(p, list[0]);
  for (let i = 1; i < list.length; i++) {
    d = smin(d, sdPrimitive(p, list[i]), recipe.smoothness);
  }
  return d;
}

function projSlice(vec: ArrayLike<number> | null, start: number, stride: number): number {
  if (!vec || !vec.length) return 0;
  let sum = 0;
  let count = 0;
  for (let i = start; i < vec.length; i += stride) {
    sum += vec[i];
    count++;
  }
  return count ? Math.tanh((sum / Math.sqrt(count)) * 2.4) : 0;
}

export function synthesizeSdfRecipe(contextVec: ArrayLike<number> | null, mood: MoodState): SdfRecipe {
  const p0 = projSlice(contextVec, 0, 7);
  const p1 = projSlice(contextVec, 1, 7);
  const p2 = projSlice(contextVec, 2, 7);
  const p3 = projSlice(contextVec, 3, 7);

  const organic01 = 0.5 + 0.5 * clamp(mood.organic, -1, 1);
  const energy01 = 0.5 + 0.5 * clamp(mood.energy, -1, 1);
  const expand = clamp(mood.expansion, -1, 1);
  const elev = clamp(mood.elevation, -1, 1);

  const smoothness = 0.10 + 0.14 * organic01;
  const spread = 0.54 + 0.42 * (0.5 + 0.5 * expand);
  const lift = 0.22 * elev;
  const wingDrop = -0.22 * elev + 0.14 * p0;

  const primitives: SdfPrimitive[] = [
    // Leaner central core ellipsoid so appendages/negative space read clearly
    {
      kind: 'ellipsoid',
      center: [0, lift * 0.35, 0],
      extent: [
        0.28 + 0.12 * expand + 0.06 * Math.abs(p0),
        0.38 + 0.18 * elev + 0.08 * p1,
        0.26 + 0.1 * organic01,
      ],
      radius: 0.22,
    },
    // Upper crown / head lobe
    {
      kind: 'sphere',
      center: [0.14 * p1, 0.52 + 0.24 * elev, 0.12 * p2],
      extent: [0.24, 0.24, 0.24],
      radius: 0.22 + 0.06 * (1 - organic01 * 0.4),
    },
    // Left wing / tendril capsule
    {
      kind: 'capsule',
      center: [-spread * 0.92, wingDrop + 0.18, 0.14 * p2],
      extent: [0.42 + 0.2 * energy01, 0.18 + 0.2 * elev, 0.18 * p3],
      radius: 0.13 + 0.05 * organic01,
    },
    // Right symmetric wing / tendril capsule
    {
      kind: 'capsule',
      center: [spread * 0.92, wingDrop + 0.18, -0.14 * p2],
      extent: [-0.42 - 0.2 * energy01, 0.18 + 0.2 * elev, -0.18 * p3],
      radius: 0.13 + 0.05 * organic01,
    },
    // Orbiting / halo torus ring
    {
      kind: 'torus',
      center: [0, -0.05 + lift * 0.5, 0],
      extent: [0.68 + 0.26 * (0.5 + 0.5 * expand), 0.42 + 0.58 * p0, 0],
      radius: 0.075 + 0.045 * (1 - organic01),
    },
    // Lower tail / root capsule
    {
      kind: 'capsule',
      center: [0.18 * p3, -0.62 + lift * 0.3, 0.2 * p1],
      extent: [0.18 * p0, 0.38 + 0.16 * Math.abs(elev), 0.16 * p2],
      radius: 0.12 + 0.04 * organic01,
    },
    // Floating accent orb
    {
      kind: 'sphere',
      center: [0.48 * p2, 0.32 + 0.34 * elev, 0.48 * p0],
      extent: [0.18, 0.18, 0.18],
      radius: 0.14 + 0.06 * energy01,
    },
  ];

  return { smoothness, primitives };
}

function cloneRecipe(r: SdfRecipe): SdfRecipe {
  return {
    smoothness: r.smoothness,
    primitives: r.primitives.map((p) => ({
      kind: p.kind,
      center: [...p.center] as Vec3,
      extent: [...p.extent] as Vec3,
      radius: p.radius,
    })),
  };
}

export class SdfSurfaceSampler implements CustomSurfaceProvider {
  private current: SdfRecipe;
  private target: SdfRecipe;
  private mood: MoodState = { energy: 0, organic: 0.2, expansion: 0, elevation: 0 };
  private particles = new Map<number, { pos: Vec3; lastFrame: number }>();
  private frameCounter = 0;
  private stepDt = 0;
  private rimEnhance = true;
  private gradScratch: Vec3 = [0, 1, 0];

  constructor(initialMood: MoodState = { energy: 0, organic: 0.2, expansion: 0, elevation: 0 }) {
    this.mood = { ...initialMood };
    this.target = synthesizeSdfRecipe(null, this.mood);
    this.current = cloneRecipe(this.target);
  }

  setRimEnhance(enabled: boolean) {
    this.rimEnhance = enabled;
  }

  useRimEnhance(): boolean {
    return this.rimEnhance;
  }

  updateTarget(contextVec: ArrayLike<number> | null, mood: MoodState) {
    this.mood = { ...mood };
    this.target = synthesizeSdfRecipe(contextVec, this.mood);
  }

  resetParticles() {
    this.particles.clear();
  }

  beginFrame(_time: number, dt: number): void {
    this.frameCounter++;
    this.stepDt = dt > 0 ? Math.min(0.05, dt) : 0;

    if (this.stepDt > 0) {
      const alpha = 1 - Math.exp(-this.stepDt * 2.2);
      this.current.smoothness += (this.target.smoothness - this.current.smoothness) * alpha;
      for (let i = 0; i < this.current.primitives.length && i < this.target.primitives.length; i++) {
        const c = this.current.primitives[i];
        const t = this.target.primitives[i];
        c.kind = t.kind;
        c.radius += (t.radius - c.radius) * alpha;
        for (let k = 0; k < 3; k++) {
          c.center[k] += (t.center[k] - c.center[k]) * alpha;
          c.extent[k] += (t.extent[k] - c.extent[k]) * alpha;
        }
      }
    }
  }

  private evalGradient(p: Vec3, outGrad: Vec3): number {
    const eps = 1e-3;
    const d0 = evaluateSdfRecipe(p, this.current);
    const gx = evaluateSdfRecipe([p[0] + eps, p[1], p[2]], this.current) - evaluateSdfRecipe([p[0] - eps, p[1], p[2]], this.current);
    const gy = evaluateSdfRecipe([p[0], p[1] + eps, p[2]], this.current) - evaluateSdfRecipe([p[0], p[1] - eps, p[2]], this.current);
    const gz = evaluateSdfRecipe([p[0], p[1], p[2] + eps], this.current) - evaluateSdfRecipe([p[0], p[1], p[2] - eps], this.current);
    const len = Math.hypot(gx, gy, gz);
    if (len < 1e-6 || !Number.isFinite(len)) {
      outGrad[0] = 0; outGrad[1] = 1; outGrad[2] = 0;
    } else {
      outGrad[0] = gx / len; outGrad[1] = gy / len; outGrad[2] = gz / len;
    }
    return Number.isFinite(d0) ? d0 : 0;
  }

  private projectToSurface(p: Vec3) {
    for (let iter = 0; iter < 3; iter++) {
      const d = this.evalGradient(p, this.gradScratch);
      const step = clamp(d, -0.35, 0.35);
      p[0] -= step * this.gradScratch[0];
      p[1] -= step * this.gradScratch[1];
      p[2] -= step * this.gradScratch[2];
    }
    const r = Math.hypot(p[0], p[1], p[2]);
    if (!Number.isFinite(r) || r < 1e-5) {
      p[0] = 0.85; p[1] = 0; p[2] = 0;
    } else if (r > 2.2) {
      const s = 2.2 / r;
      p[0] *= s; p[1] *= s; p[2] *= s;
    }
  }

  private getOrInitParticle(id: number, seed: number): { pos: Vec3; lastFrame: number } {
    let entry = this.particles.get(id);
    if (!entry) {
      const a = fract((id + seed * 0.13) * 0.618033988749895) * TAU;
      const b = fract((id + seed * 0.27) * 0.754877666246693);
      const y = 2 * b - 1;
      const rad = Math.sqrt(Math.max(0, 1 - y * y));
      const pos: Vec3 = [rad * Math.cos(a), y, rad * Math.sin(a)];
      this.projectToSurface(pos);
      entry = { pos, lastFrame: this.frameCounter - 1 };
      this.particles.set(id, entry);
    }
    return entry;
  }

  sample(id: number, _index: number, time: number, seed: number, outPos: Vec3, outX: Vec3, outY: Vec3): number {
    const entry = this.getOrInitParticle(id, seed);
    const p = entry.pos;

    if (this.stepDt > 0 && entry.lastFrame !== this.frameCounter) {
      entry.lastFrame = this.frameCounter;
      this.evalGradient(p, this.gradScratch);
      const nx = this.gradScratch[0], ny = this.gradScratch[1], nz = this.gradScratch[2];

      // Divergence-free-inspired swirl axis field
      const sx = 0.35 * Math.sin(p[1] * 2.3 + time * 0.31);
      const sy = 1.0 + 0.25 * Math.cos(p[0] * 1.9 - time * 0.23);
      const sz = 0.35 * Math.cos(p[2] * 2.1 + time * 0.27);

      // Tangent flow = normalize(n x swirl)
      let vx = ny * sz - nz * sy;
      let vy = nz * sx - nx * sz;
      let vz = nx * sy - ny * sx;
      const vLen = Math.hypot(vx, vy, vz);
      if (vLen > 1e-5) {
        const speed = (0.24 + 0.34 * (0.5 + 0.5 * this.mood.energy)) * this.stepDt;
        vx = (vx / vLen) * speed;
        vy = (vy / vLen) * speed;
        vz = (vz / vLen) * speed;
        p[0] += vx;
        p[1] += vy;
        p[2] += vz;
      }
      this.projectToSurface(p);
    }

    this.evalGradient(p, this.gradScratch);
    const nx = this.gradScratch[0], ny = this.gradScratch[1], nz = this.gradScratch[2];
    const ax = Math.abs(nx) < 0.8 ? 1 : 0;
    const ay = ax === 0 ? 1 : 0;
    const dotAN = ax * nx + ay * ny;
    let ux = ax - nx * dotAN;
    let uy = ay - ny * dotAN;
    let uz = -nz * dotAN;
    const uLen = Math.hypot(ux, uy, uz) || 1;
    ux /= uLen; uy /= uLen; uz /= uLen;

    outPos[0] = p[0];
    outPos[1] = p[1];
    outPos[2] = p[2];
    outX[0] = ux; outX[1] = uy; outX[2] = uz;
    outY[0] = ny * uz - nz * uy;
    outY[1] = nz * ux - nx * uz;
    outY[2] = nx * uy - ny * ux;
    return clamp((Math.hypot(p[0], p[1], p[2]) - 0.52) / 0.58, 0, 1);
  }

  isClosed(): boolean {
    return false;
  }

  fitExtent(): number {
    return 0.24 + Math.max(0, this.mood.expansion) * 0.1;
  }
}
