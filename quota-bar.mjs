// 只把显示所需的字段送进页面。保留现有主额度、余额和重置次数的规则。
export function quotaView(data) {
  const bucket = data?.rateLimitsByLimitId?.codex ?? data?.rateLimits;
  const windows = [bucket?.primary, bucket?.secondary]
    .filter(w => w && Number.isFinite(w.usedPercent))
    .map(w => ({
      minutes: Number(w.windowDurationMins) || 0,
      left: Math.min(100, Math.max(0, 100 - w.usedPercent)),
      reset: Number(w.resetsAt) || 0,
    }));
  if (!windows.length) return null;
  const credits = bucket.credits;
  const raw = String(credits?.balance ?? '').trim();
  const balance = /^\d+(?:\.\d+)?$/.test(raw) && Number.isFinite(Number(raw)) ? Number(raw) : null;
  // The compact bar switches to a rounded balance only when a limit is exhausted.
  // The detail panel always reports the independent credit balance.
  const rounded = balance === null ? null : Math.round(balance).toLocaleString('en-US');
  const resets = data.rateLimitResetCredits;
  return {
    windows,
    available: credits?.unlimited === true ? '不限量' : rounded,
    balance: windows.some(w => !w.left) && !credits?.unlimited ? rounded : null,
    count: Math.max(0, Math.trunc(Number(resets?.availableCount)) || 0),
    expires: (resets?.credits ?? []).filter(c => !c.status || c.status === 'available')
      .map(c => Number(c.expiresAt)).filter(Number.isFinite).sort((a, b) => a - b),
  };
}

