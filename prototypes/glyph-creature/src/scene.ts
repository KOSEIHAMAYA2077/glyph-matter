import { isExpandedSurface, CLOSED_EXPANDED_SURFACES } from './expanded-surfaces';
import { isWordSurface, CLOSED_WORD_SURFACES } from './word-surfaces';
import * as THREE from 'three';
import { inspectCreatureRig } from './creature-rig';
import { Matter, MAX_GLYPHS, MAX_KINDS, growth, cameraDistance, smooth, type Form, type Vec3 } from './model';
import { COLORS, type SceneSpec } from './language';
import { displayGlyphs } from './widget-display';
import type { Glyph } from './model';
import { composedPosition, intakePosition, randomUnit } from './shapes';
import { createSurfaceFrame, normalizeSurfaceFrame, surfaceFrame } from './surface-frame';
import { applyMotionFrame, prepareMotion, MOTION_EXTENT } from './motions';
import { skeletonSurface, type SkeletonSpec } from './skeleton-surface';
import { compileScaffoldProgram, programSurface, type Program, type CompiledProgram } from './scaffold-program';

const CELL = 64;
const COLUMNS = 32;

class Atlas {
  canvas = document.createElement('canvas');
  ctx: CanvasRenderingContext2D;
  texture: THREE.CanvasTexture;
  ids = new Map<string, number>();
  rows: number;
  constructor(readonly dynamic = false) {
    this.rows = dynamic ? 1 : COLUMNS;
    this.canvas.width = CELL * COLUMNS;
    this.canvas.height = CELL * this.rows;
    this.ctx = this.canvas.getContext('2d')!;
    this.texture = this.createTexture();
  }
  private createTexture() {
    const texture = new THREE.CanvasTexture(this.canvas);
    texture.minFilter = THREE.LinearFilter;
    texture.magFilter = THREE.LinearFilter;
    texture.generateMipmaps = false;
    return texture;
  }
  private resize(rows: number, preserve: boolean) {
    const oldCanvas = this.canvas, oldTexture = this.texture;
    // Changing canvas dimensions clears its pixels. Copy to a new canvas so old
    // glyph IDs and their exact cell positions survive every capacity boundary.
    this.canvas = document.createElement('canvas');
    this.canvas.width = CELL * COLUMNS; this.canvas.height = CELL * rows;
    this.ctx = this.canvas.getContext('2d')!;
    if (preserve) this.ctx.drawImage(oldCanvas, 0, 0);
    this.rows = rows;
    this.texture = this.createTexture();
    // Texture dimensions are immutable after their first GPU upload. Only the
    // replaced GPU resource is released; no input history or user file is removed.
    oldTexture.dispose();
  }
  add(text: string) {
    if (this.ids.has(text)) return this.ids.get(text)!;
    const id = this.ids.size;
    if (id >= MAX_KINDS) throw new Error('文字の種類数が上限に達しました');
    if (this.dynamic && id >= this.rows * COLUMNS) this.resize(Math.min(COLUMNS, this.rows * 2), true);
    const x = (id % COLUMNS) * CELL;
    const y = Math.floor(id / COLUMNS) * CELL;
    this.ctx.fillStyle = '#ffffff';
    this.ctx.textAlign = 'center'; this.ctx.textBaseline = 'middle';
    this.ctx.font = '42px "Hiragino Kaku Gothic ProN", "Yu Gothic", "Noto Sans CJK JP", monospace';
    this.ctx.fillText(text, x + CELL / 2, y + CELL / 2 + 2, CELL - 10);
    this.ids.set(text, id); this.texture.needsUpdate = true;
    return id;
  }
  clear() {
    this.ids.clear();
    if (this.dynamic && this.rows !== 1) this.resize(1, false);
    else this.ctx.clearRect(0, 0, this.canvas.width, this.canvas.height);
    this.texture.needsUpdate = true;
  }
}

export interface CustomSurfaceProvider {
  beginFrame(time: number, dt: number): void;
  sample(id: number, index: number, time: number, seed: number, outPos: Vec3, outX: Vec3, outY: Vec3): number | void;
  isClosed(): boolean;
  fitExtent(): number;
  useRimEnhance?(): boolean;
}

