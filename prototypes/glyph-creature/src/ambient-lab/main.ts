import './style.css';
import { Matter } from '../model';
import { INK_NAMES, type Ink } from '../language';
import { GlyphScene } from '../scene';
// @ts-ignore Standalone CPU runtime uses only browser APIs.
import { loadStaticEncoder } from '../task-student-v1/static-runtime/encoder.mjs';
import { BakedSurfaceSampler, loadBakedLibrary } from './baked-surface';
import { SemanticDriftEngine, type ComparisonMode, type DriftSnapshot } from './drift-engine';
import { HybridSurfaceSampler, type EngineMode } from './hybrid-surface';
import { SdfSurfaceSampler } from './sdf-surface';

interface StaticEncoderInstance {
  encode(text: string): {
    vector: Float32Array | null;
    hold: string | null;
    encodeMs: number;
  };
  assetLoadMs?: number;
}

const SAMPLE_PASSAGES: { title: string; ink: Ink; lines: string[] }[] = [
  {
    title: '深海とクラゲの記憶',
    ink: 'cyan',
    lines: [
      '夜の底みたいに静かな青い海を思い浮かべながら書いている。',
      '光の届かない深海で、透明なクラゲがゆらゆらと漂う。',
      '触手が水の流れに合わせて遅れて揺れ、言葉の気配が少しずつ形になる。',
      'やがて大きなクジラの影が遠くを横切り、静かな波紋だけが残った。',
    ],
  },
  {
    title: '静かな塔と星図',
    ink: 'yellow',
    lines: [
      '深夜の机で古い万年筆を走らせていると、窓の向こうに星が見えた。',
      '霧に包まれた五重塔と鳥居のシルエットが、遠い記憶のように浮かぶ。',
      '土星の輪のように規則正しく、けれどどこか寂しい軌道が回る。',
      '夏の夜空に咲いた花火の残響を、手帳の余白にそっと閉じ込めた。',
    ],
  },
  {
    title: '朝の器と森の風',
    ink: 'green',
    lines: [
      '窓辺の花瓶に一輪の桜を挿して、温かい抹茶碗を両手で包む。',
      '湯気がゆっくりと立ち上り、朝の空気の中で柔らかな曲線を描く。',
      '森の奥ではフクロウが眠りにつき、蝶が花びらの上を舞っている。',
      '言葉の粒が積み重なって、名前をつけられない静かな核になった。',
    ],
  },
];

