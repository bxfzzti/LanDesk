#!/usr/bin/env node
/**
 * Deterministic 9:16 Retina (1080x1920 @ 30fps) headless Chrome CDP -> FFmpeg renderer.
 * Reads build/video/timeline.json and build/video/master_audio.m4a,
 * writes site/promo.mp4, site/promo-poster.jpg, and dist/LanDesk-intro-9x16.mp4.
 */

import fs from 'node:fs';
import path from 'node:path';
import net from 'node:net';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT_DIR = path.dirname(__dirname);

const TIMELINE_PATH = path.join(ROOT_DIR, 'build', 'video', 'timeline.json');
const SCENE_HTML_PATH = path.join(ROOT_DIR, 'video', 'scene.html');
const OUT_SITE_MP4 = path.join(ROOT_DIR, 'site', 'promo.mp4');
const OUT_SITE_POSTER = path.join(ROOT_DIR, 'site', 'promo-poster.jpg');
const OUT_DIST_MP4 = path.join(ROOT_DIR, 'dist', 'LanDesk-intro-9x16.mp4');
const CHROME_BIN = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';

function getFreePort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.unref();
    srv.on('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

function httpGetJson(url) {
  return new Promise((resolve, reject) => {
    http.get(url, (res) => {
      let body = '';
      res.on('data', (chunk) => { body += chunk; });
      res.on('end', () => {
        try {
          resolve(JSON.parse(body));
        } catch (err) {
          reject(err);
        }
      });
    }).on('error', reject);
  });
}

async function waitForPageWsUrl(port, timeoutMs = 15000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const targets = await httpGetJson(`http://127.0.0.1:${port}/json/list`);
      const page = targets.find((t) => t.type === 'page' && t.webSocketDebuggerUrl);
      if (page) return page.webSocketDebuggerUrl;
    } catch {
      // Retry until Chrome DevTools endpoint listens
    }
    await new Promise((r) => setTimeout(r, 150));
  }
  throw new Error('Timed out waiting for Chrome DevTools target');
}

class CDPClient {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.nextId = 1;
    this.pending = new Map();
    this.events = new Map();
  }

  async connect() {
    this.ws = new WebSocket(this.wsUrl);
    await new Promise((resolve, reject) => {
      this.ws.addEventListener('open', resolve, { once: true });
      this.ws.addEventListener('error', (e) => reject(e.error || new Error('WebSocket error')), { once: true });
    });
    this.ws.addEventListener('message', async (ev) => {
      const raw = typeof ev.data === 'string' ? ev.data : await ev.data.text();
      const msg = JSON.parse(raw);
      if (msg.id) {
        const entry = this.pending.get(msg.id);
        if (entry) {
          this.pending.delete(msg.id);
          if (msg.error) entry.reject(new Error(`${entry.method}: ${msg.error.message}`));
          else entry.resolve(msg.result);
        }
      } else if (msg.method) {
        const handlers = this.events.get(msg.method);
        if (handlers) {
          for (const fn of handlers) fn(msg.params || {});
        }
      }
    });
  }

  send(method, params = {}) {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  once(eventMethod, timeoutMs = 15000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        remove();
        reject(new Error(`Timed out waiting for CDP event ${eventMethod}`));
      }, timeoutMs);
      const handler = (params) => {
        clearTimeout(timer);
        remove();
        resolve(params);
      };
      const remove = () => {
        const list = this.events.get(eventMethod);
        if (list) list.delete(handler);
      };
      if (!this.events.has(eventMethod)) this.events.set(eventMethod, new Set());
      this.events.get(eventMethod).add(handler);
    });
  }

  close() {
    if (this.ws) {
      try { this.ws.close(); } catch {}
    }
  }
}

function writeChunk(stream, buf) {
  return new Promise((resolve, reject) => {
    const ok = stream.write(buf);
    if (ok) {
      resolve();
    } else {
      const onDrain = () => { cleanup(); resolve(); };
      const onErr = (err) => { cleanup(); reject(err); };
      const cleanup = () => {
        stream.off('drain', onDrain);
        stream.off('error', onErr);
      };
      stream.once('drain', onDrain);
      stream.once('error', onErr);
    }
  });
}