export type SceneOptions = { pixelRatio?: number; antialias?: boolean; preserveDrawingBuffer?: boolean; maxDrawnGlyphs?: number; dynamicAtlas?: boolean };

export class GlyphScene {
  displayedGlyphs: Glyph[] = [];
  renderer: THREE.WebGLRenderer;
  camera = new THREE.PerspectiveCamera(43, 1, 0.1, 100);
  scene = new THREE.Scene();
  atlas: Atlas;
  geometry = new THREE.InstancedBufferGeometry();
  readonly capacity: number;
  positions: Float32Array;
  morphTargets: Float32Array;
  origins: Float32Array;
  uv: Float32Array;
  born: Float32Array;
  phases: Float32Array;
  inks: Float32Array;
  sources: Float32Array;
  birthSizes: Float32Array;
  frames: Float32Array;
  featureWeights: Float32Array;
  frameScratch = createSurfaceFrame();
  frameMatrix = new THREE.Matrix4();
  frameRotation = new THREE.Quaternion();
  motionScratch = prepareMotion('calm', 0);
  localPoint: Vec3 = [0, 0, 0];
  movedPoint: Vec3 = [0, 0, 0];
  targetPoint: Vec3 = [0, 0, 0];
  sourcePoint: Vec3 = [0, 0, 0];
  material: THREE.ShaderMaterial;
  planes: THREE.Mesh;
  testYaw: number | null = null;
  count = 0;
  switchedAt = -100;
  turnX = 0.12;
  turnY = -0.25;
  zoom = 1;
  distance = 3.8;
  scale = 1;
  formation = 0;
  seedFocus = 1;
  width = 1;
  height = 1;
  resizeObserver: ResizeObserver;
  // The comparison controller supplies a bounded scaffold. The original page
  // leaves this null, so its existing surfaces and creature rigs remain intact.
  skeleton: SkeletonSpec | null = null;
  program: CompiledProgram | null = null;
  customSurface: CustomSurfaceProvider | null = null;

