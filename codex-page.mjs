import http from 'node:http';
import { createInterface } from 'node:readline';
import { pathToFileURL } from 'node:url';
import { installQuotaBar, quotaView } from './quota-bar.mjs';
import { SessionUsage } from './session-usage.mjs';

// 仅处理商店客户端内部页面。浏览器标签、网页、开发工具和 iframe 都不接收数据。
export function isShell(url) {
  return typeof url === 'string' && /^app:\/\/-\/(?:index\.html)?(?:[?#].*)?$/.test(url);
}
export function targets(items) {
  return items.filter(p => p.type === 'page' && isShell(p.url) && /^[a-f0-9]{16,64}$/i.test(p.id));
}
function listPages(port) {
  return new Promise((resolve, reject) => {
    const req = http.get({ hostname:'127.0.0.1', port, path:'/json/list', agent:false }, res => {
      let body = '';
      res.setEncoding('utf8');
      res.on('data', chunk => {
        body += chunk;
        if (body.length > 2_000_000) req.destroy(new Error('size'));
      });
      res.on('error', reject);
      res.on('end', () => {
        try { resolve(targets(JSON.parse(body))); } catch (err) { reject(err); }
      });
    });
    req.setTimeout(2500, () => req.destroy(new Error('timeout')));
    req.on('error', reject);
  });
}

// 不使用目标返回的 WebSocket 地址，也不提供任意脚本或远程指令入口。
function connect(port, id) {
  const ws = new WebSocket('ws://127.0.0.1:' + port + '/devtools/page/' + id);
  let sequence = 0;
  const pending = new Map();
  const opened = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('timeout')), 3500);
    ws.onopen = () => { clearTimeout(timer); resolve(); };
    ws.onerror = () => { clearTimeout(timer); reject(new Error('socket')); };
  });
  ws.onclose = () => {
    for (const fn of pending.values()) fn({ error:true });
    pending.clear();
  };
  ws.onmessage = event => {
    let message;
    try { message = JSON.parse(event.data); } catch { ws.close(); return; }
    if (!message) return;
    pending.get(message.id)?.(message);
  };
  return {
    close: () => ws.close(),
    async send(method, params = {}) {
      await opened;
      if (ws.readyState !== WebSocket.OPEN) throw new Error('closed');
      const id = ++sequence;
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => { pending.delete(id); reject(new Error('timeout')); }, 3500);
        pending.set(id, msg => {
          clearTimeout(timer);
          pending.delete(id);
          if (msg.error || msg.result?.exceptionDetails) reject(new Error('page'));
          else resolve(msg.result);
        });
        ws.send(JSON.stringify({ method, params, id }));
      });
    },
  };
}

export function bindQuota(channel, usage = new SessionUsage()) {
  let contextId, previous, lastPaint = 0, missingMs = 0, statsState = 'unbound';
  async function run(expression) {
    const response = await channel.send('Runtime.evaluate', { contextId, expression, returnByValue:true });
    return response.result.value;
  }
  return {
    get missingMs() { return missingMs; },
    get statsState() { return statsState; },
    async tick(view, standby = false) {
      if (!contextId) {
        const {frameTree:{frame}} = await channel.send('Page.getFrameTree');
        if (!isShell(frame.url)) throw new Error('wrong page');
        const world = await channel.send('Page.createIsolatedWorld', {frameId:frame.id, worldName:'GPTBubble.Quota'});
        contextId = world.executionContextId;
        if (!Number.isInteger(contextId)) throw new Error('context');
        await run('if (location.protocol==="app:" && location.host==="-" && ["/","/index.html"].includes(location.pathname)) (' +
          installQuotaBar.toString() + ')(' + Boolean(standby) + ', 6000)');
      }
      const repaint = view !== previous || Date.now() - lastPaint >= 30000;
      const key = await run('globalThis.__gptBubbleBar?.sessionKey?.()');
      const snapshot = usage.snapshot(key);
      const report = await run('(()=>{const status=globalThis.__gptBubbleBar?.tick(' + (repaint ? JSON.stringify(view ?? null) : 'null') + ',' + Boolean(standby) + ',' + JSON.stringify(snapshot) + ');return {status,visible:globalThis.__gptBubbleBar?.statsVisible?.()}})()');
      const status = report?.status;
      statsState = report?.visible ? 'ready' : !key ? 'unbound' :
        !snapshot?.stats ? 'pending' : !snapshot.stats.context ? 'no-context' : 'hidden';
      if (!status) throw new Error('expired');
      if (repaint) { previous = view; lastPaint = Date.now(); }
      missingMs = status.missingMs ?? 0;
      return typeof status === 'string' ? status : 'waiting';
    },
    async close() {
      try { if (contextId) await run('globalThis.__gptBubbleBar?.dispose()'); }
      catch {} finally { channel.close(); }
    },
  };
}

