import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { AMBIENT_CATALOG, MOOD_AXIS_ANCHORS } from './ambient-catalog-data.mjs';
import { createStaticEncoder } from '../src/task-student-v1/static-runtime/encoder.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const OUT_DIR = path.join(ROOT, 'public', 'ambient-lab');
const ASSETS_DIR = path.resolve(ROOT, '../../experiments/bonsai-task-student-v1/static-candidate/assets');

const SAMPLES_PER_SHAPE = 512;
const SURFACE_COUNT = 368;
const FEATURE_COUNT = 144;
const OVERSAMPLE_COUNT = 2048;
const BYTES_PER_SAMPLE = 12; // 3 * Int16 (pos) + 3 * Int8 (normal) + 3 * Int8 (tangent)
const POS_BOUND = 1.5;
const TAU = Math.PI * 2;

const clamp = (v, lo, hi) => Math.max(lo, Math.min(hi, v));
const fract = (x) => x - Math.floor(x);

function sub3(a, b) {
  return [a[0] - b[0], a[1] - b[1], a[2] - b[2]];
}
function add3(a, b) {
  return [a[0] + b[0], a[1] + b[1], a[2] + b[2]];
}
function scale3(a, s) {
  return [a[0] * s, a[1] * s, a[2] * s];
}
function dot3(a, b) {
  return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
function cross3(a, b) {
  return [
    a[1] * b[2] - a[2] * b[1],
    a[2] * b[0] - a[0] * b[2],
    a[0] * b[1] - a[1] * b[0],
  ];
}
function len3(a) {
  return Math.hypot(a[0], a[1], a[2]);
}
function norm3(a, fallback = [1, 0, 0]) {
  const l = len3(a);
  if (l < 1e-8 || !Number.isFinite(l)) return [...fallback];
  return [a[0] / l, a[1] / l, a[2] / l];
}

function buildFrameFromPartials(du, dv) {
  const t = norm3(du, [1, 0, 0]);
  const proj = dot3(dv, t);
  let bRaw = sub3(dv, scale3(t, proj));
  if (len3(bRaw) < 1e-6) {
    const ax = Math.abs(t[0]) < 0.8 ? [1, 0, 0] : [0, 1, 0];
    bRaw = sub3(ax, scale3(t, dot3(ax, t)));
  }
  const b = norm3(bRaw, [0, 1, 0]);
  const n = norm3(cross3(t, b), [0, 0, 1]);
  return { tangent: t, normal: n };
}

function sampleFromSurfaceFn(fn, u, v) {
  const eps = 1e-3;
  const p = fn(u, v);
  const pu1 = fn(u + eps, v);
  const pu0 = fn(u - eps, v);
  const pv1 = fn(u, clamp(v + eps, 0.001, 0.999));
  const pv0 = fn(u, clamp(v - eps, 0.001, 0.999));
  const du = sub3(pu1, pu0);
  const dv = sub3(pv1, pv0);
  const { tangent, normal } = buildFrameFromPartials(du, dv);
  return { pos: p, normal, tangent };
}

function latheRadius(profile, v, p) {
  const s = clamp(v, 0.002, 0.998);
  const sinV = Math.sin(s * Math.PI);
  switch (profile) {
    case 'sphere':
    case 'pebble':
      return sinV * (profile === 'pebble' ? 1 - 0.12 * Math.cos(s * Math.PI) : 1);
    case 'egg':
      return sinV * (0.78 + 0.34 * (1 - s));
    case 'owl':
      return sinV * (0.85 + 0.18 * Math.sin(s * Math.PI * 2.2)) * (s > 0.72 ? 0.82 : 1.0);
    case 'vase':
      return 0.28 + 0.52 * Math.sin(s * Math.PI * 0.85) + 0.18 * Math.sin(s * Math.PI * 2.4);
    case 'amphora':
      return 0.18 + 0.65 * Math.pow(Math.sin(s * Math.PI * 0.9), 0.75) * (0.5 + 0.5 * s);
    case 'bottle':
      return s < 0.62 ? 0.75 * Math.sin(clamp(s / 0.65, 0.05, 1) * Math.PI * 0.7) : 0.24 + 0.05 * Math.sin((s - 0.62) * 14);
    case 'hourglass':
      return 0.14 + 0.78 * Math.pow(Math.abs(2 * s - 1), 1.35);
    case 'bowl':
      return s < 0.15 ? 0.35 + s * 2 : 0.35 + 0.68 * Math.pow(s, 0.62);
    case 'cup':
      return 0.52 + 0.32 * s;
    case 'saucer':
      return 0.25 + 0.78 * Math.pow(s, 0.45);
    case 'pot':
      return 0.35 + 0.65 * Math.sin(s * Math.PI * 0.88);
    case 'bell':
      return 0.22 + 0.72 * Math.pow(1 - s, 1.55) + 0.1 * Math.sin(s * Math.PI);
    case 'trumpet':
      return 0.14 + 0.85 * Math.pow(s, 1.85);
    case 'trumpetHorn':
      return 0.12 + 0.85 * Math.pow(s, 4.2);
    case 'hornTop':
      return s < 0.45 ? 0.58 * (1 - 0.5 * s) : 0.18 + 0.8 * Math.pow((s - 0.45) / 0.55, 1.6);
    case 'mushroom':
      return s < 0.52 ? 0.22 + 0.05 * Math.sin(s * 6) : 0.96 * Math.sin(((s - 0.52) / 0.48) * Math.PI * 0.85);
    case 'umbrella':
      return s < 0.5 ? 0.06 : 0.98 * Math.pow(Math.sin(((s - 0.5) / 0.5) * Math.PI * 0.55), 0.7);
    case 'balloon':
      return s < 0.22 ? 0.24 : 0.2 + 0.78 * Math.pow(Math.sin(((s - 0.2) / 0.8) * Math.PI), 0.8);
    case 'lantern':
      return sinV * (0.88 + 0.08 * Math.sin(s * Math.PI * (p.ribs || 10) * 2));
    case 'oilLantern':
      return s < 0.2 || s > 0.82 ? 0.45 : 0.35 + 0.55 * Math.sin(((s - 0.2) / 0.62) * Math.PI);
    case 'candlestick':
      return 0.18 + 0.55 * Math.exp(-s * 5) + 0.25 * Math.exp(-Math.pow((s - 0.88) * 10, 2));
    case 'bamboo':
      return 0.68 + 0.12 * Math.pow(Math.abs(Math.sin(s * Math.PI * 5)), 8);
    case 'cactus':
      return 0.62 * Math.pow(sinV, 0.35);
    case 'acorn':
      return s > 0.62 ? 0.88 * Math.sin(((1 - s) / 0.38) * Math.PI * 0.65) : 0.72 * Math.pow(Math.sin((s / 0.65) * Math.PI * 0.65), 0.75);
    case 'coneFruit':
      return 0.9 * Math.sin(s * Math.PI) * (1 - 0.35 * s);
    case 'teardrop':
      return Math.pow(1 - s, 0.65) * Math.sin(s * Math.PI);
    case 'flame':
      return Math.pow(1 - s, 0.85) * Math.sin(s * Math.PI) * (0.9 + 0.2 * Math.sin(s * 9));
    case 'apple':
      return Math.pow(sinV, 0.65) * (0.85 + 0.22 * s);
    case 'pear':
      return sinV * (0.98 - 0.42 * s + 0.18 * Math.sin(s * Math.PI * 2.5));
    case 'berry':
      return 0.92 * Math.pow(s, 0.65) * Math.sin(s * Math.PI * 0.85);
    case 'lemon':
      return Math.pow(sinV, 1.35);
    case 'macaron':
      return Math.pow(sinV, 0.45) * (1 - 0.14 * Math.exp(-Math.pow((s - 0.5) * 12, 2)));
    case 'candy':
      return 0.25 + 0.7 * Math.exp(-Math.pow((s - 0.5) * 4.5, 2)) + 0.3 * Math.pow(Math.abs(2 * s - 1), 3);
    case 'barrel':
      return 0.72 + 0.24 * sinV;
    case 'disc':
    case 'cymbal':
      return 0.1 + 0.9 * s;
    case 'volcano':
      return 0.22 + 0.78 * (1 - s);
    case 'crater':
      return 0.32 + 0.68 * Math.sqrt(s);
    case 'dome':
      return Math.cos(s * Math.PI * 0.48);
    case 'observatory':
      return s < 0.45 ? 0.82 : 0.82 * Math.cos(((s - 0.45) / 0.55) * Math.PI * 0.48);
    case 'cylinderRim':
      return 0.78 + 0.12 * Math.sin(s * Math.PI * 3);
    case 'spool':
      return 0.42 + 0.55 * Math.pow(Math.abs(2 * s - 1), 4);
    case 'crystal':
      return s < 0.72 ? 0.75 : 0.75 * (1 - (s - 0.72) / 0.28);
    case 'diamond':
      return s < 0.62 ? s / 0.62 : 0.95 * (1 - (s - 0.62) / 0.45);
    case 'telescope':
      return 0.28 + 0.3 * s + 0.12 * Math.sin(s * Math.PI * 4);
    case 'pen':
    case 'brush':
      return s < 0.22 ? (s / 0.22) * 0.65 : 0.65 * (1 - 0.35 * ((s - 0.22) / 0.78));
    case 'inkBottle':
      return s < 0.68 ? 0.82 * Math.pow(Math.sin((s / 0.7) * Math.PI * 0.8), 0.35) : 0.36;
    case 'geyser':
      return 0.18 + 0.65 * Math.exp(-s * 4.5) + 0.32 * Math.pow(s, 3);
    case 'chess':
    case 'pawn':
      return 0.2 + 0.65 * Math.exp(-s * 4) + 0.32 * Math.exp(-Math.pow((s - 0.82) * 8, 2));
    case 'heart':
      return sinV * (0.75 + 0.35 * s);
    case 'cocoon':
      return Math.pow(sinV, 0.72);
    case 'plumb':
      return Math.pow(s, 0.9) * Math.sin(s * Math.PI * 0.9);
    default:
      return sinV;
  }
}

function evalLathe(p, u, v) {
  const theta = u * TAU;
  const h = p.height || 1.5;
  const radScale = p.radius || 0.75;
  const y = (v - 0.5) * h;
  let r = latheRadius(p.profile || 'sphere', v, p) * radScale;
  if (p.fluteN) {
    r *= 1 + (p.fluteAmp || 0.05) * Math.cos(p.fluteN * theta + (p.twist || 0) * v);
  }
  if (p.profile === 'cymbal') {
    const domeY = 0.18 * Math.exp(-v * 4) + 0.06 * Math.sin(v * Math.PI);
    return [r * Math.cos(theta), domeY - 0.08, r * Math.sin(theta)];
  }
  if (p.profile === 'heart') {
    const x = r * Math.cos(theta) * 1.1;
    const z = r * Math.sin(theta) * 0.65;
    const dip = -0.25 * Math.exp(-Math.pow(v - 0.92, 2) * 50) * Math.abs(Math.cos(theta));
    return [x, y + dip, z];
  }
  return [r * Math.cos(theta), y, r * Math.sin(theta)];
}

function evalSpineCenter(p, s) {
  const t = clamp(s, 0, 1);
  const len = p.len || 1.8;
  switch (p.mode) {
    case 'seahorse': {
      const a = t * TAU * (p.turns || 1.2);
      const r = 0.55 * (1 - 0.55 * t);
      return [r * Math.cos(a) * 0.65, (0.5 - t) * 1.45 + 0.25 * Math.sin(a), r * Math.sin(a) * 0.65];
    }
    case 'wave': {
      const x = (t - 0.5) * len;
      const ph = t * TAU * (p.cycles || 2.0);
      return [x, (p.amp || 0.4) * Math.sin(ph), (p.amp || 0.4) * 0.5 * Math.cos(ph * 0.7)];
    }
    case 'sCurve': {
      const y = (t - 0.5) * len;
      return [(p.amp || 0.4) * Math.sin(t * Math.PI * 2), y, 0.12 * Math.cos(t * Math.PI)];
    }
    case 'helix': {
      const a = t * TAU * (p.turns || 2.2);
      const amp = p.amp || 0.6;
      return [amp * Math.cos(a), (t - 0.5) * len, amp * Math.sin(a)];
    }
    case 'crescent': {
      const a = (t - 0.5) * Math.PI * 1.45;
      const R = (p.arch || 0.9);
      return [R * Math.sin(a), R * (0.4 - Math.cos(a)), 0];
    }
    case 'comet': {
      const x = (t - 0.5) * len;
      return [x, (p.amp || 0.15) * Math.sin(t * Math.PI * 1.5), 0.1 * Math.sin(t * 5)];
    }
    case 'zigzag': {
      const y = (0.5 - t) * len;
      const seg = Math.floor(t * 5);
      const local = t * 5 - seg;
      const dir = seg % 2 === 0 ? 1 : -1;
      const amp = p.amp || 0.45;
      return [(local - 0.5) * dir * amp, y, 0.15 * Math.sin(t * 7)];
    }
    case 'funnel': {
      const a = t * TAU * (p.turns || 3.5);
      const r = (p.invert ? 1 - t : t) * 0.85 + 0.12;
      return [r * Math.cos(a), (t - 0.5) * len, r * Math.sin(a)];
    }
    case 'curlWave': {
      const a = t * Math.PI * 1.65;
      const r = 0.85 * (1 - 0.45 * t);
      return [r * Math.cos(a) - 0.1, r * Math.sin(a) - 0.15, (t - 0.5) * 0.5];
    }
    case 'sprout': {
      const y = (t - 0.5) * len;
      return [0.28 * Math.sin(t * Math.PI * 1.2), y, 0.12 * Math.sin(t * 4)];
    }
    default:
      return [(t - 0.5) * len, 0, 0];
  }
}

function evalSpineTube(p, u, v) {
  const eps = 1e-3;
  const c = evalSpineCenter(p, v);
  const c1 = evalSpineCenter(p, clamp(v + eps, 0, 1));
  const c0 = evalSpineCenter(p, clamp(v - eps, 0, 1));
  const tan = norm3(sub3(c1, c0), [0, 1, 0]);
  const ref = Math.abs(tan[1]) < 0.85 ? [0, 1, 0] : [1, 0, 0];
  const n1 = norm3(cross3(tan, ref), [1, 0, 0]);
  const n2 = norm3(cross3(tan, n1), [0, 0, 1]);
  let rad = p.radius || 0.16;
  if (p.mode === 'crescent' || p.mode === 'comet' || p.mode === 'curlWave') {
    rad *= Math.sin(clamp(v, 0.02, 0.98) * Math.PI) * 1.15;
  } else if (p.mode === 'funnel') {
    rad *= 0.65 + 0.55 * v;
  } else {
    rad *= 0.35 + 0.75 * Math.sin(clamp(v, 0.02, 0.98) * Math.PI);
  }
  const a = u * TAU;
  return add3(c, add3(scale3(n1, rad * Math.cos(a)), scale3(n2, rad * Math.sin(a))));
}

function evalTorsoBody(bodyLen, bodyR, flat, u, v) {
  const th = u * TAU;
  const phi = v * Math.PI;
  const x = Math.cos(phi) * bodyLen * 0.55;
  const r = Math.sin(phi) * bodyR * (0.75 + 0.35 * Math.cos(phi * 0.5));
  return [x, r * Math.cos(th) * (1 - (flat || 0) * 0.45), r * Math.sin(th)];
}

function evalWingedCreature(p, u, v) {
  const bodyLen = p.bodyLen || 1.0;
  const bodyR = (p.bodyR || 0.25) * 0.85;
  const wingSpan = (p.wingSpan || 1.2) * 1.15;
  const wingSweep = p.wingSweep || 0.3;
  const tailW = (p.tailW || 0.4) * 1.1;
  const arch = p.arch || 0.1;
  // Partition v across body (0..0.38), left/right wings (0.38..0.84), tail (0.84..1.0)
  if (v < 0.38) {
    const vv = v / 0.38;
    const pt = evalTorsoBody(bodyLen, bodyR, p.flat, u, vv);
    pt[1] += arch * Math.sin(vv * Math.PI);
    return pt;
  }
  if (v < 0.84) {
    const side = v < 0.61 ? 1 : -1;
    const s = (v < 0.61 ? v - 0.38 : v - 0.61) / 0.23;
    const chord = (u - 0.5) * bodyLen * 0.32 * (1 - 0.72 * s);
    const z = side * (bodyR * 0.35 + s * wingSpan * 0.62);
    const x = chord - s * wingSweep * bodyLen * 0.52 + 0.08 * bodyLen;
    const y = arch * Math.sin(s * Math.PI) * 1.2 + 0.05 * Math.sin(u * Math.PI);
    return [x, y, z];
  }
  const s = (v - 0.84) / 0.16;
  const z = (u - 0.5) * tailW * (0.2 + 0.95 * s);
  const x = -bodyLen * 0.52 - s * bodyLen * 0.34;
  const y = 0.04 * Math.sin(u * TAU);
  return [x, y, z];
}

function evalMedusa(p, u, v) {
  const bellR = p.bellR || 0.8;
  const bellH = p.bellH || 0.55;
  const tentN = p.tentN || 8;
  const tentL = (p.tentL || 1.2) * 1.18;
  const flare = p.flare || 0.15;
  if (v < 0.44) {
    const s = v / 0.44;
    const theta = u * TAU;
    const rimFlare = s > 0.78 ? 1 + 0.14 * Math.sin(((s - 0.78) / 0.22) * Math.PI) : 1;
    const r = Math.sin(s * Math.PI * 0.58) * bellR * rimFlare * (1 + 0.1 * Math.cos(theta * 6));
    const y = Math.cos(s * Math.PI * 0.58) * bellH + 0.42;
    return [r * Math.cos(theta), y, r * Math.sin(theta)];
  }
  const tIdx = Math.floor(u * tentN);
  const localU = fract(u * tentN);
  const s = (v - 0.44) / 0.56;
  const baseA = (tIdx / tentN) * TAU;
  const radRing = bellR * (0.42 + 0.42 * ((tIdx % 2) * 0.5 + 0.5)) * (1 + flare * s);
  const sway = (p.wave || 0.18) * Math.sin(s * Math.PI * 2.4 + tIdx * 1.3);
  const cx = (radRing + sway) * Math.cos(baseA);
  const cz = (radRing + sway) * Math.sin(baseA);
  const cy = 0.36 - s * tentL;
  const tr = 0.036 * (1 - 0.6 * s);
  return [cx + tr * Math.cos(localU * TAU), cy, cz + tr * Math.sin(localU * TAU)];
}

function evalRosette(p, u, v) {
  const layers = p.layers || 2;
  const petals = p.petals || 8;
  const radius = (p.radius || 1.1) * 1.08;
  const tilt = p.tilt || 0.3;
  const cupped = p.cupped || 0.25;
  const layer = Math.min(layers - 1, Math.floor(v * layers));
  const s = fract(v * layers);
  const petalIdx = Math.floor(u * petals);
  const localU = fract(u * petals);
  const a = ((petalIdx + layer * 0.5) / petals) * TAU;
  const width = Math.sin(s * Math.PI) * (p.butterfly ? 0.52 : 0.34) * (radius / Math.max(3, petals * 0.42));
  const r = (0.18 + 0.82 * s) * radius * (1 - layer * 0.18);
  const offset = (localU - 0.5) * width;
  const px = r * Math.cos(a) - offset * Math.sin(a);
  const pz = r * Math.sin(a) + offset * Math.cos(a);
  const py = cupped * Math.pow(s, 1.45) * 0.72 - (1 - tilt) * 0.1 + layer * 0.16 + 0.04 * Math.sin(localU * Math.PI);
  return [px, py, pz];
}

function evalTreeCrown(p, u, v) {
  const branches = p.branches || 5;
  const spread = (p.spread || 1.0) * 1.12;
  const canopy = (p.canopy || 0.42) * 0.86;
  const trunkR = (p.trunkR || 0.16) * 0.82;
  const twist = p.twist || 0.3;
  if (v < 0.28) {
    const s = v / 0.28;
    const th = u * TAU;
    const r = trunkR * (1 - 0.58 * s);
    return [r * Math.cos(th) + twist * 0.22 * Math.sin(s * 3), (s - 0.5) * 1.6 - 0.18, r * Math.sin(th)];
  }
  const bIdx = Math.min(branches - 1, Math.floor(((v - 0.28) / 0.72) * branches));
  const localV = fract(((v - 0.28) / 0.72) * branches);
  const ba = (bIdx / branches) * TAU + twist;
  const cx = spread * 0.62 * Math.cos(ba);
  const cz = spread * 0.62 * Math.sin(ba);
  const cy = 0.34 + 0.28 * Math.sin(bIdx * 1.7);
  const phi = localV * Math.PI;
  const th = u * TAU;
  return [
    cx + canopy * Math.sin(phi) * Math.cos(th),
    cy + canopy * 0.72 * Math.cos(phi),
    cz + canopy * Math.sin(phi) * Math.sin(th),
  ];
}

function evalTorusKnot(p, u, v) {
  const P = p.p || 2;
  const Q = p.q || 3;
  const R = p.R || 0.85;
  const r = (p.r || 0.2) * 0.82;
  const skew = p.skew || 0.0;
  const t = u * TAU;
  const tubeA = v * TAU;
  const rr = R + 0.32 * R * Math.cos(Q * t);
  const x = rr * Math.cos(P * t);
  const z = rr * Math.sin(P * t);
  const y = 0.35 * R * Math.sin(Q * t) + skew * 0.25 * Math.sin(2 * t);
  const c = [x, y, z];
  const eps = 1e-3;
  const t1 = t + eps;
  const rr1 = R + 0.32 * R * Math.cos(Q * t1);
  const c1 = [rr1 * Math.cos(P * t1), 0.35 * R * Math.sin(Q * t1) + skew * 0.25 * Math.sin(2 * t1), rr1 * Math.sin(P * t1)];
  const tan = norm3(sub3(c1, c), [1, 0, 0]);
  const n1 = norm3(cross3(tan, [0, 1, 0]), [1, 0, 0]);
  const n2 = norm3(cross3(tan, n1), [0, 0, 1]);
  return add3(c, add3(scale3(n1, r * Math.cos(tubeA)), scale3(n2, r * Math.sin(tubeA))));
}

function spow(x, e) {
  return Math.sign(x) * Math.pow(Math.abs(x), e);
}

function evalSuperquadric(p, u, v) {
  const th = u * TAU;
  const phi = (v - 0.5) * Math.PI;
  const e1 = p.e1 ?? 0.35;
  const e2 = p.e2 ?? 0.35;
  let x = (p.sx || 0.9) * spow(Math.cos(phi), e1) * spow(Math.cos(th), e2);
  let y = (p.sy || 0.9) * spow(Math.sin(phi), e1);
  let z = (p.sz || 0.9) * spow(Math.cos(phi), e1) * spow(Math.sin(th), e2);
  if (p.taper) {
    const k = 1 - p.taper * (v - 0.1);
    x *= Math.max(0.08, k);
    z *= Math.max(0.08, k);
  }
  if (p.fluteN) {
    const f = 1 + (p.fluteAmp || 0.08) * Math.cos(p.fluteN * th);
    x *= f;
    z *= f;
  }
  if (p.twist) {
    const a = p.twist * y;
    const nx = x * Math.cos(a) - z * Math.sin(a);
    const nz = x * Math.sin(a) + z * Math.cos(a);
    x = nx;
    z = nz;
  }
  return [x, y, z];
}

function evalShellSpiral(p, u, v) {
  const turns = p.turns || 2.8;
  const t = clamp(v, 0.02, 1);
  const a = t * TAU * turns;
  const growth = Math.pow(t, 1.35);
  const majorR = 0.12 + 0.85 * growth;
  const tubeR = (p.tubeR || 0.28) * (0.18 + 0.85 * growth);
  const flat = p.flat ?? 0.85;
  const rib = p.rib ? 1 + p.rib * Math.sin(t * turns * 36) : 1;
  const ta = u * TAU;
  const radial = majorR + tubeR * rib * Math.cos(ta);
  const y = (1 - flat) * (t - 0.5) * 1.45 + tubeR * rib * Math.sin(ta);
  return [radial * Math.cos(a), y, radial * Math.sin(a)];
}

function evalRingedPlanet(p, u, v) {
  const coreR = p.coreR || 0.5;
  const rings = p.rings || 2;
  const ringR = p.ringR || 1.15;
  const tilt = p.tilt || 0.4;
  if (v < 0.45) {
    const s = v / 0.45;
    const phi = s * Math.PI;
    const th = u * TAU;
    return [
      coreR * Math.sin(phi) * Math.cos(th),
      coreR * Math.cos(phi) * (1 - (p.flatCore || 0)),
      coreR * Math.sin(phi) * Math.sin(th),
    ];
  }
  const rIdx = Math.min(rings - 1, Math.floor(((v - 0.45) / 0.55) * rings));
  const localV = fract(((v - 0.45) / 0.55) * rings);
  const R = ringR * (0.68 + 0.32 * ((rIdx + 1) / rings));
  const r = 0.055;
  const th = u * TAU;
  const ta = localV * TAU;
  const x = (R + r * Math.cos(ta)) * Math.cos(th);
  const y0 = r * Math.sin(ta);
  const z0 = (R + r * Math.cos(ta)) * Math.sin(th);
  const a = tilt + rIdx * 0.42;
  return [x, y0 * Math.cos(a) - z0 * Math.sin(a), y0 * Math.sin(a) + z0 * Math.cos(a)];
}

function evalBoxSample(cx, cy, cz, sx, sy, sz, u, v) {
  const th = u * TAU;
  const phi = (v - 0.5) * Math.PI;
  return [
    cx + sx * spow(Math.cos(phi), 0.2) * spow(Math.cos(th), 0.2),
    cy + sy * spow(Math.sin(phi), 0.2),
    cz + sz * spow(Math.cos(phi), 0.2) * spow(Math.sin(th), 0.2),
  ];
}

function evalArchGate(p, u, v) {
  const w = p.width || 1.3;
  const h = p.height || 1.5;
  if (p.mode === 'rainbow' || p.mode === 'bridge') {
    const a = (v - 0.5) * Math.PI;
    const tube = u * TAU;
    const r = 0.14;
    const rx = (w * 0.5) * Math.sin(a);
    const ry = h * Math.cos(a) - h * 0.45;
    return [rx, ry + r * Math.cos(tube), r * Math.sin(tube) * 2.2];
  }
  if (p.mode === 'anchor') {
    if (v < 0.55) {
      const s = v / 0.55;
      return evalBoxSample(0, (s - 0.5) * h, 0, 0.09, h * 0.5, 0.09, u, 0.5);
    }
    const s = (v - 0.55) / 0.45;
    const a = (s - 0.5) * Math.PI * 1.1;
    return [w * 0.5 * Math.sin(a), -h * 0.42 * Math.cos(a), 0.08 * Math.sin(u * TAU)];
  }
  if (v < 0.35) {
    const s = v / 0.35;
    return evalBoxSample(-w * 0.38, (s - 0.5) * h, 0, 0.11, h * 0.48, 0.11, u, s);
  }
  if (v < 0.7) {
    const s = (v - 0.35) / 0.35;
    return evalBoxSample(w * 0.38, (s - 0.5) * h, 0, 0.11, h * 0.48, 0.11, u, s);
  }
  const s = (v - 0.7) / 0.3;
  return evalBoxSample(0, h * 0.42, 0, w * 0.58, 0.12, 0.14, u, s);
}

function evalPagodaTower(p, u, v) {
  const tiers = p.tiers || 4;
  const baseR = p.baseR || 0.95;
  const height = p.height || 1.9;
  const taper = p.taper || 0.55;
  const tier = Math.min(tiers - 1, Math.floor(v * tiers));
  const localV = fract(v * tiers);
  const f = tier / Math.max(1, tiers - 1);
  const tierR = baseR * (1 - f * (1 - taper));
  const tierY = -height * 0.5 + ((tier + localV) / tiers) * height;
  const flare = localV > 0.7 ? 1.35 : 0.72;
  const r = tierR * flare * (p.fluteN ? 1 + 0.08 * Math.cos(u * TAU * p.fluteN) : 1);
  const th = u * TAU;
  return [r * Math.cos(th), tierY, r * Math.sin(th)];
}

function evalQuadruped(p, u, v) {
  const bw = p.bodyW || 0.45;
  const bl = p.bodyL || 1.0;
  const legLen = p.legLen || 0.65;
  const legN = p.legN || 4;
  if (v < 0.5) {
    const s = v / 0.5;
    const pt = evalTorsoBody(bl, bw, p.flat, u, s);
    pt[1] += 0.18;
    return pt;
  }
  if (v < 0.85) {
    const idx = Math.min(legN - 1, Math.floor(((v - 0.5) / 0.35) * legN));
    const s = fract(((v - 0.5) / 0.35) * legN);
    const side = idx % 2 === 0 ? 1 : -1;
    const frontBack = ((Math.floor(idx / 2) / Math.max(1, Math.floor((legN - 1) / 2))) - 0.5) * bl * 0.75;
    const th = u * TAU;
    const lr = 0.085;
    return [frontBack + lr * Math.cos(th), 0.1 - s * legLen, side * bw * 0.65 + lr * Math.sin(th)];
  }
  // Head/neck/tail projection
  const s = (v - 0.85) / 0.15;
  const th = u * TAU;
  const isTail = s > 0.55 && p.tail;
  if (isTail) {
    const ts = (s - 0.55) / 0.45;
    return [-bl * 0.52 - ts * (p.tail || 0.5) * 0.6, 0.25 + 0.25 * Math.sin(ts * Math.PI), 0.07 * Math.sin(th)];
  }
  const neck = p.neck || 0.35;
  return [bl * 0.48 + 0.2 * s, 0.28 + s * neck + 0.14 * Math.cos(th), 0.16 * Math.sin(th)];
}

function evalVessel(p, u, v) {
  const rad = p.radius || 0.8;
  const h = p.height || 1.0;
  if (p.mode === 'sailboat') {
    if (v < 0.45) {
      const s = v / 0.45;
      const th = u * TAU;
      const x = (s - 0.5) * rad * 2.1;
      const w = Math.sin(s * Math.PI) * 0.45 * rad;
      return [x, -0.35 + 0.18 * Math.sin(th), w * Math.cos(th)];
    }
    const s = (v - 0.45) / 0.55;
    const x = (u - 0.45) * rad * 1.1 * (1 - 0.7 * s);
    return [x, -0.15 + s * h * 0.95, 0.08 * Math.sin(u * Math.PI)];
  }
  if (p.mode === 'canoe') {
    const th = u * TAU;
    const x = (v - 0.5) * rad * 1.85;
    const w = Math.sin(v * Math.PI) * 0.38;
    return [x, -0.15 + 0.22 * (1 - Math.sin(th)), w * Math.cos(th)];
  }
  if (v < 0.72) {
    return evalLathe({ profile: 'pot', height: h, radius: rad }, u, v / 0.72);
  }
  const s = (v - 0.72) / 0.28;
  const a = (s - 0.5) * Math.PI * 1.1;
  return [rad * 0.78 + 0.34 * Math.cos(a), 0.3 * Math.sin(a), 0.08 * Math.sin(u * TAU)];
}

function evalCluster(p, u, v) {
  const lobes = p.lobes || 6;
  const spread = p.spread || 0.85;
  const rMin = p.rMin || 0.22;
  const rMax = p.rMax || 0.42;
  const idx = Math.min(lobes - 1, Math.floor(v * lobes));
  const localV = fract(v * lobes);
  const a1 = fract((idx + 1) * 0.61803398875) * TAU;
  const a2 = fract((idx + 1) * 0.75487766625);
  const cx = p.stacked ? 0.08 * Math.sin(idx * 1.5) : spread * 0.62 * Math.cos(a1) * Math.sqrt(a2);
  const cy = p.stacked ? ((idx / Math.max(1, lobes - 1)) - 0.5) * 1.35 : (p.flat ? 0.1 * (a2 - 0.5) : spread * 0.55 * (a2 - 0.5));
  const cz = p.stacked ? 0.08 * Math.cos(idx * 1.5) : spread * 0.62 * Math.sin(a1) * Math.sqrt(a2);
  const r = rMin + (rMax - rMin) * fract((idx + 3) * 0.381966);
  const phi = localV * Math.PI;
  const th = u * TAU;
  return [cx + r * Math.sin(phi) * Math.cos(th), cy + r * (p.elongate || 1) * Math.cos(phi), cz + r * Math.sin(phi) * Math.sin(th)];
}

function evalPolyStar(p, u, v) {
  const pts = p.points || 5;
  const inner = p.inner || 0.4;
  const outer = p.outer || 1.05;
  const thick = p.thick || 0.22;
  const th = u * TAU;
  const tooth = Math.abs(((th * pts / TAU) % 1) - 0.5) * 2;
  const edgeR = inner + (outer - inner) * (1 - tooth);
  const s = clamp(v, 0.02, 0.98);
  const radial = (p.hole ? p.hole + (1 - p.hole) * Math.sin(s * Math.PI) : Math.sin(s * Math.PI)) * edgeR;
  const y = Math.cos(s * Math.PI) * thick + (p.dome || 0) * Math.sin(s * Math.PI) * 0.4;
  return [radial * Math.cos(th), y, radial * Math.sin(th)];
}

function evalWaveSheet(p, u, v) {
  const span = p.span || 1.45;
  const amp = p.amp || 0.25;
  const freq = p.freq || 2.5;
  if (p.mode === 'fan') {
    const a = (u - 0.5) * Math.PI * 1.1;
    const r = 0.2 + v * span * 0.8;
    return [r * Math.sin(a), amp * Math.sin(u * Math.PI * freq), r * Math.cos(a) - 0.55];
  }
  if (p.mode === 'openBook') {
    const x = (u - 0.5) * span * 1.4;
    const z = (v - 0.5) * span;
    const y = amp * Math.sin(Math.abs(u - 0.5) * Math.PI * 1.4) - 0.15;
    return [x, y, z];
  }
  if (p.mode === 'curtain') {
    const x = (u - 0.5) * span * 1.4;
    const y = (v - 0.5) * span * 1.1;
    const z = amp * Math.sin(u * Math.PI * freq + v * 1.5);
    return [x, y, z];
  }
  if (p.mode === 'dart' || p.mode === 'kite') {
    const s = v;
    const w = (1 - s) * 0.9 * (p.mode === 'kite' ? Math.sin(s * Math.PI) * 1.4 : 1);
    const x = (u - 0.5) * w * 2;
    const y = (0.5 - s) * span;
    const z = amp * (1 - Math.abs(u - 0.5) * 2);
    return [x, y, z];
  }
  const x = (u - 0.5) * span * 1.35;
  const z = (v - 0.5) * span * 1.35;
  const y = amp * Math.sin(u * Math.PI * freq) * Math.cos(v * Math.PI * (freq * 0.6));
  return [x, y, z];
}

function evalInstrument(p, u, v) {
  const len = p.len || 1.75;
  const width = p.width || 0.65;
  if (p.mode === 'harp') {
    if (v < 0.72) {
      const s = v / 0.72;
      const x = (u - 0.5) * width * (1 - 0.55 * s);
      const y = (s - 0.5) * len;
      return [x, y, 0.04 * Math.sin(u * TAU)];
    }
    const s = (v - 0.72) / 0.28;
    return [width * 0.45 * Math.sin(s * Math.PI), (s - 0.5) * len, 0.08 * Math.sin(u * TAU)];
  }
  if (p.mode === 'key') {
    if (v < 0.45) {
      const a = u * TAU;
      const r = width * 0.55;
      return [r * Math.cos(a), -len * 0.34 + r * Math.sin(a), 0.07 * Math.sin(v * 15)];
    }
    const s = (v - 0.45) / 0.55;
    return [0.08 * Math.cos(u * TAU), -len * 0.1 + s * len * 0.6, 0.08 * Math.sin(u * TAU)];
  }
  if (p.mode === 'mirror') {
    if (v < 0.65) {
      const s = v / 0.65;
      const th = u * TAU;
      return [width * 0.65 * Math.sin(s * Math.PI) * Math.cos(th), 0.25 + width * 0.8 * Math.cos(s * Math.PI), 0.08 * Math.sin(th)];
    }
    const s = (v - 0.65) / 0.35;
    return [0.09 * Math.cos(u * TAU), -0.35 - s * 0.75, 0.09 * Math.sin(u * TAU)];
  }
  // violin / guitar / lute silhouette
  const th = u * TAU;
  const s = clamp(v, 0.02, 0.98);
  const neck = s > 0.62;
  const r = neck ? 0.09 : width * (0.45 + 0.35 * Math.sin(s * Math.PI * 2.8));
  return [r * Math.cos(th), (s - 0.5) * len, r * 0.28 * Math.sin(th)];
}

const GENERATORS = {
  lathe: evalLathe,
  spineTube: evalSpineTube,
  wingedCreature: evalWingedCreature,
  medusa: evalMedusa,
  rosette: evalRosette,
  treeCrown: evalTreeCrown,
  torusKnot: evalTorusKnot,
  superquadric: evalSuperquadric,
  shellSpiral: evalShellSpiral,
  ringedPlanet: evalRingedPlanet,
  archGate: evalArchGate,
  pagodaTower: evalPagodaTower,
  quadruped: evalQuadruped,
  vessel: evalVessel,
  cluster: evalCluster,
  polyStar: evalPolyStar,
  waveSheet: evalWaveSheet,
  instrument: evalInstrument,
};

function inferMotionKind(entry) {
  switch (entry.generator) {
    case 'medusa':
      return 'pulse';
    case 'wingedCreature':
      return 'flap';
    case 'spineTube':
    case 'quadruped':
    case 'shellSpiral':
      return 'undulate';
    case 'ringedPlanet':
    case 'torusKnot':
    case 'polyStar':
      return 'spin';
    case 'treeCrown':
    case 'rosette':
    case 'waveSheet':
    case 'pagodaTower':
    case 'archGate':
      return 'sway';
    default:
      return 'breathe';
  }
}

function spatialSortKey(pos) {
  const r = len3(pos) || 1;
  const ny = clamp(pos[1] / r, -1, 1);
  const band = Math.min(11, Math.max(0, Math.floor(((ny + 1) * 0.5) * 12)));
  const azim = Math.atan2(pos[2], pos[0]);
  return band * 10 + (band % 2 === 0 ? azim : -azim);
}

function bakeShapeSamples(entry, shapeIndex) {
  const evalFn = GENERATORS[entry.generator];
  if (!evalFn) throw new Error(`Unknown generator ${entry.generator} for ${entry.id}`);
  const fn = (u, v) => evalFn(entry.params, u, v);

  const candidates = [];
  let minX = Infinity, maxX = -Infinity;
  let minY = Infinity, maxY = -Infinity;
  let minZ = Infinity, maxZ = -Infinity;

  const eps = 0.008;
  for (let i = 0; i < OVERSAMPLE_COUNT; i++) {
    const u = fract((i + 0.5 + shapeIndex * 0.13) * 0.618033988749895);
    const v = clamp(fract((i + 0.5 + shapeIndex * 0.27) * 0.754877666246693), 0.015, 0.985);
    const sample = sampleFromSurfaceFn(fn, u, v);
    const su1 = sampleFromSurfaceFn(fn, fract(u + eps), v);
    const sv1 = sampleFromSurfaceFn(fn, u, clamp(v + eps, 0.01, 0.99));
    for (const val of [...sample.pos, ...sample.normal, ...sample.tangent]) {
      if (!Number.isFinite(val)) throw new Error(`Non-finite sample in ${entry.id} at ${i}`);
    }
    const curv = len3(sub3(su1.normal, sample.normal)) + len3(sub3(sv1.normal, sample.normal));
    const edgeBonus = (v < 0.06 || v > 0.94 || u < 0.04 || u > 0.96) ? 0.35 : 0;
    const [x, y, z] = sample.pos;
    if (x < minX) minX = x; if (x > maxX) maxX = x;
    if (y < minY) minY = y; if (y > maxY) maxY = y;
    if (z < minZ) minZ = z; if (z > maxZ) maxZ = z;
    candidates.push({ ...sample, curv, edgeBonus, index: i });
  }

  const cx = (minX + maxX) * 0.5;
  const cy = (minY + maxY) * 0.5;
  const cz = (minZ + maxZ) * 0.5;
  let maxR = 1e-6;
  for (const s of candidates) {
    const r = Math.hypot(s.pos[0] - cx, s.pos[1] - cy, s.pos[2] - cz);
    if (r > maxR) maxR = r;
  }
  const normScale = 1.05 / maxR;

  const normalized = candidates.map((s) => {
    const pos = [
      (s.pos[0] - cx) * normScale,
      (s.pos[1] - cy) * normScale,
      (s.pos[2] - cz) * normScale,
    ];
    const radialExtremity = len3(pos);
    const featureScore = s.curv * 1.15 + radialExtremity * 0.45 + s.edgeBonus;
    return {
      pos,
      normal: s.normal,
      tangent: s.tangent,
      featureScore,
      used: false,
    };
  });

  // 1. Greedy well-spaced feature/contour points (FEATURE_COUNT = 144)
  const byScore = [...normalized].sort((a, b) => b.featureScore - a.featureScore);
  const featureLayer = [];
  const minDistSq = 0.011;
  for (const cand of byScore) {
    if (featureLayer.length >= FEATURE_COUNT) break;
    let tooClose = false;
    for (const picked of featureLayer) {
      const dx = cand.pos[0] - picked.pos[0];
      const dy = cand.pos[1] - picked.pos[1];
      const dz = cand.pos[2] - picked.pos[2];
      if (dx * dx + dy * dy + dz * dz < minDistSq) {
        tooClose = true;
        break;
      }
    }
    if (!tooClose) {
      cand.used = true;
      featureLayer.push(cand);
    }
  }
  if (featureLayer.length < FEATURE_COUNT) {
    for (const cand of byScore) {
      if (featureLayer.length >= FEATURE_COUNT) break;
      if (!cand.used) {
        cand.used = true;
        featureLayer.push(cand);
      }
    }
  }

  // 2. Remaining evenly distributed surface points (SURFACE_COUNT = 368)
  const remaining = normalized.filter((c) => !c.used);
  const surfaceLayer = [];
  const stride = remaining.length / SURFACE_COUNT;
  for (let i = 0; i < SURFACE_COUNT; i++) {
    surfaceLayer.push(remaining[Math.min(remaining.length - 1, Math.floor(i * stride))]);
  }

  // 3. Spatially sort both layers by spherical coordinates for coherent morphing
  surfaceLayer.sort((a, b) => spatialSortKey(a.pos) - spatialSortKey(b.pos));
  featureLayer.sort((a, b) => spatialSortKey(a.pos) - spatialSortKey(b.pos));

  return [...surfaceLayer, ...featureLayer];
}

function quantizeInt16(val, bound) {
  return Math.round(clamp(val / bound, -1, 1) * 32767);
}
function quantizeInt8(val) {
  return Math.round(clamp(val, -1, 1) * 127);
}

function encodeNormalizedVector(encoder, text) {
  const res = encoder.encode(text);
  if (!res.vector || res.hold) {
    throw new Error(`Failed to encode text "${text}": ${res.hold}`);
  }
  return Array.from(res.vector);
}

function normalizeArr(arr) {
  let sq = 0;
  for (const v of arr) sq += v * v;
  const n = Math.sqrt(sq) || 1;
  return arr.map((v) => v / n);
}

async function main() {
  if (AMBIENT_CATALOG.length !== 360) {
    throw new Error(`Expected 360 shapes, got ${AMBIENT_CATALOG.length}`);
  }
  const seenIds = new Set();
  for (const entry of AMBIENT_CATALOG) {
    if (seenIds.has(entry.id)) throw new Error(`Duplicate shape id: ${entry.id}`);
    seenIds.add(entry.id);
  }

  fs.mkdirSync(OUT_DIR, { recursive: true });

  // 1. Bake geometry samples into baked-shapes.bin
  const shapesBuf = Buffer.alloc(AMBIENT_CATALOG.length * SAMPLES_PER_SHAPE * BYTES_PER_SAMPLE);
  let offset = 0;
  for (let sIdx = 0; sIdx < AMBIENT_CATALOG.length; sIdx++) {
    const samples = bakeShapeSamples(AMBIENT_CATALOG[sIdx], sIdx);
    for (const s of samples) {
      shapesBuf.writeInt16LE(quantizeInt16(s.pos[0], POS_BOUND), offset);
      shapesBuf.writeInt16LE(quantizeInt16(s.pos[1], POS_BOUND), offset + 2);
      shapesBuf.writeInt16LE(quantizeInt16(s.pos[2], POS_BOUND), offset + 4);
      shapesBuf.writeInt8(quantizeInt8(s.normal[0]), offset + 6);
      shapesBuf.writeInt8(quantizeInt8(s.normal[1]), offset + 7);
      shapesBuf.writeInt8(quantizeInt8(s.normal[2]), offset + 8);
      shapesBuf.writeInt8(quantizeInt8(s.tangent[0]), offset + 9);
      shapesBuf.writeInt8(quantizeInt8(s.tangent[1]), offset + 10);
      shapesBuf.writeInt8(quantizeInt8(s.tangent[2]), offset + 11);
      offset += BYTES_PER_SAMPLE;
    }
  }
  fs.writeFileSync(path.join(OUT_DIR, 'baked-shapes.bin'), shapesBuf);

  // 2. Encode Japanese semantic descriptions with static embedding assets
  const tokenizerJSON = JSON.parse(fs.readFileSync(path.join(ASSETS_DIR, 'tokenizer.json'), 'utf8'));
  const tableNodeBuf = fs.readFileSync(path.join(ASSETS_DIR, 'table-128-float16.bin'));
  const tableArrayBuf = tableNodeBuf.buffer.slice(
    tableNodeBuf.byteOffset,
    tableNodeBuf.byteOffset + tableNodeBuf.byteLength
  );
  const encoder = createStaticEncoder(tokenizerJSON, tableArrayBuf);

  const dims = 128;
  const embBuf = Buffer.alloc(AMBIENT_CATALOG.length * dims);
  const shapeVectors = [];
  for (let i = 0; i < AMBIENT_CATALOG.length; i++) {
    const entry = AMBIENT_CATALOG[i];
    const text = `${entry.nameJa} ${entry.tagsJa}`;
    const vec = encodeNormalizedVector(encoder, text);
    shapeVectors.push(vec);
    for (let d = 0; d < dims; d++) {
      embBuf.writeInt8(quantizeInt8(vec[d]), i * dims + d);
    }
  }
  fs.writeFileSync(path.join(OUT_DIR, 'baked-embeddings.bin'), embBuf);

  // 3. Encode 4 continuous mood axis pole difference vectors
  const moodAxes = {};
  for (const [axis, poles] of Object.entries(MOOD_AXIS_ANCHORS)) {
    const posVec = encodeNormalizedVector(encoder, poles.pos);
    const negVec = encodeNormalizedVector(encoder, poles.neg);
    const diff = posVec.map((v, i) => v - negVec[i]);
    moodAxes[axis] = normalizeArr(diff);
  }

  // 4. Write catalog JSON
  const catalogOut = {
    version: 2,
    shapeCount: AMBIENT_CATALOG.length,
    samplesPerShape: SAMPLES_PER_SHAPE,
    surfaceCount: SURFACE_COUNT,
    featureCount: FEATURE_COUNT,
    posBound: POS_BOUND,
    embeddingDims: dims,
    moodAxes,
    shapes: AMBIENT_CATALOG.map((e, index) => ({
      index,
      id: e.id,
      nameJa: e.nameJa,
      category: e.category,
      generator: e.generator,
      motionKind: inferMotionKind(e),
    })),
  };
  fs.writeFileSync(path.join(OUT_DIR, 'baked-catalog.json'), JSON.stringify(catalogOut, null, 2));

  // 5. Smoke test retrieval diversity on 12 varied Japanese inputs
  const probes = [
    '深い海の底でクラゲがゆらゆら漂っている',
    '春の桜の花びらが風に舞い散る午後',
    '静かな森の夜にフクロウが鳴いている',
    '窓辺の花瓶に一輪の白い花を挿す',
    '古い万年筆で手帳に思考を書き留める',
    '星空の下、土星の輪のように静かに回る',
    '夏の夜空に大きな花火が弾けた',
    '温かい抹茶碗を両手で包んで一息つく',
    '五重塔と鳥居が霧の中に佇んでいる',
    'バイオリンの澄んだ旋律が部屋に響く',
    '雪の結晶のように冷たく整った幾何学模様',
    '焚き火の炎を囲んで穏やかに語る夜',
  ];
  const top1Set = new Set();
  console.log(`Baked ${AMBIENT_CATALOG.length} shapes -> ${shapesBuf.byteLength} bytes (shapes), ${embBuf.byteLength} bytes (embeddings)`);
  console.log('--- Retrieval Smoke Check ---');
  for (const q of probes) {
    const qv = encodeNormalizedVector(encoder, q);
    const scored = shapeVectors.map((sv, idx) => {
      let dot = 0;
      for (let d = 0; d < dims; d++) dot += qv[d] * sv[d];
      return { idx, nameJa: AMBIENT_CATALOG[idx].nameJa, score: dot };
    });
    scored.sort((a, b) => b.score - a.score);
    top1Set.add(scored[0].idx);
    const top3 = scored.slice(0, 3).map((x) => `${x.nameJa}(${x.score.toFixed(2)})`).join(', ');
    console.log(`  "${q}" => ${top3}`);
  }
  console.log(`Distinct top-1 shapes across ${probes.length} probes: ${top1Set.size}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