  constructor(readonly host: HTMLElement, readonly matter: Matter, readonly options: SceneOptions = {}) {
    // Matter retains the complete history. Only the renderer's sampled instances
    // need these buffers; the original pages still allocate their full capacity.
    this.capacity = options.maxDrawnGlyphs
      ? Math.max(1, Math.min(MAX_GLYPHS, Math.floor(options.maxDrawnGlyphs))) : MAX_GLYPHS;
    this.atlas = new Atlas(options.dynamicAtlas);
    this.positions = new Float32Array(this.capacity * 3);
    this.morphTargets = new Float32Array(this.capacity * 3);
    this.origins = new Float32Array(this.capacity * 3);
    this.uv = new Float32Array(this.capacity * 2);
    this.born = new Float32Array(this.capacity);
    this.phases = new Float32Array(this.capacity);
    this.inks = new Float32Array(this.capacity * 4);
    this.sources = new Float32Array(this.capacity * 3);
    this.birthSizes = new Float32Array(this.capacity);
    this.frames = new Float32Array(this.capacity * 4);
    this.featureWeights = new Float32Array(this.capacity);
    this.renderer = new THREE.WebGLRenderer({ antialias: options.antialias ?? true, preserveDrawingBuffer: options.preserveDrawingBuffer ?? true });
    this.renderer.setPixelRatio(options.pixelRatio ?? Math.min(window.devicePixelRatio, 2));
    this.renderer.setClearColor(0x000000, 1);
    this.renderer.domElement.setAttribute('aria-label', '入力した文字が流れて形を作る立体表示');
    this.renderer.domElement.setAttribute('role', 'img');
    this.host.appendChild(this.renderer.domElement);
    const quad = new THREE.PlaneGeometry(1, 1);
    this.geometry.setIndex(quad.index!.clone());
    this.geometry.setAttribute('position', quad.getAttribute('position').clone());
    this.geometry.setAttribute('uv', quad.getAttribute('uv').clone());
    quad.dispose();
    this.geometry.setAttribute('center', new THREE.InstancedBufferAttribute(this.positions, 3).setUsage(THREE.DynamicDrawUsage));
    this.geometry.setAttribute('atlasOffset', new THREE.InstancedBufferAttribute(this.uv, 2));
    this.geometry.setAttribute('bornAt', new THREE.InstancedBufferAttribute(this.born, 1));
    this.geometry.setAttribute('phase', new THREE.InstancedBufferAttribute(this.phases, 1));
    this.geometry.setAttribute('inkColor', new THREE.InstancedBufferAttribute(this.inks, 4));
    this.geometry.setAttribute('birthSize', new THREE.InstancedBufferAttribute(this.birthSizes, 1));
    this.geometry.setAttribute('surfaceRotation', new THREE.InstancedBufferAttribute(this.frames, 4).setUsage(THREE.DynamicDrawUsage));
    this.geometry.setAttribute('featureWeight', new THREE.InstancedBufferAttribute(this.featureWeights, 1).setUsage(THREE.DynamicDrawUsage));
    this.material = new THREE.ShaderMaterial({
      transparent: true, depthWrite: false, depthTest: false, side: THREE.DoubleSide, forceSinglePass: true,
      uniforms: {
        atlas: { value: this.atlas.texture }, time: { value: 0 }, glyphSize: { value: 0.09 },
        distance: { value: 6.3 }, scale: { value: 1 }, testYaw: { value: 0 }, testPose: { value: false },
        alignment: { value: 0 }, closedSurface: { value: 0 }, atlasRows: { value: this.atlas.rows },
        rimEnhance: { value: 0 },
      },
      vertexShader: `
        attribute vec2 atlasOffset;
        attribute vec3 center;
        attribute float bornAt, phase, birthSize, featureWeight;
        attribute vec4 inkColor;
        attribute vec4 surfaceRotation;
        uniform float time, glyphSize, distance, scale, testYaw, alignment, closedSurface, atlasRows, rimEnhance;
        uniform bool testPose;
        varying vec2 atlasUV;
        varying float freshness;
        varying float light;
        varying vec3 glyphColor;
        void main() {
          float pitch = testPose ? 0.0 : 0.15 * sin(time * 0.17 + phase);
          float turn = phase + time * (0.09 + 0.025 * sin(phase));
          // Dense letters lie on the material surface; sparse letters still turn freely.
          float yaw = testPose ? testYaw : turn;
          float roll = testPose ? 0.0 : 0.12 * sin(time * 0.13 + phase * 1.3);
          float pulse = testPose ? 1.0 : 1.0 + 0.06 * sin(time * 0.19 + phase);
          vec3 q = position * glyphSize * pulse;
          q = vec3(q.x, cos(pitch) * q.y - sin(pitch) * q.z, sin(pitch) * q.y + cos(pitch) * q.z);
          q = vec3(cos(yaw) * q.x + sin(yaw) * q.z, q.y, -sin(yaw) * q.x + cos(yaw) * q.z);
          q = vec3(cos(roll) * q.x - sin(roll) * q.y, sin(roll) * q.x + cos(roll) * q.y, q.z);
          // Mix planar positions, not quaternion representatives. This stays continuous
          // across 180° (q and -q give the same result). Mid-density letters may flatten.
          vec3 materialPlane = position * glyphSize * pulse;
          materialPlane = vec3(cos(roll) * materialPlane.x - sin(roll) * materialPlane.y,
            sin(roll) * materialPlane.x + cos(roll) * materialPlane.y, materialPlane.z);
          vec3 onSurface = materialPlane + 2.0 * cross(surfaceRotation.xyz,
            cross(surfaceRotation.xyz, materialPlane) + surfaceRotation.w * materialPlane);
          q = mix(q, onSurface, testPose ? 0.0 : alignment);
          vec3 outward = vec3(0.0, 0.0, 1.0);
          outward += 2.0 * cross(surfaceRotation.xyz,
            cross(surfaceRotation.xyz, outward) + surfaceRotation.w * outward);
          vec3 viewNormal = normalize(normalMatrix * outward);
          vec3 viewCenter = (modelViewMatrix * vec4(center, 1.0)).xyz;
          float facing = dot(viewNormal, normalize(-viewCenter));
          float rim = pow(1.0 - clamp(abs(facing), 0.0, 1.0), 1.65);
          float settled = smoothstep(0.0, 3.8, time - bornAt);
          float tilt = testPose ? 0.0 : clamp(0.68 * rim + 0.35 * featureWeight, 0.0, 0.85) * rimEnhance * settled * alignment;
          float rimScale = 1.0 + (0.18 * rim + 0.14 * featureWeight) * rimEnhance;
          vec4 surfaceOffset = modelViewMatrix * vec4(q * rimScale, 0.0);
          vec4 billboardOffset = vec4(position.xy * (glyphSize * scale * pulse * rimScale), 0.0, 0.0);
          vec4 finalOffset = mix(surfaceOffset, billboardOffset, tilt);
          vec4 mv = modelViewMatrix * vec4(center, 1.0) + mix(vec4(position.xy * birthSize, 0.0, 0.0), finalOffset, settled);
          gl_Position = projectionMatrix * mv;
          // Interpolate the same reference UV as the fixed atlas, then convert
          // to the current texture height in the fragment shader. Varying the
          // vertex UV span with row count can introduce visible rounding spikes.
          atlasUV = ${options.dynamicAtlas ? 'vec2(atlasOffset.x, 1.0 - (1.0 - atlasOffset.y) * atlasRows / 32.0)' : 'atlasOffset'} + uv / 32.0;
          freshness = 1.0 - smoothstep(0.6, 7.6, time - bornAt);
          glyphColor = mix(vec3(0.94, 0.95, 0.94), inkColor.rgb, inkColor.a > 0.5 ? 1.0 : freshness);
          light = 0.30 + 0.70 * clamp((distance + 1.6 * scale + mv.z) / (3.2 * scale), 0.0, 1.0);
          // Closed bodies show the material on their near side. Do not show the
          // reversed back hemisphere through it; open strips remain two-sided.
          float nearSide = smoothstep(-0.08, 0.18, facing);
          float coating = testPose ? 0.0 : closedSurface * smoothstep(0.3, 0.96, alignment) * settled;
          light *= mix(1.0, nearSide, coating);
          if (rimEnhance > 0.5) {
            float backAtten = mix(0.15, 1.0, smoothstep(-0.35, 0.08, facing));
            float contourBoost = 0.68 + 0.42 * rim + 0.24 * featureWeight;
            light = clamp(light * backAtten * contourBoost, 0.0, 1.15);
            glyphColor = mix(glyphColor, vec3(1.0), clamp(0.32 * rim + 0.18 * featureWeight, 0.0, 0.5) * settled);
          }
        }
      `,
      fragmentShader: `
        uniform sampler2D atlas;
        uniform float atlasRows;
        varying vec2 atlasUV;
        varying float freshness;
        varying float light;
        varying vec3 glyphColor;
        void main() {
          float alpha = texture2D(atlas, ${options.dynamicAtlas ? 'vec2(atlasUV.x, 1.0 - (1.0 - atlasUV.y) * (32.0 / atlasRows))' : 'atlasUV'}).a;
          if (alpha < 0.06) discard;
          gl_FragColor = vec4(glyphColor, alpha * light);
        }
      `,
    });
    this.planes = new THREE.Mesh(this.geometry, this.material);
    this.planes.frustumCulled = false;
    this.scene.add(this.planes);
    this.camera.position.z = this.distance;
    this.resizeObserver = new ResizeObserver(() => this.resize());
    this.resizeObserver.observe(host);
    this.resize();
    this.bindOrbit();
    this.sync();
  }