const app = document.querySelector<HTMLDivElement>('#app')!;
app.innerHTML = `
  <main id="scene" tabindex="-1" aria-label="Ambient Association 文字空間"></main>
  <button id="prompt-cue" type="button">Enter で書く · H で Lab</button>
  <button id="lab-toggle" type="button">LAB</button>

  <section id="terminal" aria-label="執筆入力" hidden>
    <div class="terminal-row">
      <span class="terminal-prefix">&gt;</span>
      <textarea id="text-input" rows="2" placeholder="言葉を入力 (Enterで送る / Shift+Enterで改行 / Escで閉じる)"></textarea>
    </div>
    <div class="terminal-meta">
      <div class="terminal-controls">
        <label>色
          <select id="ink-select" class="btn"></select>
        </label>
        <label>×
          <select id="repeat-select" class="btn">
            <option value="1">1</option>
            <option value="8" selected>8</option>
            <option value="24">24</option>
          </select>
        </label>
        <select id="sample-select" class="btn"></select>
        <button id="sample-run" class="btn" type="button">サンプル文章を流す</button>
      </div>
      <div class="terminal-controls">
        <button id="submit-btn" class="btn" type="button">送る ↵</button>
        <button id="close-terminal" class="btn" type="button">×</button>
      </div>
    </div>
    <div id="terminal-status" class="status-line">初期化中...</div>
  </section>

  <aside id="lab-drawer" aria-label="Ambient Lab パネル" hidden>
    <div class="lab-section">
      <div class="lab-title">Engine / 描画方式</div>
      <div class="pill-row" id="engine-pills">
        <button class="btn active" data-engine="hybrid" type="button">Hybrid (SDF⇄360)</button>
        <button class="btn" data-engine="baked" type="button">Baked 360形</button>
        <button class="btn" data-engine="sdf" type="button">SDF メタボール</button>
      </div>
    </div>

    <div class="lab-section">
      <div class="lab-title">Comparison / 比較モード (NEXT_COMPARISON)</div>
      <div class="pill-row" id="mode-pills">
        <button class="btn active" data-mode="association" type="button">A: 曖昧連想</button>
        <button class="btn" data-mode="periodic" type="button">P: 定期変化</button>
        <button class="btn" data-mode="trace" type="button">T: 形固定</button>
      </div>
    </div>

    <div class="lab-section">
      <div class="lab-title">現在の姿 / 360形ライブラリ</div>
      <div class="shape-readout">
        <span id="shape-name" class="shape-name">—</span>
        <span id="shape-cat" class="shape-cat">—</span>
      </div>
      <div class="bar-row">
        <span class="bar-label">結晶化</span>
        <div class="bar-track"><div id="crystal-bar" class="bar-fill" style="width:25%"></div></div>
        <span id="crystal-val">25%</span>
      </div>
      <div class="bar-row">
        <span class="bar-label">遷移の勢い</span>
        <div class="bar-track"><div id="momentum-bar" class="bar-fill" style="width:0%;background:#7ee7ff"></div></div>
        <span id="momentum-val">0%</span>
      </div>
      <div id="drift-reason" class="status-line">準備中</div>
    </div>

    <div class="lab-section">
      <div class="lab-title">気配 (4軸連続ムード)</div>
      <div class="meter-row"><span>静</span><div class="meter-track"><div class="meter-center"></div><div id="mood-energy" class="meter-fill"></div></div><span class="right">動</span></div>
      <div class="meter-row"><span>幾</span><div class="meter-track"><div class="meter-center"></div><div id="mood-organic" class="meter-fill"></div></div><span class="right">有</span></div>
      <div class="meter-row"><span>凝</span><div class="meter-track"><div class="meter-center"></div><div id="mood-expansion" class="meter-fill"></div></div><span class="right">拡</span></div>
      <div class="meter-row"><span>沈</span><div class="meter-track"><div class="meter-center"></div><div id="mood-elevation" class="meter-fill"></div></div><span class="right">浮</span></div>
    </div>

    <div class="lab-section">
      <div class="lab-title">上位3候補 (クリックで固定 / 解除)</div>
      <div id="cand-list" class="cand-list"></div>
    </div>

    <div class="lab-section">
      <div class="lab-title">ローカルファイル監視 (SSE Bridge)</div>
      <div class="terminal-controls">
        <button id="bridge-toggle" class="btn" type="button"><span id="bridge-dot" class="bridge-dot"></span><span id="bridge-label">接続する (127.0.0.1:4231)</span></button>
      </div>
      <div id="bridge-status" class="status-line">任意のテキスト/MDの保存差分を取り込み</div>
    </div>

    <div class="lab-section">
      <div class="lab-title">Controls</div>
      <div class="terminal-controls">
        <button id="pause-btn" class="btn" type="button">止める</button>
        <button id="reset-btn" class="btn" type="button">リセット</button>
        <button id="speed-btn" class="btn" type="button">速度: Fast</button>
        <button id="rim-btn" class="btn active" type="button">輪郭強調: ON</button>
        <button id="unpin-btn" class="btn" type="button">固定解除</button>
      </div>
      <div id="perf-line" class="status-line">glyphs: 1 · library: loading</div>
    </div>
  </aside>
`;

const sceneHost = document.querySelector<HTMLElement>('#scene')!;
const promptCue = document.querySelector<HTMLButtonElement>('#prompt-cue')!;
const labToggle = document.querySelector<HTMLButtonElement>('#lab-toggle')!;
const terminalEl = document.querySelector<HTMLElement>('#terminal')!;
const drawerEl = document.querySelector<HTMLElement>('#lab-drawer')!;
const textInput = document.querySelector<HTMLTextAreaElement>('#text-input')!;
const inkSelect = document.querySelector<HTMLSelectElement>('#ink-select')!;
const repeatSelect = document.querySelector<HTMLSelectElement>('#repeat-select')!;
const sampleSelect = document.querySelector<HTMLSelectElement>('#sample-select')!;
const sampleRunBtn = document.querySelector<HTMLButtonElement>('#sample-run')!;
const submitBtn = document.querySelector<HTMLButtonElement>('#submit-btn')!;
const closeTerminalBtn = document.querySelector<HTMLButtonElement>('#close-terminal')!;
const terminalStatus = document.querySelector<HTMLElement>('#terminal-status')!;
const bridgeDot = document.querySelector<HTMLElement>('#bridge-dot')!;
const bridgeLabel = document.querySelector<HTMLElement>('#bridge-label')!;
const bridgeStatus = document.querySelector<HTMLElement>('#bridge-status')!;
const bridgeToggle = document.querySelector<HTMLButtonElement>('#bridge-toggle')!;
const pauseBtn = document.querySelector<HTMLButtonElement>('#pause-btn')!;
const resetBtn = document.querySelector<HTMLButtonElement>('#reset-btn')!;
const speedBtn = document.querySelector<HTMLButtonElement>('#speed-btn')!;
const rimBtn = document.querySelector<HTMLButtonElement>('#rim-btn')!;
const unpinBtn = document.querySelector<HTMLButtonElement>('#unpin-btn')!;
const perfLine = document.querySelector<HTMLElement>('#perf-line')!;