// Prepare WPF offscreen. Before showing it, confirm the DOM slot is hidden.
const fallbackMs = 5000;
const prepareMs = 2000;
export function displayHandoff(enabled) {
  let missingSince, phase = 'inline';
  return {
    get standby() { return phase !== 'inline'; },
    resume() {
      if (phase !== 'resuming') return;
      phase = 'inline';
      missingSince = undefined;
    },
    delay(now) {
      if (phase === 'resuming') return 200;
      if (phase === 'standby') return 500;
      if (!enabled || missingSince === undefined) return 1000;
      const elapsed = now - missingSince;
      return Math.max(0, Math.min(500, (elapsed < prepareMs ? prepareMs : fallbackMs) - elapsed));
    },
    status(mounted, ready, now, missingMs = 0) {
      // Once WPF is closing, keep the same status until its acknowledgment.
      // Otherwise a disappearing toolbar can enqueue a second fallback behind
      // resume. The next visible poll starts a fresh grace period if needed.
      if (phase === 'resuming') return 'resume';
      if (phase === 'standby') {
        if (!mounted || !ready) return 'fallback';
        phase = 'resuming';
        return 'resume';
      }
      if (mounted) {
        missingSince = undefined;
        return ready ? 'ready' : 'mounted';
      }
      missingSince ??= now - Math.min(1000, Math.max(0, missingMs));
      if (enabled && now - missingSince >= fallbackMs) phase = 'standby';
      if (enabled && now - missingSince >= prepareMs) return 'prepare';
      return 'waiting';
    },
  };
}

async function main(port, allowBubble) {
  if (!Number.isInteger(port) || port < 1024 || port > 65535 || !globalThis.WebSocket) throw new Error('invalid runtime');
  const sessions = new Map();
  const display = displayHandoff(allowBubble);
  let view, stopping = false, lastStatus, lastList = 0, nextRefresh = 0;
  const input = createInterface({ input:process.stdin });
  input.on('line', line => {
    try {
      const event = JSON.parse(line);
      if (event.kind === 'resume') display.resume();
      if (event.kind === 'usage') view = quotaView(event.data) ?? { error:true };
      if (event.kind === 'error' && !view) view = { error:true };
    } catch { if (!view) view = { error:true }; }
  });
  input.once('close', () => { stopping = true; });
  let failures = 0, confirmHidden = false, lastStats, lastHeartbeat = 0;
  try {
    while (!stopping) {
      if (!confirmHidden && (Date.now() - lastList >= 3500 || !sessions.size)) {
        lastList = Date.now();
        try {
          const pages = await listPages(port);
          failures = 0;
          for (const [id, session] of sessions) {
            if (!pages.some(p => p.id === id)) { sessions.delete(id); await session.close(); }
          }
          for (const {id} of pages) {
            if (!sessions.has(id)) sessions.set(id, bindQuota(connect(port, id)));
          }
        } catch { if (++failures >= 4) throw new Error('disconnected'); }
      }
      confirmHidden = false;
      const hidden = display.standby;
      const states = await Promise.all([...sessions].map(async ([id,session]) => {
        try { return await session.tick(view, hidden); }
        catch { sessions.delete(id); await session.close(); return 'waiting'; }
      }));
      if (states.includes('exit')) { console.log('exit'); stopping = true; break; }
      if (states.includes('refresh') && Date.now() >= nextRefresh) {
        console.log('refresh');
        nextRefresh = Date.now()+1500;
      }
      // A resume acknowledgment can arrive while an invisible tick is pending.
      // Only a visible tick is allowed to report the page as ready.
      if (hidden && !display.standby) continue;
      const missingMs = sessions.size ? Math.min(...[...sessions.values()].map(s => s.missingMs)) : 0;
      const status = display.status(states.includes('mounted'), !!view?.windows, performance.now(), missingMs);
      // Do the hidden confirmation immediately instead of waiting another poll.
      if (!hidden && display.standby) { confirmHidden = true; continue; }
      if (status !== lastStatus) { console.log(status); lastStatus = status; }
      const available = [...sessions.values()].map(s => s.statsState);
      const stats = status === 'ready' && ['ready','hidden','no-context','pending','unbound'].find(s => available.includes(s));
      if (stats && stats !== lastStats) console.log('stats-' + stats);
      lastStats = stats;
      if (performance.now() - lastHeartbeat >= 5000) {
        console.log('heartbeat');
        lastHeartbeat = performance.now();
      }
      const delay = display.standby && !sessions.size ? 1000 : display.delay(performance.now());
      await new Promise(resolve => setTimeout(resolve, delay));
    }
  } finally {
    input.close();
    await Promise.all([...sessions.values()].map(s => s.close()));
  }
}
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main(Number(process.argv[2]), process.argv[3] === '--bubble').then(() => process.exit(0), () => process.exit(1));
}