  resize() {
    this.width = this.host.clientWidth; this.height = this.host.clientHeight;
    this.camera.aspect = this.width / Math.max(1, this.height);
    this.camera.updateProjectionMatrix();
    this.renderer.setSize(this.width, this.height);
  }

  private uploadRange(name: string, start: number, count: number) {
    if (count <= 0) return;
    const attribute = this.geometry.getAttribute(name) as THREE.InstancedBufferAttribute;
    // Rendering can be deferred while hidden. Union pending input ranges so an
    // earlier undrawn input is not lost, retaining only one bounded range.
    let first = start * attribute.itemSize, end = (start + count) * attribute.itemSize;
    for (const range of attribute.updateRanges) {
      first = Math.min(first, range.start);
      end = Math.max(end, range.start + range.count);
    }
    attribute.clearUpdateRanges();
    attribute.addUpdateRange(first, end - first);
    attribute.needsUpdate = true;
  }

  sync(screenPoints?: { x: number; y: number }[], fontSize = 20) {
    const previousRows = this.atlas.rows;
    const next = this.options.maxDrawnGlyphs ? displayGlyphs(this.matter.glyphs, this.options.maxDrawnGlyphs) : this.matter.glyphs;
    const sampled = Boolean(this.options.maxDrawnGlyphs && this.matter.glyphs.length > this.options.maxDrawnGlyphs);
    this.displayedGlyphs = next;
    this.planes.updateMatrixWorld();
    const inverse = this.planes.matrixWorld.clone().invert();
    const rect = this.host.getBoundingClientRect();
    const projectionScale = this.height / (2 * Math.tan(THREE.MathUtils.degToRad(43 / 2)));
    const motion = prepareMotion(this.matter.spec.motion ?? 'calm', this.matter.time, this.motionScratch);
    const start = sampled ? 0 : this.count;
    for (let i = start; i < next.length; i++) {
      const glyph = next[i];
      const tile = this.atlas.add(glyph.text);
      this.uv[i * 2] = (tile % COLUMNS) / COLUMNS;
      this.uv[i * 2 + 1] = 1 - (Math.floor(tile / COLUMNS) + 1) / this.atlas.rows;
      this.born[i] = glyph.born;
      // Keep the seed's familiar pose. Other letters rotate independently of
      // the golden-angle positions, which otherwise form synchronized ribs.
      this.phases[i] = glyph.id === 0 ? 0 : randomUnit(glyph.id * 2654435761 + this.matter.seed) * Math.PI * 2;
      const ink = COLORS[glyph.ink ?? 'red'];
      this.inks.set([...ink, glyph.ink ? 1 : 0], i * 4);
      this.birthSizes[i] = fontSize * CELL / 42 * this.distance / projectionScale;
      this.frames[i * 4 + 3] = 1;
      const screen = screenPoints?.[glyph.inputIndex % screenPoints.length];
      const source: Vec3 = screen ? new THREE.Vector3(
        ((screen.x - rect.left) / this.width * 2 - 1) * this.distance / projectionScale * this.width / 2,
        (1 - (screen.y - rect.top) / this.height * 2) * this.distance / projectionScale * this.height / 2, 0,
      ).applyMatrix4(inverse).toArray() as Vec3 : [0, -1.9 / this.scale, 0];
      this.sources.set(source, i * 3);
      let target: Vec3;
      if (this.customSurface) {
        const fw = this.customSurface.sample(glyph.id, i, this.matter.time, this.matter.seed, this.movedPoint, this.frameScratch.x, this.frameScratch.y);
        this.featureWeights[i] = typeof fw === 'number' ? fw : 0;
        target = this.movedPoint;
      } else {
        this.featureWeights[i] = 0;
        target = this.program
          ? programSurface(this.program, glyph.id, this.matter.time, this.matter.seed, this.movedPoint)
          : this.skeleton
          ? skeletonSurface(this.skeleton, glyph.id, this.matter.time, this.matter.seed, this.movedPoint)
          : composedPosition(this.matter.spec, glyph.id, this.matter.time, this.matter.seed, motion);
      }
      this.origins.set(target, i * 3); this.morphTargets.set(target, i * 3);
    }
    this.count = next.length;
    this.geometry.instanceCount = this.count;
    // A row-count change renormalizes every retained UV, including new letters
    // added before a later growth in this same deferred sync.
    if (this.atlas.rows !== previousRows) {
      for (let i = 0; i < next.length; i++) {
        const tile = this.atlas.ids.get(next[i].text)!;
        this.uv[i * 2] = (tile % COLUMNS) / COLUMNS;
        this.uv[i * 2 + 1] = 1 - (Math.floor(tile / COLUMNS) + 1) / this.atlas.rows;
      }
      this.uploadRange('atlasOffset', 0, next.length);
    }
    this.material.uniforms.atlas.value = this.atlas.texture;
    this.material.uniforms.atlasRows.value = this.atlas.rows;
    for (const name of ['atlasOffset', 'bornAt', 'phase', 'inkColor', 'birthSize']) this.uploadRange(name, start, next.length - start);
  }