for (const [key, label] of Object.entries(INK_NAMES)) {
  const opt = document.createElement('option');
  opt.value = key;
  opt.textContent = label;
  inkSelect.appendChild(opt);
}
inkSelect.value = 'cyan';

SAMPLE_PASSAGES.forEach((p, idx) => {
  const opt = document.createElement('option');
  opt.value = String(idx);
  opt.textContent = p.title;
  sampleSelect.appendChild(opt);
});

const matter = new Matter();
const scene = new GlyphScene(sceneHost, matter, {
  maxDrawnGlyphs: 1536,
  dynamicAtlas: true,
  pixelRatio: Math.min(window.devicePixelRatio || 1, 1.5),
});
scene.bindOrbit();
scene.sync();

let encoder: StaticEncoderInstance | null = null;
let drift: SemanticDriftEngine | null = null;
let bakedSampler: BakedSurfaceSampler | null = null;
let sdfSampler: SdfSurfaceSampler | null = null;
let hybridSampler: HybridSurfaceSampler | null = null;

let paused = false;
let fastSpeed = true;
let elapsedTime = 0;
let replayTimer: number | null = null;
let bridgeSource: EventSource | null = null;
let bridgeState: 'disconnected' | 'connected' | 'error' = 'disconnected';
let lastEncodeMs = 0;
let lastFrameMs = 0;
let shapeCount = 0;
let loadMs = 0;

function setTerminalOpen(open: boolean) {
  terminalEl.hidden = !open;
  if (open) textInput.focus();
}

function setDrawerOpen(open: boolean) {
  drawerEl.hidden = !open;
}

function setMeter(id: string, val: number) {
  const el = document.querySelector<HTMLElement>(`#${id}`);
  if (!el) return;
  const clamped = Math.max(-1, Math.min(1, val));
  const half = Math.abs(clamped) * 50;
  el.style.left = clamped >= 0 ? '50%' : `${50 - half}%`;
  el.style.width = `${half}%`;
}

function updateUI() {
  if (!drift || !hybridSampler) return;
  const snap = drift.getSnapshot();
  const meta = drift.shapes[snap.primaryIndex];

  document.querySelector('#shape-name')!.textContent = meta ? meta.nameJa : '—';
  document.querySelector('#shape-cat')!.textContent = meta ? `${meta.category} · ${meta.motionKind ?? 'breathe'} (#${meta.index + 1})` : '';
  const crystalPct = Math.round(snap.crystallization * 100);
  const momPct = Math.round(snap.momentum * 100);
  document.querySelector<HTMLElement>('#crystal-bar')!.style.width = `${crystalPct}%`;
  document.querySelector('#crystal-val')!.textContent = `${crystalPct}%`;
  document.querySelector<HTMLElement>('#momentum-bar')!.style.width = `${momPct}%`;
  document.querySelector('#momentum-val')!.textContent = `${momPct}%`;
  document.querySelector('#drift-reason')!.textContent = snap.lastReason;

  setMeter('mood-energy', snap.mood.energy);
  setMeter('mood-organic', snap.mood.organic);
  setMeter('mood-expansion', snap.mood.expansion);
  setMeter('mood-elevation', snap.mood.elevation);

  const candList = document.querySelector<HTMLElement>('#cand-list')!;
  candList.innerHTML = '';
  for (const cand of snap.topCandidates) {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = `cand-btn${snap.pinnedIndex === cand.index ? ' pinned' : ''}`;
    btn.innerHTML = `<span>${cand.nameJa} <small style="opacity:.6">(${cand.category})</small></span><span>${cand.score.toFixed(2)}</span>`;
    btn.addEventListener('click', () => {
      if (!drift || !hybridSampler) return;
      drift.pinShape(snap.pinnedIndex === cand.index ? null : cand.index);
      const nextSnap = drift.getSnapshot();
      hybridSampler.syncFromDrift(nextSnap, drift.contextVec);
      scene.setCustomSurface(hybridSampler, true);
      updateUI();
    });
    candList.appendChild(btn);
  }

  for (const b of document.querySelectorAll<HTMLButtonElement>('#engine-pills .btn')) {
    b.classList.toggle('active', b.dataset.engine === hybridSampler.getEngineMode());
  }
  for (const b of document.querySelectorAll<HTMLButtonElement>('#mode-pills .btn')) {
    b.classList.toggle('active', b.dataset.mode === snap.mode);
  }

  perfLine.textContent = `glyphs: ${matter.glyphs.length} (drawn ${scene.count}) · ${shapeCount} shapes · enc ${lastEncodeMs.toFixed(2)}ms · frame ${lastFrameMs.toFixed(2)}ms`;
}

