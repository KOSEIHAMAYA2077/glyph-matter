import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_FILE = path.resolve(__dirname, '../../../scratchpad.md');
const DEFAULT_PORT = 4231;

/**
 * Compute newly inserted substring between prevText and nextText.
 * Returns "" on pure deletion or identical content.
 */
export function computeTextDelta(prevText, nextText) {
  if (typeof prevText !== 'string' || typeof nextText !== 'string') return '';
  if (prevText === nextText) return '';
  if (nextText.startsWith(prevText)) {
    return nextText.slice(prevText.length);
  }
  const prevLen = prevText.length;
  const nextLen = nextText.length;
  const minLen = Math.min(prevLen, nextLen);

  let prefix = 0;
  while (prefix < minLen && prevText.charCodeAt(prefix) === nextText.charCodeAt(prefix)) {
    prefix++;
  }

  let suffix = 0;
  const maxSuffix = minLen - prefix;
  while (
    suffix < maxSuffix &&
    prevText.charCodeAt(prevLen - 1 - suffix) === nextText.charCodeAt(nextLen - 1 - suffix)
  ) {
    suffix++;
  }

  const inserted = nextText.slice(prefix, nextLen - suffix);
  return inserted;
}

function parseArgs(argv) {
  let file = DEFAULT_FILE;
  let port = DEFAULT_PORT;
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--file' && argv[i + 1]) {
      file = path.resolve(argv[++i]);
    } else if (argv[i] === '--port' && argv[i + 1]) {
      const parsed = Number(argv[++i]);
      if (Number.isInteger(parsed) && parsed > 0 && parsed < 65536) port = parsed;
    }
  }
  return { file, port };
}

export function startBridge({ file = DEFAULT_FILE, port = DEFAULT_PORT } = {}) {
  const dir = path.dirname(file);
  const baseName = path.basename(file);
  fs.mkdirSync(dir, { recursive: true });
  if (!fs.existsSync(file)) {
    fs.writeFileSync(
      file,
      '<!-- Glyph Matter Scratchpad: ここに書いた文章の差分だけがリアルタイムに小窓へ流れます -->\n\n',
      'utf8',
    );
  }

  let prevText = fs.readFileSync(file, 'utf8');
  let lastMtimeMs = fs.statSync(file).mtimeMs;
  const clients = new Set();

  function broadcast(payload) {
    const frame = `data: ${JSON.stringify(payload)}\n\n`;
    for (const res of clients) {
      try {
        res.write(frame);
      } catch {
        clients.delete(res);
      }
    }
  }

  let timer = null;
  function checkFile() {
    timer = null;
    let nextText;
    try {
      const stat = fs.statSync(file);
      lastMtimeMs = stat.mtimeMs;
      nextText = fs.readFileSync(file, 'utf8');
    } catch {
      return;
    }
    const delta = computeTextDelta(prevText, nextText);
    prevText = nextText;
    const trimmed = delta.trim();
    if (trimmed.length > 0) {
      broadcast({
        type: 'delta',
        text: delta,
        file,
        at: Date.now(),
      });
    }
  }

  function scheduleCheck() {
    if (timer) clearTimeout(timer);
    timer = setTimeout(checkFile, 150);
  }

  // Watch parent directory so atomic editor saves (write temp + rename) are never missed.
  const watcher = fs.watch(dir, (_eventType, filename) => {
    if (!filename || filename === baseName) {
      scheduleCheck();
    }
  });

  const pollInterval = setInterval(() => {
    try {
      const stat = fs.statSync(file);
      if (stat.mtimeMs !== lastMtimeMs) {
        scheduleCheck();
      }
    } catch {
      // ignore transient atomic save gap
    }
  }, 450);

  const heartbeat = setInterval(() => {
    for (const res of clients) {
      try {
        res.write(': keepalive\n\n');
      } catch {
        clients.delete(res);
      }
    }
  }, 15_000);

  const server = http.createServer((req, res) => {
    const corsHeaders = {
      'Access-Control-Allow-Origin': '*',
      'Access-Control-Allow-Methods': 'GET, OPTIONS',
      'Access-Control-Allow-Headers': 'Content-Type',
    };

    if (req.method === 'OPTIONS') {
      res.writeHead(204, corsHeaders);
      res.end();
      return;
    }

    const url = new URL(req.url || '/', `http://127.0.0.1:${port}`);
    if (url.pathname === '/health') {
      res.writeHead(200, { ...corsHeaders, 'Content-Type': 'application/json; charset=utf-8' });
      res.end(JSON.stringify({ ok: true, file, clients: clients.size }));
      return;
    }

    if (url.pathname === '/events') {
      res.writeHead(200, {
        ...corsHeaders,
        'Content-Type': 'text/event-stream; charset=utf-8',
        'Cache-Control': 'no-cache, no-transform',
        Connection: 'keep-alive',
      });
      res.write(`data: ${JSON.stringify({ type: 'ready', file, at: Date.now() })}\n\n`);
      clients.add(res);
      req.on('close', () => {
        clients.delete(res);
      });
      return;
    }

    res.writeHead(404, { ...corsHeaders, 'Content-Type': 'text/plain; charset=utf-8' });
    res.end('Not Found');
  });

  server.listen(port, '127.0.0.1', () => {
    console.log(`[file-watch-bridge] watching ${file} -> http://127.0.0.1:${port}/events`);
  });

  return {
    server,
    close() {
      watcher.close();
      clearInterval(pollInterval);
      clearInterval(heartbeat);
      if (timer) clearTimeout(timer);
      for (const res of clients) res.end();
      clients.clear();
      server.close();
    },
  };
}

const isMain = process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href;
if (isMain) {
  const args = parseArgs(process.argv.slice(2));
  startBridge(args);
}