  setForm(form: Form) {
    this.setSpec({ ...this.matter.spec, shape: form, count: 1, arrangement: 'single', deformation: 'gentle' });
  }

  setSpec(spec: SceneSpec) {
    if (JSON.stringify(spec) === JSON.stringify(this.matter.spec)) return;
    this.origins.set(this.morphTargets);
    this.switchedAt = this.matter.time;
    this.matter.spec = { ...spec };
  }

  setSkeleton(spec: SkeletonSpec | null) {
    if (JSON.stringify(spec) === JSON.stringify(this.skeleton)) return;
    this.origins.set(this.morphTargets);
    this.switchedAt = this.matter.time;
    this.skeleton = spec ? { ...spec } : null;
  }

  setProgram(spec: Program | null) {
    if (JSON.stringify(spec) === JSON.stringify(this.program?.spec ?? null)) return true;
    const compiled = spec ? compileScaffoldProgram(spec) : null;
    if (spec && !compiled) return false;
    this.origins.set(this.morphTargets);
    this.switchedAt = this.matter.time;
    this.program = compiled;
    this.skeleton = null;
    return true;
  }

  setCustomSurface(provider: CustomSurfaceProvider | null, triggerMorph = true) {
    this.customSurface = provider;
    if (triggerMorph) {
      this.origins.set(this.morphTargets);
      this.switchedAt = this.matter.time;
    }
  }