function submitText(raw: string, inkOverride?: Ink, repeatOverride?: number) {
  const text = raw.trim();
  if (!text) return;
  const ink = inkOverride ?? (inkSelect.value as Ink);
  const repeat = repeatOverride ?? (Number(repeatSelect.value) || 8);
  const res = matter.add(text, repeat, { ink });
  if (res.added > 0) {
    scene.sync();
  }
  if (encoder && drift && hybridSampler) {
    const encoded = encoder.encode(text.slice(0, 500));
    lastEncodeMs = encoded.encodeMs ?? 0;
    if (encoded.vector) {
      const snap = drift.ingestEmbedding(encoded.vector, elapsedTime);
      hybridSampler.syncFromDrift(snap, drift.contextVec);
      terminalStatus.textContent = `追加: ${res.added}字 → ${drift.shapes[snap.primaryIndex].nameJa} (${snap.lastReason})`;
    } else {
      terminalStatus.textContent = `追加: ${res.added}字 (特徴保留: ${encoded.hold})`;
    }
    updateUI();
  } else {
    terminalStatus.textContent = `追加: ${res.added}字 (モデル読込中)`;
  }
}

function stopReplay() {
  if (replayTimer !== null) {
    window.clearInterval(replayTimer);
    replayTimer = null;
  }
  sampleRunBtn.textContent = 'サンプル文章を流す';
}

function startReplay(passageIdx: number) {
  stopReplay();
  const passage = SAMPLE_PASSAGES[passageIdx] ?? SAMPLE_PASSAGES[0];
  inkSelect.value = passage.ink;
  let lineIdx = 0;
  const pushNext = () => {
    if (lineIdx >= passage.lines.length) {
      stopReplay();
      return;
    }
    submitText(passage.lines[lineIdx], passage.ink, Number(repeatSelect.value) || 8);
    lineIdx++;
  };
  sampleRunBtn.textContent = 'ストリーミング停止';
  pushNext();
  replayTimer = window.setInterval(pushNext, fastSpeed ? 1400 : 3200);
}

function updateBridgeUI(msg?: string) {
  bridgeDot.className = `bridge-dot ${bridgeState === 'connected' ? 'connected' : bridgeState === 'error' ? 'error' : ''}`;
  bridgeLabel.textContent =
    bridgeState === 'connected' ? 'SSE切断 (127.0.0.1:4231)' : '接続する (127.0.0.1:4231)';
  if (msg) bridgeStatus.textContent = msg;
}

function disconnectBridge() {
  if (bridgeSource) {
    bridgeSource.close();
    bridgeSource = null;
  }
  bridgeState = 'disconnected';
  updateBridgeUI('切断済み');
}