// 这个函数运行在单独的脚本上下文中，不依赖应用的 React、IPC 或账号状态。
export function installQuotaBar(standby = false, leaseMs = 0) {
  const key = '__gptBubbleBar';
  globalThis[key]?.dispose();
  const attr = 'data-gptbubble-quota';
  // 空白区域交给原生标题栏拖动，只有额度条本身响应指针。
  const slot = document.createElement('div');
  slot.setAttribute('data-gptbubble-slot', '');
  slot.style.cssText = 'display:flex;align-items:center;align-self:stretch;flex:1 1 224px;min-width:0;pointer-events:none;direction:ltr';
  if (standby) slot.style.visibility = 'hidden';
  const bar = document.createElement('div');
  bar.setAttribute(attr, 'v5');
  bar.style.cssText = 'display:flex;align-items:center;position:static;flex:none;min-width:0;max-width:100%;container-type:inline-size;pointer-events:auto;-webkit-app-region:no-drag';
  slot.append(bar);
  const root = bar.attachShadow({ mode: 'open' });
  const sheet = new CSSStyleSheet();
  sheet.replaceSync(`
    :host {
      --quota-ink:var(--color-text,CanvasText);
      --quota-muted:var(--color-text-secondary,color-mix(in srgb,var(--quota-ink) 70%,transparent));
      --quota-line:var(--color-border,color-mix(in srgb,var(--quota-ink) 9%,transparent));
      --quota-hover:var(--color-background-primary-soft-hover,color-mix(in srgb,var(--quota-ink) 6%,transparent));
      --quota-radius:var(--radius-md,8px);
      font-family:var(--font-sans,inherit);
    }
    * { box-sizing:border-box }
    button { color:inherit; background:transparent; border:0; padding:0; font:inherit; cursor:pointer; -webkit-app-region:no-drag }
    button:focus-visible { outline:2px solid var(--color-text-accent,Highlight); outline-offset:1px }
    [data-tone="normal"] { --tone:var(--color-green,#04b84c) }
    [data-tone="low"] { --tone:var(--color-orange,#f79121) }
    [data-tone="critical"] { --tone:var(--color-red,#fa423e) }
    [data-tone="unknown"] { --tone:#92969e }
    .meter { position:relative; isolation:isolate; display:flex; align-items:center; gap:5px;
      height:24px; padding:0 5px 0 11px; flex:1; min-width:0; border-radius:var(--quota-radius);
      box-shadow:inset 0 0 0 1px var(--quota-line); background:var(--quota-hover);
      color:var(--quota-ink); font-size:var(--text-xs,12px); line-height:1; font-weight:400;
      font-variant-numeric:tabular-nums; white-space:nowrap; user-select:none; overflow:hidden }
    .meter:hover { box-shadow:inset 0 0 0 1px var(--color-border-strong,var(--quota-muted)) }
    .context { display:flex; align-items:center; justify-content:center; gap:6px; flex:none;
      height:24px; width:64px; margin-left:6px; color:var(--quota-muted);
      font-size:var(--text-xs,12px); font-weight:500; font-variant-numeric:tabular-nums;
      border-radius:var(--quota-radius); user-select:none }
    .context:hover { color:var(--quota-ink); background:var(--quota-hover) }
    .context[hidden] { display:none }
    .ring { width:14px; height:14px; border-radius:50%;
      background:conic-gradient(var(--accent,var(--quota-muted)) var(--used),var(--quota-line) 0);
      mask:radial-gradient(circle,transparent 4.5px, black 5px) }
    .context[data-tone] .ring { --accent:var(--tone) }
    .session { padding:0 0 3px }
    .session .row { font-weight:400; padding-top:5px }
    .session .row span:last-child { color:var(--quota-ink); font-weight:500 }
    .session .session-head { font-weight:600; padding-top:7px }
    .session .note { padding-bottom:0 }
    .compressions { margin-top:4px }
    .compressions summary.row { display:flex; align-items:center; gap:7px; padding-block:5px;
      list-style:none; cursor:pointer; border-radius:var(--quota-radius); user-select:none }
    .compressions summary:hover { background:var(--quota-hover) }
    .compressions summary span:last-of-type { margin-left:auto; color:var(--quota-muted) }
    .compressions summary::after { content:""; width:5px; height:5px; margin:0 2px 2px 0;
      border:solid var(--quota-muted); border-width:0 1px 1px 0; transform:rotate(45deg) }
    .compressions[open] summary::after { transform:rotate(225deg); margin-bottom:-3px }
    .compression-list { max-height:132px; overflow:auto; padding:3px 10px 6px;
      font-size:var(--text-xs,12px); color:var(--quota-muted); overscroll-behavior:contain }
    .compression-item { display:grid; grid-template-columns:auto 1fr auto; gap:8px; padding-top:4px }
    .compression-item span:last-child { color:var(--quota-ink); text-align:end }
    @container (width < 205px) { .context { display:none } }
    .track { position:absolute; inset:2px; z-index:-1; pointer-events:none }
    .pace { position:absolute; top:1px; bottom:1px; width:1px;
      left:clamp(1px,var(--pace),calc(100% - 2px)); background:var(--quota-ink); opacity:.55 }
    .pace[data-edge] { mask:linear-gradient(black 3px,transparent 3px calc(100% - 3px),black calc(100% - 3px)) }
    @container (width < 205px) {
      .pace { mask:linear-gradient(black 3px,transparent 3px calc(100% - 3px),black calc(100% - 3px)) }
    }
    .fill { display:block; height:100%; width:var(--fill,0%); border-radius:calc(var(--quota-radius) - 2px);
      background:linear-gradient(90deg,color-mix(in srgb,var(--tone) 39%,transparent),
        color-mix(in srgb,var(--tone) 18%,transparent)) }
    .period { color:var(--quota-ink); font-size:var(--text-sm,13px); font-weight:500;
      line-height:16px; overflow:hidden; text-overflow:ellipsis }
    .value { margin-inline-start:auto; font-weight:500; overflow:hidden; text-overflow:ellipsis }
    .meter:has(.badge[hidden]) { padding-inline-end:11px }
    .badge { flex:none; min-width:16px; height:16px; padding:0 3px;
      border:1px solid var(--color-token-bg-primary,Canvas); border-radius:20px; line-height:14px;
      background:color-mix(in srgb,var(--tone) 67%,#15191c); color:white;
      font-size:var(--text-2xs,10px); font-weight:600; text-align:center }
    @container (width < 126px) {
      .period { display:none }
      .meter, .meter:has(.badge[hidden]) { padding-inline:3px }
      .value { margin:auto }
    }
    @container (width < 68px) {
      .badge { display:none }
      .meter, .meter:has(.badge[hidden]) { padding-inline:1px; font-size:10px }
    }
    .popup { position:fixed; inset:auto; margin:0; padding:5px; border-radius:var(--radius-xl,12px);
      border:1px solid var(--quota-line); color:var(--quota-ink); font-family:inherit;
      background:var(--color-token-main-surface-primary,Canvas); box-shadow:var(--shadow-xl,0 8px 16px -4px #0002);
      font-size:var(--text-sm,13px); font-weight:400; line-height:1.45; font-variant-numeric:tabular-nums;
      width:min(298px,95vw); max-height:75vh; overflow:auto; -webkit-app-region:no-drag }
    .menu { width:min(166px,95vw) }
    .popup button { display:block; text-align:start; padding:6px 10px; border-radius:var(--quota-radius); width:100% }
    .popup button:is(:hover,:focus-visible) { background:var(--quota-hover) }
    .rule { margin:4px 6px; height:1px; background:var(--quota-line) }
    .row { display:flex; justify-content:space-between; gap:10px; font-weight:500; padding:8px 10px 0 }
    .row span:last-child { color:var(--quota-muted); font-weight:400 }
    .available { align-items:baseline; padding:9px 10px; margin-bottom:3px;
      border-radius:var(--quota-radius); background:var(--quota-hover) }
    .available span:last-child { color:var(--quota-ink); font-weight:600; font-size:var(--text-base,14px);
      overflow-wrap:anywhere; text-align:end }
    .note { padding:3px 10px 5px; color:var(--quota-muted); font-size:var(--text-xs,12px) }
    .usage { height:4px; margin:7px 10px 2px; border-radius:4px; background:var(--quota-line) }
    .usage span { display:block; height:100%; border-radius:inherit; background:var(--quota-ink) }
    .hint { width:max-content; max-width:95vw; padding:5px 9px; border-radius:var(--quota-radius);
      background:var(--color-background-tooltip,CanvasText); color:var(--color-text-tooltip,Canvas);
      font-size:var(--text-xs,12px); box-shadow:var(--shadow-md,none); border:0; pointer-events:none }
  `);
  root.adoptedStyleSheets = [sheet];
  function add(parent, tag, cls, label = '') {
    const el = document.createElement(tag);
    el.className = cls;
    el.textContent = label;
    if (tag === 'button') el.type = 'button';
    parent.append(el);
    return el;
  }
  const meter = add(root, 'button', 'meter');
  const track = add(meter, 'span', 'track');
  track.setAttribute('aria-hidden', 'true');
  const fill = add(track, 'span', 'fill');
  const pace = add(track, 'span', 'pace');
  pace.hidden = true;
  const period = add(meter, 'span', 'period', 'Codex');
  const value = add(meter, 'span', 'value', '…');
  const badge = add(meter, 'span', 'badge');
  badge.hidden = true;
  meter.setAttribute('aria-haspopup', 'dialog');
  const context = add(root,'button','context');
  context.hidden = true;
  context.setAttribute('aria-haspopup','dialog');
  const ring = add(context,'span','ring');
  ring.setAttribute('aria-hidden','true');
  const percent = add(context,'span','context-percent');
  const popup = add(root, 'div', 'popup');
  popup.popover = 'auto';
  let model, host, mode, hintTimer, missingSince, refresh = false, exit = false;
  // The native host renews this lease every second. A broken transport must
  // retire its old DOM slot before the independent fallback can appear.
  let lease;
  function renew() {
    if (leaseMs > 0) {
      clearTimeout(lease);
      lease = setTimeout(dispose, leaseMs);
    }
  }
  let deadline = Date.now() + 20000;
  renew();
  const now = () => Date.now() / 1000;
  function label(w) {
    const m = w.minutes;
    return m >= 10000 ? '每周' : m >= 1440 ? '每' + Math.round(m / 1440) + '天'
      : m >= 60 ? '每' + Math.round(m / 60) + '小时' : m ? '每' + m + '分钟' : '限额';
  }
  function date(sec) {
    if (!sec) return '时间未知';
    const d = new Date(sec * 1000);
    return (d.getMonth()+1) + '月' + d.getDate() + '日 ' + [d.getHours(),d.getMinutes()].map(n => String(n).padStart(2,'0')).join(':');
  }
  function resetText(w) {
    if (!w.reset) return '重置时间未知';
    const m = Math.ceil((w.reset - now()) / 60);
    const left = m <= 0 ? '即将重置' : (m >= 1440 ? Math.floor(m / 1440) + '天' + Math.floor(m % 1440 / 60) + '小时'
      : m >= 60 ? Math.floor(m / 60) + '小时' + (m % 60) + '分' : m + '分钟') + '后重置';
    return left + ' · ' + date(w.reset);
  }
  // Both the fill and the time marker measure what remains, from the left.
  function remainingTime(w) {
    const duration = w.minutes * 60, left = w.reset - now();
    if (model.balance != null || !(w.left > 0 && duration > 0 && left > 0 && left <= duration)) return null;
    return left * 100 / duration;
  }
  function updatePace(w) {
    const pct = remainingTime(w);
    pace.hidden = pct === null;
    if (pct === null) return;
    pace.style.setProperty('--pace',pct+'%');
    pace.toggleAttribute('data-edge',pct < 29 || pct > 69);
  }
  function current() { return model.windows.reduce((a,b) => a.left <= b.left ? a : b); }
  function expiry() { return model.expires.filter(t => t > now()); }
  function paint() {
    if (!model) return;
    if (model.error) {
      period.textContent = 'Codex'; value.textContent = '!'; badge.hidden = true;
      fill.style.removeProperty('--fill');
      pace.hidden = true;
      meter.setAttribute('aria-label','用量暂不可用，右键可刷新');
      return;
    }
    const w = current();
    period.textContent = model.balance === null ? label(w) : '剩余额度';
    value.textContent = model.balance ?? Math.round(w.left) + '%';
    fill.dataset.tone = w.left < 20 ? 'critical' : w.left < 50 ? 'low' : 'normal';
    fill.style.setProperty('--fill', w.left + '%');
    updatePace(w);
    badge.hidden = !model.count;
    badge.textContent = String(model.count);
    const days = (expiry()[0] - now()) / 86400;
    badge.dataset.tone = !Number.isFinite(days) ? 'unknown' : days <= 1 ? 'critical' : days <= 3 ? 'low' : 'normal';
    meter.setAttribute('aria-label', period.textContent + ' 剩余 ' + value.textContent + '，查看用量详情');
    if (mode && popup.matches(':popover-open')) show(mode);
  }
  function close() {
    clearTimeout(hintTimer);
    if (popup.matches(':popover-open')) popup.hidePopover();
    mode = null;
  }
  function action(text, fn) {
    const b = add(popup, 'button', '', text);
    b.addEventListener('click', () => { close(); fn(); });
  }
  // Trust only a single visible conversation composer. The sidebar may be
  // collapsed, virtualized or contain duplicates and provisional tab IDs.
  const anchor = '[data-above-composer-conversation-id]';
  const activeRow = '[data-app-action-sidebar-thread-row]:is([aria-current="page"],[data-app-action-sidebar-thread-active="true"])';
  const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
  let bound = null, generation = 0, stats = null, stamp = '';
  function locate() {
    const rows = [...document.querySelectorAll(activeRow)];
    const visible = e => e.checkVisibility({visibilityProperty:true}) && e.getClientRects().length;
    const candidates = [...document.querySelectorAll(anchor)].filter(e => {
      const composer = e.closest('[data-composer-placement="thread"]');
      if (!composer || !e.closest('[data-app-shell-active-page="true"]') ||
          e.closest('aside,[hidden],[inert],[aria-hidden="true"],[data-app-shell-active-page="false"]')) return false;
      // A layout-only marker may have no box. Require independent confirmation
      // from the active local sidebar row as well as a visible composer.
      return visible(e) || (visible(composer) && rows.length > 0 &&
        rows.every(row => row.getAttribute('data-sidebar-archive-thread-id') ===
          e.getAttribute('data-above-composer-conversation-id')));
    });
    if (candidates.length !== 1) return null;
    const el = candidates[0], id = el.getAttribute('data-above-composer-conversation-id');
    if (!uuid.test(id)) return null;
    if (rows.some(row => row.getAttribute('data-sidebar-archive-thread-id') !== id ||
        row.getAttribute('data-app-action-sidebar-thread-host-id') !== 'local')) return null;
    return {el,id,rows};
  }
  // Observe the binding and its ancestors, not the entire message stream.
  const changes = new MutationObserver(() => { if (bound) sessionKey(); });
  function sessionKey() {
    const next = locate();
    if (bound?.el !== next?.el || bound?.id !== next?.id) {
      generation++;
      if (mode === 'details' || mode === 'context') close();
      if (popup.querySelector('.session') || !mode) popup.replaceChildren();
      renderStats(null);
    }
    if (bound?.el !== next?.el || bound?.rows.length !== next?.rows.length ||
        next?.rows.some((e,i) => bound?.rows[i] !== e)) {
      changes.disconnect();
      if (next) {
        changes.observe(document.documentElement,{subtree:true,attributes:true,attributeFilter:[
          'data-above-composer-conversation-id','data-app-shell-active-page','data-composer-placement',
          'data-sidebar-archive-thread-id','data-app-action-sidebar-thread-active','data-app-action-sidebar-thread-host-id'
        ]});
        for (const el of [next.el,...next.rows]) {
          for (let n=el; n && n!==document.documentElement; n=n.parentElement) {
            changes.observe(n,{childList:true,attributes:true,attributeFilter:['hidden','inert','aria-hidden','aria-current','style','class']});
          }
        }
      }
    }
    bound = next;
    return bound ? {id:bound.id,epoch:generation} : null;
  }
  function renderStats(data) {
    const next = data ? JSON.stringify(data) : '';
    if (next === stamp) return;
    stamp = next;
    stats = data;
    const wasHidden = context.hidden;
    context.hidden = !stats?.context;
    if (!context.hidden) {
      const [used,capacity] = stats.context;
      const pct = Math.min(100,Math.round(used/capacity*100));
      percent.textContent = pct+'%';
      context.style.setProperty('--used',pct+'%');
      if (pct >= 80) context.dataset.tone = pct >= 95 ? 'critical' : 'low';
      else delete context.dataset.tone;
      context.setAttribute('aria-label','当前会话上下文已用 '+pct+'%，查看用量详情');
    } else {
      percent.textContent = '';
      context.removeAttribute('aria-label');
      context.style.removeProperty('--used');
    }
    if (context.hidden !== wasHidden) centerBar();
    if (mode === 'context' && context.hidden) close();
    if ((mode === 'details' || mode === 'context') && popup.matches(':popover-open')) show(mode);
  }
  function acceptSession(snapshot) {
    const key = sessionKey();
    if (key && snapshot?.id === key.id && snapshot.epoch === key.epoch) renderStats(snapshot.stats);
    else if (!snapshot) renderStats(null);
  }
  const number = n => n.toLocaleString('en-US');
  const amount = (n,unit) => n == null ? '暂无定价' :
    (n>0 && n<0.01 ? '<0.01' : n.toLocaleString('en-US',{minimumFractionDigits:2,maximumFractionDigits:2})) + unit;
  const cost = v => !v ? '暂无估算' : (v.credits==null ? '' : amount(v.credits,' 点')+' · ') + amount(v.usd,' USD');
  const contextText = () => stats?.context ? stats.context.map(number).join(' / ') : '等待用量更新';
  function compressionDetails(panel, expanded) {
    const entries = stats.compactions;
    if (!entries?.length || stats.pending) return;
    const group = add(panel,'details','compressions');
    const summary = add(group,'summary','row');
    const pct = point => Math.min(100,Math.round(point[0]*100/point[1]))+'%';
    const change = ([before,after]) => before && after ? pct(before)+' → '+pct(after) : '快照不完整';
    const latest = entries.at(-1), current = stats.context;
    add(summary,'span','','上下文压缩 '+entries.length+' 次');
    add(summary,'span','',latest[1] ? '最近 '+change(latest) : '等待新快照');
    function populate() {
      if (!group.isConnected || !group.open || group.childElementCount > 1) return;
      const base = latest[1];
      if (base && current && current[1] === base[1]) {
        const growth = current[0]-base[0];
        add(group,'div','note growth','上次压缩后净变化 '+(growth>0?'+':'')+number(growth)+' Token');
      }
      const list = add(group,'div','compression-list');
      for (let i=entries.length-1; i>=0; --i) {
        const [before,after] = entries[i];
        const row = add(list,'div','compression-item');
        add(row,'span','','第 '+(i+1)+' 次');
        add(row,'span','',change(entries[i]));
        let saved = '—';
        if (before && after) {
          if (before[1] !== after[1]) saved = '容量已变';
          else if (before[0] >= after[0]) saved = '释放 '+number(before[0]-after[0]);
          else saved = '增加 '+number(after[0]-before[0]);
        }
        add(row,'span','',saved);
      }
    }
    group.addEventListener('toggle',populate);
    if (expanded) {
      group.open = true;
      populate();
    }
  }
  function sessionDetails(expanded) {
    if (!stats) return;
    add(popup,'div','rule');
    const panel = add(popup,'div','session');
    function row(cls,key,value) {
      const line=add(panel,'div','row '+cls);
      add(line,'span','',key);
      add(line,'span','',value);
    }
    row('session-head','当前会话',context.hidden ? '' : '上下文 '+percent.textContent);
    row('context-count','上下文用量',contextText());
    compressionDetails(panel,expanded);
    row('total-tokens','累计 Token',number(stats.tokens));
    row('parts','输入 / 输出',number(stats.input)+' / '+number(stats.output));
    row('cache','缓存命中率',stats.input ? Math.round(stats.cached/stats.input*100)+'%' : '—');
    row('cost','会话预估',stats.pending ? '统计中…' : cost(stats.all));
    row('turn-cost','本轮预估',stats.pending ? '统计中…' : cost(stats.turn));
    add(panel,'div','note','按标准速率估算点数和 API 等价值，实际扣费以账单为准。');
  }
  function show(which) {
    if (!bar.isConnected) return;
    clearTimeout(hintTimer);
    const keep = which === 'details' && mode === which && popup.matches(':popover-open');
    const expanded = keep ? popup.querySelector('.compressions[open]') : null;
    const scroll = keep ? popup.scrollTop : 0;
    const historyScroll = expanded?.querySelector('.compression-list')?.scrollTop || 0;
    mode = which;
    const hint = which === 'hint' || which === 'badge' || which === 'context';
    popup.className = hint ? 'popup hint' : which === 'menu' ? 'popup menu' : 'popup';
    popup.setAttribute('role', hint ? 'tooltip' : 'dialog');
    popup.replaceChildren();
    const ready = model && !model.error;
    if (which !== 'menu') {
      if (which === 'context') popup.textContent = '上下文 '+contextText()+' Tokens';
      else if (!ready) popup.textContent = model?.error ? '用量暂不可用，右键可刷新' : '正在读取用量…';
      else if (which === 'badge') {
        const first = expiry()[0];
        popup.textContent = '可用重置次数 ' + model.count + (first ? ' · 最早于 ' + date(first) + ' 到期' : '');
      } else if (hint) {
        const w = current(), pct = remainingTime(w);
        popup.textContent = resetText(w) + (pct === null ? '' : ' · 均匀使用应余 '+Math.round(pct)+'%');
      } else {
        const credits = add(popup,'div','row available');
        add(credits,'span','','可用额度');
        add(credits,'span','',model.available ?? '暂未提供');
        for (const w of model.windows) {
          const row = add(popup,'div','row');
          add(row,'span','',label(w) + '限额');
          add(row,'span','','剩余 ' + Math.round(w.left) + '%');
          const usage = add(popup,'div','usage');
          usage.setAttribute('aria-hidden','true');
          add(usage,'span','').style.width = w.left + '%';
          add(popup,'div','note',resetText(w));
        }
        if (model.count) {
          add(popup,'div','rule');
          add(popup,'div','row','可用重置 ' + model.count + ' 次');
          for (const when of expiry()) add(popup,'div','note',date(when) + ' 到期');
        }
      }
    }
    if (!hint) {
      if (which === 'details') sessionDetails(expanded);
      if (which !== 'menu') add(popup,'div','rule');
      action('刷新用量', () => { refresh = true; });
      if (which === 'menu') {
        action('查看用量详情', () => show('details'));
        add(popup,'div','rule');
        action('退出本次增强', () => { exit = true; });
      } else action('关闭', close);
    }
    if (!popup.matches(':popover-open')) popup.showPopover();
    popup.scrollTop = scroll;
    if (historyScroll) popup.querySelector('.compression-list')?.scrollTo(0,historyScroll);
    const r = bar.getBoundingClientRect();
    popup.style.left = Math.max(4, Math.min(innerWidth-popup.offsetWidth-4, r.left+(r.width-popup.offsetWidth)/2))+'px';
    popup.style.top = r.bottom + 6 + 'px';
  }
  context.addEventListener('pointerenter', () => {
    if (popup.matches(':popover-open') && (mode === 'menu' || mode === 'details')) return;
    clearTimeout(hintTimer);
    hintTimer = setTimeout(() => { if (!context.hidden) show('context'); },200);
  });
  context.addEventListener('pointerleave', () => {
    clearTimeout(hintTimer);
    if (mode === 'context') close();
  });
  meter.addEventListener('pointerover', e => {
    if (popup.matches(':popover-open') && (mode === 'menu' || mode === 'details')) return;
    clearTimeout(hintTimer);
    const which = e.target === badge ? 'badge' : 'hint';
    hintTimer = setTimeout(() => show(which), 200);
  });
  meter.addEventListener('pointerleave', () => {
    clearTimeout(hintTimer);
    if (mode === 'hint' || mode === 'badge') close();
  });
  for (const type of ['pointerdown','mousedown','click','dblclick','contextmenu']) {
    for (const control of [context,meter]) control.addEventListener(type, e => {
      e.stopPropagation();
      if (type === 'contextmenu') { e.preventDefault(); show('menu'); }
      if (type === 'dblclick' || (type === 'click' && e.detail === 0)) show('details');
    });
  }
  popup.addEventListener('click', e => e.stopPropagation());
  const frame = '[data-app-shell-frame]';
  const menuFrame = frame + '[data-app-shell-application-menu-bar]:not([data-app-shell-application-menu-bar="false"])';
  const menuRow = '[class*="--app-shell-application-menu-height"]';
  const topControls = '[data-app-shell-sidebar-trigger], [data-app-shell-sidebar-history]';
  const selector = [frame, menuRow, topControls, '.h-toolbar-sm', '[data-app-shell-main-titlebar]', '[data-app-shell-header-toolbar]'].join(',');
  const usable = el => el && !el.closest('[inert],[aria-hidden="true"]') && el.clientWidth > 0 &&
    el.clientHeight > 0 &&
    getComputedStyle(el).visibility === 'visible' && ['flex','inline-flex'].includes(getComputedStyle(el).display);
  function atWindowTop(el) {
    if (!usable(el)) return false;
    const r = el.getBoundingClientRect();
    return r.top >= -1 && r.top <= 4 && r.height >= 26 && r.height <= 60;
  }
  function windowToolbar() {
    // Settings pages can remove both sidebar buttons. The Windows menu row
    // keeps its own height token and drag region across those transitions.
    for (const row of document.querySelectorAll(frame + ' > div')) {
      if (!atWindowTop(row) || row.getBoundingClientRect().width < innerWidth * .85) continue;
      if (row.matches(menuRow) || row.classList.contains('h-toolbar-sm') || row.querySelector(topControls) ||
          (row.parentElement.matches(menuFrame) && getComputedStyle(row).appRegion === 'drag')) return row;
    }
  }
  function spansCenter(el) {
    // The second row can be an absolute layer on top of the billing heading.
    // A temporarily missing menu is never permission to insert into that layer.
    if (!atWindowTop(el) || el.closest(menuFrame + ',aside,[role="complementary"],[data-app-shell-sidebar]')) return false;
    const r = el.getBoundingClientRect();
    return r.left < innerWidth / 2 && r.right > innerWidth / 2;
  }
  function centerBar() {
    if (!slot.isConnected) return;
    const r = slot.getBoundingClientRect();
    // 菜单和窗口按钮的宽度不对称。以整个视口为基准，优先缩短额度条，再避让控件。
    const center = innerWidth / 2 - r.left;
    const symmetric = 2 * Math.min(center, r.width - center);
    const width = Math.min(context.hidden ? 224 : 294, r.width, Math.max(36, symmetric));
    const left = Math.max(0, Math.min(r.width - width, center - width / 2));
    bar.style.width = width + 'px';
    bar.style.marginLeft = 'clamp(0px, ' + left + 'px, 100% - ' + width + 'px)';
  }
  const sizes = new ResizeObserver(() => {
    if (host && !atWindowTop(host)) mount();
    else centerBar();
  });
  sizes.observe(slot);
  const hostChanges = new MutationObserver(() => { close(); mount(); });
  let menuParent = null;
  function watchHost(next, isMenu = false) {
    const parent = isMenu ? next.parentElement : null;
    if (host === next && menuParent === parent) return;
    hostChanges.disconnect();
    observer.disconnect();
    host = next;
    menuParent = parent;
    // The window menu has priority. Once mounted there, changes inside the
    // conversation cannot affect the choice of toolbar. Still watch each
    // ancestor for replacement, and the menu itself for controls changing.
    if (menuParent) {
      observer.observe(host, {childList:true,subtree:true});
      for (let node = menuParent; node; node = node.parentElement) {
        observer.observe(node, {childList:true});
      }
    } else {
      observer.observe(document.documentElement, {childList:true,subtree:true});
    }
    // Limit attribute watching to the active toolbar and its frame. Message
    // streaming and changes to our own slot should not trigger a full scan.
    for (const node of new Set([host,host?.closest(frame)])) {
      if (node) hostChanges.observe(node,{attributes:true,attributeFilter:[
        'class','style','hidden','aria-hidden','inert','data-app-shell-page-surface','data-app-shell-application-menu-bar'
      ]});
    }
  }
  function mount() {
    if (!document.body) return;
    const top = windowToolbar();
    const next = top || [...document.querySelectorAll('[data-app-shell-main-titlebar]')].find(spansCenter)
      || [...document.querySelectorAll('[data-app-shell-header-toolbar]')].find(spansCenter);
    if (!next) {
      missingSince ??= performance.now();
      close(); slot.remove(); watchHost(null); return;
    }
    missingSince = undefined;
    if (bar.parentElement !== slot) {
      close();
      slot.replaceChildren(bar);
    }
    // 窗口菜单行只占用剩下的空白，不压缩前面的菜单项。
    slot.style.flexBasis = top ? '0px' : '224px';
    const before = [...next.children].find(n => n !== slot && (n.classList.contains('ms-auto') ||
      (n.querySelector('[data-app-shell-workspace-layout-toggle]') && !n.classList.contains('flex-1')))) ?? null;
    if (slot.parentElement !== next || slot.nextElementSibling !== before) {
      close();
      next.querySelectorAll(':scope > [data-gptbubble-slot], :scope > ['+attr+']').forEach(n => { if (n !== slot) n.remove(); });
      next.insertBefore(slot, before);
    }
    watchHost(next, !!top);
    centerBar();
  }
  // 只观察标题栏的结构变化，避免消息流式更新时重复测量页面。
  const observer = new MutationObserver(records => {
    if ((host && (!host.isConnected || slot.parentElement !== host || bar.parentElement !== slot ||
        (menuParent && host.parentElement !== menuParent))) ||
        records.some(r => r.target === host || r.target.matches(frame) || [...r.addedNodes].some(node => node instanceof Element &&
          (node.matches(selector) || node.querySelector(selector))))) mount();
  });
  observer.observe(document.documentElement, {childList:true,subtree:true});
  const onResize = () => { close(); mount(); };
  window.addEventListener('resize', onResize);
  const timer = setInterval(() => {
    if (Date.now() > deadline) { dispose(); return; }
    if (!pace.hidden && remainingTime(current()) === null) pace.hidden = true;
    if (!atWindowTop(host) || !slot.clientWidth || host.matches('[data-app-shell-main-titlebar],[data-app-shell-header-toolbar]')) mount();
  }, 4000);
  function dispose() {
    clearTimeout(lease);
    clearInterval(timer);
    changes.disconnect();
    observer.disconnect();
    hostChanges.disconnect();
    sizes.disconnect();
    window.removeEventListener('resize', onResize);
    close();
    slot.remove();
    delete globalThis[key];
  }
  globalThis[key] = {
    dispose, sessionKey,
    statsVisible: () => !!stats?.tokens && !context.hidden && !!percent.textContent &&
      context.offsetWidth > 0 && getComputedStyle(context).visibility === 'visible',
    tick(data, standby = false, snapshot) {
      renew();
      deadline = Date.now() + 20000;
      if (!bar.isConnected || !atWindowTop(host)) mount();
      const visibility = standby ? 'hidden' : '';
      if (slot.style.visibility !== visibility) {
        if (standby) close();
        slot.style.visibility = visibility;
      }
      if (snapshot !== undefined) acceptSession(snapshot);
      if (data) { model = data; paint(); }
      if (exit) { dispose(); return 'exit'; }
      if (refresh) { refresh = false; return 'refresh'; }
      if (bar.isConnected && bar.offsetWidth > 0) return 'mounted';
      // Account for time spent waiting between the DOM mutation and the poll.
      return { missingMs: missingSince === undefined ? 0 : performance.now() - missingSince };
    },
  };
  mount();
}