  reset() {
    this.atlas.clear(); this.count = 0; this.switchedAt = -100;
    this.testYaw = null;
    this.skeleton = null; this.program = null;
    this.distance = 3.8; this.scale = 1; this.formation = 0; this.seedFocus = 1; this.zoom = 1; this.turnX = 0.12; this.turnY = -0.25;
    this.sync();
  }

  render(dt: number) {
    const t = this.matter.time;
    this.customSurface?.beginFrame(t, dt);
    const motion = prepareMotion(this.matter.spec.motion ?? 'calm', t, this.motionScratch);
    const targetScale = growth(this.count);
    const lerp = dt === 0 ? 0 : 1 - Math.exp(-dt * 3.5);
    this.scale += (targetScale - this.scale) * lerp;
    // A handful of letters is a small body; it opens into the full form as it grows.
    const targetFormation = 1 - Math.exp(-Math.sqrt((this.count - 1) / 30));
    this.formation += (targetFormation - this.formation) * lerp;
    this.seedFocus += (Math.exp(-(this.count - 1) / 18) - this.seedFocus) * lerp;
    const aspectFit = Math.max(1, 0.93 / this.camera.aspect);
    // Fit the largest breath once; following its current scale would cancel the visible motion.
    const motionFit = 1 + (MOTION_EXTENT[motion.kind] - 1) * this.formation;
    const formFit = 1 + (this.customSurface ? this.customSurface.fitExtent() : this.program ? .16 : this.matter.spec.shape === 'jellyfish' ? .32
      : (isWordSurface(this.matter.spec.shape) || isExpandedSurface(this.matter.spec.shape)) ? .25
      : this.matter.spec.shape === 'mobius' ? .2 : this.matter.spec.shape === 'fireworks' ? .1 : 0) * this.formation;
    const targetDistance = (cameraDistance(this.count) + .7 * this.formation + (this.matter.spec.count > 1 ? 1.8 : 0)) * this.zoom * aspectFit * motionFit * formFit;
    this.distance += (targetDistance - this.distance) * lerp;
    const blend = smooth((t - this.switchedAt) / 1.6);
    const aligned = (Boolean(this.customSurface) || Boolean(this.program) || Boolean(this.skeleton)) || surfaceFrame(this.matter.spec, 0, t, this.matter.seed, this.frameScratch) !== null;
    const alignment = aligned ? .98 * smooth((Math.log2(this.count) - 4) / 5) * blend : 0;
    const sharedSurface = alignment > 0 && ((Boolean(this.customSurface) || Boolean(this.program) || Boolean(this.skeleton)) || ['condense', 'cube', 'cuboid', 'dango', 'mobius'].includes(this.matter.spec.shape) || (isWordSurface(this.matter.spec.shape) || isExpandedSurface(this.matter.spec.shape)));
    for (let i = 0; i < this.count; i++) {
      const glyph = this.displayedGlyphs[i];
      let p: Vec3;
      if (this.count === 1) {
        this.featureWeights[i] = 0;
        p = this.testYaw === null ? [0.018 * Math.sin(t * 1.3), 0.024 * Math.sin(t * 0.9), 0.012 * Math.sin(t)] : [0, 0, 0];
      } else if (this.customSurface) {
        const fw = this.customSurface.sample(glyph.id, i, t, this.matter.seed, this.localPoint, this.frameScratch.x, this.frameScratch.y);
        this.featureWeights[i] = typeof fw === 'number' ? fw : 0;
        p = this.localPoint;
      } else {
        this.featureWeights[i] = 0;
        p = this.program
          ? programSurface(this.program, glyph.id, t, this.matter.seed, this.localPoint, sharedSurface ? this.frameScratch.x : undefined, sharedSurface ? this.frameScratch.y : undefined)
          : this.skeleton
          ? skeletonSurface(this.skeleton, glyph.id, t, this.matter.seed, this.localPoint, sharedSurface ? this.frameScratch.x : undefined, sharedSurface ? this.frameScratch.y : undefined)
          : composedPosition(this.matter.spec, glyph.id, t, this.matter.seed, motion, this.localPoint, sharedSurface ? this.frameScratch : undefined);
      }
      // A seed's delay is below .2s and its journey below 3.5s. Settled letters
      // cannot need either hash or their intake source again during this frame.
      const age = t - glyph.born;
      const arrival = age >= 3.7 ? 1 : Math.max(0, Math.min(1, (age - randomUnit(glyph.intakeSeed + 5) * .2) / (2.4 + randomUnit(glyph.intakeSeed + 4) * 1.1)));
      const formation = this.count === 1 ? 1 : this.formation;
      for (let axis = 0; axis < 3; axis++) this.targetPoint[axis] = this.origins[i * 3 + axis] * (1 - blend) + (p[axis] * formation) * blend;
      this.morphTargets.set(this.targetPoint, i * 3);
      let formed = this.targetPoint;
      if (arrival < 1) {
        for (let axis = 0; axis < 3; axis++) this.sourcePoint[axis] = this.sources[i * 3 + axis];
        formed = intakePosition(this.sourcePoint, this.targetPoint, arrival, glyph.intakeSeed);
      }
      for (let axis = 0; axis < 3; axis++) {
        this.positions[i * 3 + axis] = formed[axis];
      }
      if (alignment > 0) {
        const frame = sharedSurface ? normalizeSurfaceFrame(this.frameScratch)
          : surfaceFrame(this.matter.spec, glyph.id, t, this.matter.seed, this.frameScratch)!;
        if (motion.kind !== 'calm') {
          applyMotionFrame(motion, this.localPoint, frame.x, frame.y, this.movedPoint, frame.x, frame.y);
          normalizeSurfaceFrame(frame);
        }
        const { x, y, z } = frame;
        this.frameMatrix.set(x[0], y[0], z[0], 0, x[1], y[1], z[1], 0, x[2], y[2], z[2], 0, 0, 0, 0, 1);
        this.frameRotation.setFromRotationMatrix(this.frameMatrix);
        this.frames[i * 4] = this.frameRotation.x; this.frames[i * 4 + 1] = this.frameRotation.y;
        this.frames[i * 4 + 2] = this.frameRotation.z; this.frames[i * 4 + 3] = this.frameRotation.w;
      }
    }
    this.uploadRange('center', 0, this.count);
    if (this.customSurface) this.uploadRange('featureWeight', 0, this.count);
    if (alignment > 0) this.uploadRange('surfaceRotation', 0, this.count);
    this.planes.scale.setScalar(this.scale);
    this.planes.rotation.set(this.testYaw === null ? this.turnX + .09 * Math.sin(t * .038) : 0,
      this.testYaw === null ? this.turnY + t * .03 : 0, 0);
    this.camera.position.z = this.distance;
    const size = Math.max(0.065, 0.145 / Math.pow(Math.max(1, this.count / 80), 0.10));
    const projectionScale = this.height / (2 * Math.tan(THREE.MathUtils.degToRad(43 / 2)));
    const seedSize = 104 * this.distance / projectionScale / this.scale;
    this.material.uniforms.glyphSize.value = size + (seedSize - size) * this.seedFocus;
    this.material.uniforms.time.value = t;
    this.material.uniforms.distance.value = this.distance;
    this.material.uniforms.scale.value = this.scale;
    this.material.uniforms.alignment.value = alignment;
    this.material.uniforms.closedSurface.value = this.customSurface ? Number(this.customSurface.isClosed())
      : this.program ? 1 : this.skeleton ? Number(this.skeleton.family !== 'mobius')
      : ['condense', 'cube', 'cuboid', 'dango', ...CLOSED_WORD_SURFACES, ...CLOSED_EXPANDED_SURFACES].includes(this.matter.spec.shape) ? 1 : 0;
    this.material.uniforms.rimEnhance.value = this.customSurface?.useRimEnhance?.() ? 1 : 0;
    this.material.uniforms.testPose.value = this.testYaw !== null;
    this.material.uniforms.testYaw.value = this.testYaw ?? 0;
    this.renderer.render(this.scene, this.camera);
  }