function connectBridge(url = 'http://127.0.0.1:4231/events') {
  disconnectBridge();
  try {
    const es = new EventSource(url);
    bridgeSource = es;
    updateBridgeUI('接続中...');
    es.onopen = () => {
      bridgeState = 'connected';
      updateBridgeUI('接続中: 保存差分を待機');
    };
    es.onmessage = (evt) => {
      try {
        const data = JSON.parse(evt.data);
        if (data.type === 'ready') {
          bridgeState = 'connected';
          updateBridgeUI(`監視中: ${data.file}`);
        } else if (data.type === 'delta' && typeof data.text === 'string' && data.text.trim()) {
          submitText(data.text, inkSelect.value as Ink, Number(repeatSelect.value) || 8);
          updateBridgeUI(`受信 (${new Date().toLocaleTimeString()}): +${data.text.trim().slice(0, 24)}`);
        }
      } catch {
        // ignore malformed frame
      }
    };
    es.onerror = () => {
      bridgeState = 'error';
      updateBridgeUI('未接続 (tools/file-watch-bridge.mjs 未起動)');
    };
  } catch {
    bridgeState = 'error';
    updateBridgeUI('EventSource 初期化エラー');
  }
}

// Event wiring
promptCue.addEventListener('click', () => setTerminalOpen(Boolean(terminalEl.hidden)));
labToggle.addEventListener('click', () => setDrawerOpen(Boolean(drawerEl.hidden)));
closeTerminalBtn.addEventListener('click', () => setTerminalOpen(false));
submitBtn.addEventListener('click', () => {
  submitText(textInput.value);
  textInput.value = '';
});

textInput.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    e.preventDefault();
    setTerminalOpen(false);
    return;
  }
  if (e.key === 'Enter' && !e.shiftKey && !e.isComposing) {
    e.preventDefault();
    submitText(textInput.value);
    textInput.value = '';
  }
});

window.addEventListener('keydown', (e) => {
  const activeTag = document.activeElement?.tagName;
  const typing = activeTag === 'TEXTAREA' || activeTag === 'INPUT' || activeTag === 'SELECT';
  if (e.key === 'Escape') {
    setTerminalOpen(false);
    return;
  }
  if (!typing && e.key === 'Enter' && terminalEl.hidden) {
    e.preventDefault();
    setTerminalOpen(true);
    return;
  }
  if (!typing && (e.key === 'h' || e.key === 'H')) {
    e.preventDefault();
    setDrawerOpen(Boolean(drawerEl.hidden));
  }
});

sampleRunBtn.addEventListener('click', () => {
  if (replayTimer !== null) stopReplay();
  else startReplay(Number(sampleSelect.value) || 0);
});

document.querySelector('#engine-pills')!.addEventListener('click', (e) => {
  const target = (e.target as HTMLElement).closest<HTMLButtonElement>('button[data-engine]');
  if (!target || !hybridSampler || !drift) return;
  hybridSampler.setEngineMode(target.dataset.engine as EngineMode);
  hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
  updateUI();
});

document.querySelector('#mode-pills')!.addEventListener('click', (e) => {
  const target = (e.target as HTMLElement).closest<HTMLButtonElement>('button[data-mode]');
  if (!target || !drift || !hybridSampler) return;
  drift.setMode(target.dataset.mode as ComparisonMode, elapsedTime);
  hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
  updateUI();
});

bridgeToggle.addEventListener('click', () => {
  if (bridgeSource) disconnectBridge();
  else connectBridge();
});

pauseBtn.addEventListener('click', () => {
  paused = !paused;
  pauseBtn.textContent = paused ? '再開する' : '止める';
});

resetBtn.addEventListener('click', () => {
  stopReplay();
  matter.reset();
  drift?.reset(elapsedTime);
  sdfSampler?.resetParticles();
  if (drift && hybridSampler) {
    hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
    scene.reset();
    scene.setCustomSurface(hybridSampler, false);
  } else {
    scene.reset();
  }
  terminalStatus.textContent = 'リセットしました';
  updateUI();
});

speedBtn.addEventListener('click', () => {
  fastSpeed = !fastSpeed;
  speedBtn.textContent = fastSpeed ? '速度: Fast' : '速度: Ambient';
  drift?.setCooldown(fastSpeed ? 2.5 : 8.0);
  drift?.setPeriodicInterval(fastSpeed ? 5.0 : 18.0);
});

unpinBtn.addEventListener('click', () => {
  if (!drift || !hybridSampler) return;
  drift.pinShape(null);
  hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
  updateUI();
});

rimBtn.addEventListener('click', () => {
  if (!hybridSampler) return;
  const next = !hybridSampler.useRimEnhance();
  hybridSampler.setRimEnhance(next);
  rimBtn.textContent = next ? '輪郭強調: ON' : '輪郭強調: OFF';
  rimBtn.classList.toggle('active', next);
});