function runFfmpegSyncArgs(args) {
  return new Promise((resolve, reject) => {
    const proc = spawn('ffmpeg', args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let stderr = '';
    proc.stderr.on('data', (d) => { stderr += d.toString(); });
    proc.on('exit', (code) => {
      if (code === 0) resolve();
      else reject(new Error(`ffmpeg exited ${code}: ${stderr.slice(-500)}`));
    });
  });
}

async function main() {
  if (!fs.existsSync(TIMELINE_PATH)) {
    throw new Error(`Missing timeline: ${TIMELINE_PATH}. Run python3 video/make_audio.py first.`);
  }
  if (!fs.existsSync(CHROME_BIN)) {
    throw new Error(`Missing Chrome at ${CHROME_BIN}`);
  }

  const timeline = JSON.parse(fs.readFileSync(TIMELINE_PATH, 'utf8'));
  const fps = timeline.fps || 30;
  const totalFrames = timeline.totalFrames;
  const audioFile = timeline.audioFile;

  fs.mkdirSync(path.dirname(OUT_SITE_MP4), { recursive: true });
  fs.mkdirSync(path.dirname(OUT_DIST_MP4), { recursive: true });

  const port = await getFreePort();
  const userDataDir = `/tmp/landesk-video-chrome-${process.pid}`;
  fs.mkdirSync(userDataDir, { recursive: true });

  const chromeArgs = [
    '--headless=new',
    `--remote-debugging-port=${port}`,
    `--user-data-dir=${userDataDir}`,
    '--no-first-run',
    '--no-default-browser-check',
    '--hide-scrollbars',
    '--disable-gpu-sandbox',
    '--disable-background-timer-throttling',
    '--disable-renderer-backgrounding',
    '--window-size=540,960',
    'about:blank',
  ];

  console.log(`1. Launching headless Chrome on CDP port ${port}...`);
  const chromeProc = spawn(CHROME_BIN, chromeArgs, { stdio: ['ignore', 'pipe', 'pipe'] });

  let cdp = null;
  let ff = null;
  try {
    const wsUrl = await waitForPageWsUrl(port);
    cdp = new CDPClient(wsUrl);
    await cdp.connect();

    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');
    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width: 540,
      height: 960,
      deviceScaleFactor: 2,
      mobile: false,
      screenWidth: 540,
      screenHeight: 960,
    });

    const loaded = cdp.once('Page.loadEventFired');
    await cdp.send('Page.navigate', { url: pathToFileURL(SCENE_HTML_PATH).href });
    await loaded;

    await cdp.send('Runtime.evaluate', {
      expression: 'document.fonts.ready',
      awaitPromise: true,
    });

    await cdp.send('Runtime.evaluate', {
      expression: `window.setTimeline(${JSON.stringify(timeline)}); window.seekTo(0);`,
    });

    console.log(`2. Rendering ${totalFrames} Retina frames (1080x1920 @ ${fps}fps)...`);
    const ffArgs = [
      '-y',
      '-f', 'image2pipe',
      '-vcodec', 'png',
      '-r', String(fps),
      '-i', '-',
      '-i', audioFile,
      '-c:v', 'libx264',
      '-preset', 'medium',
      '-crf', '22',
      '-pix_fmt', 'yuv420p',
      '-profile:v', 'high',
      '-level', '4.1',
      '-c:a', 'copy',
      '-movflags', '+faststart',
      '-shortest',
      OUT_SITE_MP4,
    ];
    ff = spawn('ffmpeg', ffArgs, { stdio: ['pipe', 'ignore', 'pipe'] });
    let ffStderr = '';
    ff.stderr.on('data', (d) => { ffStderr += d.toString(); });

    const startTime = Date.now();
    for (let f = 0; f < totalFrames; f++) {
      const t = f / fps;
      await cdp.send('Runtime.evaluate', {
        expression: `window.seekTo(${t.toFixed(4)})`,
      });
      // Wait 1 rAF so layout/paint settles cleanly
      await cdp.send('Runtime.evaluate', {
        expression: 'new Promise(r => requestAnimationFrame(() => r()))',
        awaitPromise: true,
      });
      const shot = await cdp.send('Page.captureScreenshot', { format: 'png' });
      const pngBuf = Buffer.from(shot.data, 'base64');
      await writeChunk(ff.stdin, pngBuf);

      if ((f + 1) % 150 === 0 || f === totalFrames - 1) {
        const pct = (((f + 1) / totalFrames) * 100).toFixed(1);
        const elapsed = ((Date.now() - startTime) / 1000).toFixed(1);
        console.log(`   Frame ${f + 1}/${totalFrames} (${pct}%) - ${elapsed}s elapsed`);
      }
    }

    ff.stdin.end();
    await new Promise((resolve, reject) => {
      ff.on('exit', (code) => {
        if (code === 0) resolve();
        else reject(new Error(`ffmpeg exited ${code}: ${ffStderr.slice(-800)}`));
      });
    });

    const scene2 = timeline.scenes[1] || timeline.scenes[0];
    const posterTime = (scene2.start + 1.9).toFixed(2);
    console.log(`3. Generating poster image at ${posterTime}s -> ${OUT_SITE_POSTER}`);
    await runFfmpegSyncArgs([
      '-y',
      '-ss', String(posterTime),
      '-i', OUT_SITE_MP4,
      '-frames:v', '1',
      '-q:v', '2',
      OUT_SITE_POSTER,
    ]);

    fs.copyFileSync(OUT_SITE_MP4, OUT_DIST_MP4);
    const sizeMb = (fs.statSync(OUT_SITE_MP4).size / (1024 * 1024)).toFixed(2);
    console.log(`4. Done! Video size: ${sizeMb} MB -> ${OUT_SITE_MP4} & ${OUT_DIST_MP4}`);
  } finally {
    if (cdp) cdp.close();
    if (chromeProc && !chromeProc.killed) {
      chromeProc.kill('SIGTERM');
    }
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