  bindOrbit() {
    const canvas = this.renderer.domElement;
    let last: { x: number; y: number } | null = null;
    let travel = 0;
    canvas.addEventListener('pointerdown', event => { last = { x: event.clientX, y: event.clientY }; travel = 0; canvas.setPointerCapture(event.pointerId); });
    canvas.addEventListener('pointermove', event => {
      if (!last) return;
      travel += Math.hypot(event.clientX - last.x, event.clientY - last.y);
      this.turnY += (event.clientX - last.x) * 0.006;
      this.turnX = Math.max(-1.4, Math.min(1.4, this.turnX + (event.clientY - last.y) * 0.006));
      last = { x: event.clientX, y: event.clientY };
    });
    canvas.addEventListener('pointerup', event => {
      if (last && event.pointerType === 'touch' && travel < 8) this.host.dispatchEvent(new Event('open-terminal'));
      last = null;
    });
    canvas.addEventListener('pointercancel', () => { last = null; });
    canvas.addEventListener('wheel', event => {
      event.preventDefault(); this.zoom = Math.max(0.65, Math.min(2.2, this.zoom * Math.exp(event.deltaY * 0.001)));
    }, { passive: false });
  }

  inspect() {
    const points = Array.from(this.positions.slice(0, Math.min(this.count, 5) * 3));
    return { camera: this.distance, renderedScale: this.scale, formation: this.formation,
      glyphSize: this.material.uniforms.glyphSize.value, drawn: this.count, points,
      finite: this.positions.subarray(0, this.count * 3).every(Number.isFinite),
      drawCalls: this.renderer.info.render.calls, triangles: this.renderer.info.render.triangles,
      renderer: 'instanced-planes', testYaw: this.testYaw,
      viewRotation: this.planes.rotation.toArray().slice(0, 3), manualRotation: [this.turnX, this.turnY],
      atlas: { dynamic: this.atlas.dynamic, columns: COLUMNS, rows: this.atlas.rows, kinds: this.atlas.ids.size, pixelBytes: this.atlas.canvas.width * this.atlas.canvas.height * 4 },
      program: this.program ? { spec: this.program.spec, effective: this.program.parts.map(p => ({...p.effective})), adjustments: this.program.adjustments, throughCheck: this.program.throughCheck ?? null, centerlines: this.program.centerlines, bounds: this.program.bounds, scale: this.program.scale } : null,
      rig: inspectCreatureRig(this.matter.spec.shape, this.matter.time), skeleton: this.skeleton ? { ...this.skeleton } : null };
  }
}