// 30fps calm render loop
let lastRaf = performance.now();
let accum = 0;
let lastPeriodicCheck = 0;
const STEP_INTERVAL = 1 / 30;

function tick(now: number) {
  requestAnimationFrame(tick);
  const rawDt = Math.min(0.1, (now - lastRaf) / 1000);
  lastRaf = now;
  if (paused) return;

  accum += rawDt;
  if (accum < STEP_INTERVAL) return;
  const dt = accum;
  accum = 0;

  elapsedTime += dt;
  matter.time += dt;

  if (drift && hybridSampler && elapsedTime - lastPeriodicCheck >= 0.5) {
    lastPeriodicCheck = elapsedTime;
    const prevIdx = drift.getSnapshot().primaryIndex;
    const snap = drift.tick(elapsedTime);
    if (snap.primaryIndex !== prevIdx) {
      hybridSampler.syncFromDrift(snap, drift.contextVec);
      updateUI();
    }
  }

  const t0 = performance.now();
  scene.render(dt);
  lastFrameMs = performance.now() - t0;
}
requestAnimationFrame(tick);

async function init() {
  const started = performance.now();
  try {
    const [library, loadedEncoder] = await Promise.all([
      loadBakedLibrary('./ambient-lab'),
      loadStaticEncoder() as Promise<StaticEncoderInstance>,
    ]);
    loadMs = performance.now() - started;
    encoder = loadedEncoder;
    shapeCount = library.catalog.shapeCount;

    drift = new SemanticDriftEngine(
      library.catalog.shapes,
      library.embeddingsInt8,
      library.catalog.moodAxes,
      library.catalog.embeddingDims,
      { cooldownSeconds: 2.5, periodicIntervalSeconds: 5.0 },
    );
    bakedSampler = new BakedSurfaceSampler(library);
    sdfSampler = new SdfSurfaceSampler(drift.getSnapshot().mood);
    hybridSampler = new HybridSurfaceSampler(bakedSampler, sdfSampler);
    hybridSampler.syncFromDrift(drift.getSnapshot(), null);
    scene.setCustomSurface(hybridSampler, true);

    terminalStatus.textContent = `準備完了: ${shapeCount}形 + 静的日本語特徴 (${loadMs.toFixed(0)}ms)`;
    updateUI();
  } catch (err) {
    terminalStatus.textContent = `読込エラー: ${String(err)}`;
    console.error(err);
  }
}

void init();

// Read/test handle for automated verification
(window as unknown as Record<string, unknown>).__ambientLab = {
  getState: () => ({
    ready: Boolean(drift && hybridSampler && encoder),
    glyphCount: matter.glyphs.length,
    drawnCount: scene.count,
    shapeCount,
    loadMs,
    lastEncodeMs,
    lastFrameMs,
    engine: hybridSampler?.getEngineMode() ?? null,
    rimEnhance: hybridSampler?.useRimEnhance() ?? null,
    blendFactor: hybridSampler?.getBlendFactor() ?? null,
    bridgeState,
    snapshot: drift?.getSnapshot() ?? null,
    currentShape: drift ? drift.shapes[drift.getSnapshot().primaryIndex] : null,
  }),
  submitText: (text: string, ink?: Ink, repeat = 12) => submitText(text, ink, repeat),
  setEngine: (mode: EngineMode) => {
    if (!hybridSampler || !drift) return;
    hybridSampler.setEngineMode(mode);
    hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
    updateUI();
  },
  setMode: (mode: ComparisonMode) => {
    if (!drift || !hybridSampler) return;
    drift.setMode(mode, elapsedTime);
    hybridSampler.syncFromDrift(drift.getSnapshot(), drift.contextVec);
    updateUI();
  },
  setRimEnhance: (enabled: boolean) => {
    if (!hybridSampler) return;
    hybridSampler.setRimEnhance(enabled);
    rimBtn.textContent = enabled ? '輪郭強調: ON' : '輪郭強調: OFF';
    rimBtn.classList.toggle('active', enabled);
  },
  connectBridge: (url?: string) => connectBridge(url),
  startReplay: (idx = 0) => startReplay(idx),
  stopReplay: () => stopReplay(),
  openDrawer: (open = true) => setDrawerOpen(open),
  openTerminal: (open = true) => setTerminalOpen(open),
};
