import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { quotaView, installQuotaBar } from '../quota-bar.mjs';
import { isShell, targets, bindQuota, displayHandoff } from '../codex-page.mjs';
const {chromium} = createRequire(import.meta.url)('playwright');

const now = Math.floor(Date.now()/1000);
const primary = {windowDurationMins:300,usedPercent:7,resetsAt:now+600};
const secondary = {windowDurationMins:10080,usedPercent:37,resetsAt:now+7200};
const quota = {
  rateLimitsByLimitId: {codex:{primary,secondary,credits:{balance:'62100.988968'}}, spark:{primary:{usedPercent:100}}},
  rateLimitResetCredits: {availableCount:2,credits:[
    {id:'never-send', expiresAt:now+864000}, {expiresAt:now+3600,status:'available'},
    {expiresAt:now+50,status:'used'},
  ]},
};
const view = quotaView(quota);
assert.equal(view.balance,null);
assert.equal(view.available,'62,101');
const available = credits => quotaView({rateLimits:{primary,credits}}).available;
assert.equal(available({balance:0}),'0');
assert.equal(available({balance:'3.2'}),'3');
assert.equal(available({balance:'2.5'}),'3');
assert.equal(available({balance:'0.002'}),'0');
assert.equal(available({unlimited:true,balance:'0'}),'不限量');
for (const balance of [undefined,null,'','abc','-1',Infinity]) assert.equal(available({balance}),null);
assert.deepEqual(view.expires,[now+3600,now+864000]);
assert.ok(!JSON.stringify(view).includes('never-send'));
assert.equal(quotaView({}),null);
assert.equal(quotaView({rateLimits:{primary:{usedPercent:100},credits:{balance:'0'}}}).balance,'0');
assert.equal(quotaView({rateLimits:{primary:{usedPercent:100},credits:{}}}).balance,null);
secondary.usedPercent=100;
const exhausted=quotaView(quota);
assert.equal(exhausted.balance,'62,101');
const sample = {id:'0123456789abcdef0123456789abcdef', type:'page',url:'app://-/index.html?window=main'};
assert.deepEqual(targets([sample,{...sample,type:'iframe'},{...sample,url:'https://chatgpt.com/'},
  {...sample,id:'../other'},{...sample,url:'app://fs/index.html'}]),[sample]);
assert.equal(isShell('app://-@other/index.html'),false);
console.log('PASS: account view, balance, badge data minimization and target allowlist');

const handoff = displayHandoff(true);
assert.equal(handoff.status(false, false, 0), 'waiting');
assert.equal(handoff.status(false, false, 1999), 'waiting');
assert.equal(handoff.status(false, false, 2000), 'prepare');
assert.equal(handoff.status(true, true, 4999), 'ready');
assert.equal(handoff.status(false, false, 10500, 500), 'waiting');
assert.equal(handoff.status(false, false, 14999), 'prepare');
assert.equal(handoff.delay(14999), 1);
assert.equal(handoff.standby, false);
assert.equal(handoff.status(false, false, 15000), 'prepare');
assert.equal(handoff.standby, true);
assert.equal(handoff.status(false, false, 15000), 'fallback');
assert.equal(handoff.delay(15000),500);
assert.equal(handoff.status(true, false, 15100), 'fallback');
assert.equal(handoff.status(true, true, 15200), 'resume');
assert.equal(handoff.delay(15200),200);
assert.equal(handoff.standby, true);
handoff.resume();
assert.equal(handoff.standby, false);
assert.equal(handoff.status(true, true, 15400), 'ready');

// Race the close acknowledgment against eight consecutive toolbar polls.
// A second loss must only start a new timer after the previous handoff.
for (let pattern = 0; pattern < 256; pattern++) {
  const cycle = displayHandoff(true);
  cycle.status(false, true, 0);
  cycle.status(false, true, 5000);
  assert.equal(cycle.status(false, true, 5000), 'fallback');
  cycle.resume(); // stray acknowledgment before a request
  assert.equal(cycle.standby, true);
  assert.equal(cycle.status(true, true, 5200), 'resume');
  for (let poll = 0; poll < 8; poll++) {
    const present = Boolean(pattern & (1 << poll));
    assert.equal(cycle.status(present, true, 5400 + poll * 200), 'resume');
    assert.equal(cycle.standby, true);
  }
  cycle.resume();
  assert.equal(cycle.status(false, true, 7000), 'waiting');
  assert.equal(cycle.status(false, true, 11999), 'prepare');
  assert.equal(cycle.standby, false);
  assert.equal(cycle.status(true, true, 12000), 'ready');
}
console.log('PASS: no queued second fallback during 256 toolbar recovery sequences');
const disabled = displayHandoff(false);
assert.equal(disabled.status(false, false, 0), 'waiting');
assert.equal(disabled.status(false, false, 60000), 'waiting');
console.log('PASS: transient loss, 5s fallback, disabled mode and exclusive DOM recovery');

const browser = await chromium.launch({channel:'chrome',headless:true});
try {
  const page = await browser.newPage({viewport:{width:1180,height:640}});
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  // 模拟本机商店版的标题栏结构。只在空白测试页里运行，不连接用户浏览器。
  const layout = '<div data-app-shell-main-titlebar><div class="flex-1">Conversation</div>'+
    '<div class="ms-auto"><button data-app-shell-workspace-layout-toggle>Layout</button></div></div>';
  await page.setContent('<style>body{margin:0}[data-app-shell-main-titlebar],[data-app-shell-header-toolbar]{display:flex;height:44px;align-items:center;gap:6px}'+
    '.flex-1{flex:1;min-width:98px;overflow:hidden}.ms-auto{display:flex;flex-shrink:0;width:116px;margin-inline-start:auto}</style>'+
    '<header data-app-shell-titlebar>'+layout+'</header>');
  const cdp = await page.context().newCDPSession(page);
  // 只替换测试页的协议和宿主判断，真实调用 Chromium 的隔离上下文、DOM 和排版。
  let world;
  const channel = {
    async send(method, params) {
      if (method === 'Runtime.evaluate' && params.expression.startsWith('if (location.protocol')) {
        params = {...params, expression:params.expression.slice(params.expression.indexOf('(' + installQuotaBar.toString()))};
      }
      const response = await cdp.send(method, params);
      if (method === 'Page.getFrameTree') response.frameTree.frame.url = sample.url;
      if (method === 'Page.createIsolatedWorld') world = response.executionContextId;
      if (response.exceptionDetails) throw new Error(response.exceptionDetails.exception?.description);
      return response;
    },
    close: () => {},
  };
  const session = bindQuota(channel);
  const settled = () => page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))));
  const bar = page.locator('[data-gptbubble-quota]');
  const meter = bar.locator('.meter');
  const fill = bar.locator('.fill');
  const title = page.locator('.flex-1');
  const before = await title.boundingBox();
  assert.equal(await session.tick(view,true),'mounted');
  assert.equal(await bar.isVisible(),false);
  assert.equal(await session.tick(view),'mounted');
  assert.equal(await bar.isVisible(),true);
  assert.equal(await session.tick(view,true),'mounted');
  assert.equal(await bar.isVisible(),false);
  assert.equal(await session.tick(view),'mounted');
  assert.equal(await bar.count(),1);
  assert.equal(await page.evaluate(() => typeof globalThis.__gptBubbleBar),'undefined');
  assert.ok(world);
  assert.ok(before.width-(await title.boundingBox()).width>=220);
  assert.equal(await bar.locator('.period').textContent(),'每周');
  assert.equal(await bar.locator('.value').textContent(),'63%');
  assert.equal(await bar.locator('.badge').textContent(),'2');
  assert.equal(await bar.evaluate(el => getComputedStyle(el).position),'static');
  const bounds = await meter.boundingBox();
  const progress = await fill.boundingBox();
  const badge = await bar.locator('.badge').boundingBox();
  assert.equal(bounds.height,24);
  assert.equal(progress.x-bounds.x,2);
  assert.equal(progress.y-bounds.y,2);
  assert.equal(progress.height,bounds.height-4);
  assert.ok(Math.abs(progress.width-(bounds.width-4)*.63)<.05);
  assert.equal(badge.y+badge.height/2,bounds.y+bounds.height/2);
  assert.equal(bounds.x+bounds.width-badge.x-badge.width,5);
  const period = bar.locator('.period');
  assert.equal(await period.evaluate(el => getComputedStyle(el).color),await meter.evaluate(el => getComputedStyle(el).color));
  assert.equal(await period.evaluate(el => getComputedStyle(el).fontSize),'13px');
  assert.equal(await period.evaluate(el => getComputedStyle(el).fontWeight),'500');
  assert.equal(await fill.evaluate(el => getComputedStyle(el).borderRadius),'6px');
  assert.equal(await fill.getAttribute('data-tone'),'normal');
  const pace=bar.locator('.pace');
  const timeView=(minutes,seconds)=>({...view,windows:[{left:63,minutes,reset:Date.now()/1000+seconds}]});
  for(const [minutes,seconds,part] of [[10080,302400,.5],[300,4500,.25],[300,16200,.9]]){
    await session.tick(timeView(minutes,seconds));
    const tick=await pace.boundingBox();
    assert.ok(tick&&tick.width===1);
    assert.ok(Math.abs(tick.x-bounds.x-2-(bounds.width-4)*part)<1,JSON.stringify({part,tick}));
    assert.equal(await pace.evaluate(e=>e.hasAttribute('data-edge')),part!==.5);
    assert.equal((await fill.boundingBox()).width,progress.width);
    assert.deepEqual(await meter.boundingBox(),bounds);
  }
  for(const [minutes,seconds] of [[0,100],[300,-1],[300,18100]]){
    await session.tick(timeView(minutes,seconds));
    assert.equal(await pace.isVisible(),false);
  }
  await session.tick(timeView(10080,302400));
  await meter.hover();
  await bar.getByText(/均匀使用应余 50%/).waitFor({timeout:2000});
  await page.mouse.move(4,120);
  await session.tick(view);
  console.log('PASS: weekly and 5h pace markers, unchanged fill/geometry, invalid and expired periods');
  assert.equal(await bar.locator('.badge').getAttribute('data-tone'),'critical');
  // Theme tokens cross the shadow boundary. Switch them without remounting the bar.
  const theme = await page.addStyleTag({content:`
    :root {color-scheme:dark;--font-sans:"Segoe UI",sans-serif;--color-text:#f3f3f3;
      --color-text-secondary:#bfc1c4;--color-green:#4ec886;--color-token-main-surface-primary:#262626;
      --color-background-tooltip:#fafafa;--color-text-tooltip:#161616;--radius-md:9px}
  `});
  assert.equal(await meter.evaluate(el => getComputedStyle(el).color),'rgb(243, 243, 243)');
  assert.match(await meter.evaluate(el => getComputedStyle(el).fontFamily), /Segoe UI/);
  assert.equal(await meter.evaluate(el => getComputedStyle(el).borderRadius),'9px');
  assert.equal(await fill.evaluate(el => getComputedStyle(el).getPropertyValue('--tone')),'#4ec886');
  assert.equal(await period.evaluate(el => getComputedStyle(el).color),'rgb(243, 243, 243)');
  for (const left of [10,35,88]) {
    await session.tick({...view,count:12,windows:[{...view.windows[1],left}]});
    const b = await bar.locator('.badge').boundingBox();
    const v = await bar.locator('.value').boundingBox();
    assert.equal(b.y+b.height/2,bounds.y+bounds.height/2);
    assert.ok(v.x+v.width < b.x);
    assert.equal(await period.evaluate(el => getComputedStyle(el).color),'rgb(243, 243, 243)');
    assert.equal(await period.evaluate(el => el.clientWidth>=el.scrollWidth),true);
  }
  await session.tick(view);
  console.log('PASS: vertically centered badge, double-digit counts, full-contrast weekly label across fill levels');
  console.log('PASS: original inset progress, independent badge, native typography and live dark theme');
  for (const width of [1180,395,312,280,1180]) {
    await page.setViewportSize({width,height:640});
    await settled();
    const [l,b,r]=await Promise.all([title.boundingBox(),bar.boundingBox(),page.locator('.ms-auto').boundingBox()]);
    assert.ok(b.width>0 && l.x+l.width<=b.x && b.x+b.width<=r.x && r.x+r.width<=width,JSON.stringify({width,l,b,r}));
    assert.ok(Math.abs(b.x+b.width/2-width/2)<.5, JSON.stringify({width,b}));
    assert.equal(await meter.isVisible(),true);
    if (width === 312) assert.equal(await bar.locator('.period').isVisible(),false);
  }
  console.log('PASS: isolated world and in-flow layout from 280px to 1180px, adjacent elements do not overlap');
  await bar.locator('.badge').hover();
  await page.getByText(/最早于/).waitFor({timeout:2000});
  assert.equal(await bar.locator('.hint').evaluate(el => getComputedStyle(el).backgroundColor),'rgb(250, 250, 250)');
  await meter.dblclick();
  await page.getByText('每5小时限额').waitFor({timeout:2000});
  const creditRow = bar.locator('.available');
  assert.deepEqual(await creditRow.locator('span').allTextContents(),['可用额度','62,101']);
  await session.tick({...view,available:'0'});
  assert.equal(await creditRow.locator('span').last().textContent(),'0');
  await session.tick({...view,available:null});
  assert.equal(await creditRow.locator('span').last().textContent(),'暂未提供');
  await session.tick(view);
  assert.equal(await bar.locator('.value').textContent(),'63%');
  console.log('PASS: available credit balance and live updates independent of the active percentage');
  assert.equal(await bar.locator('.popup').evaluate(el => getComputedStyle(el).backgroundColor),'rgb(38, 38, 38)');
  assert.deepEqual(await bar.locator('.usage span').evaluateAll(els=>els.map(el=>el.style.width)),['93%','63%']);
  await page.getByText('刷新用量').click();
  await theme.evaluate(el=>el.remove());
  assert.equal(await session.tick(view),'refresh');
  await session.tick({...view,count:0,windows:[{...view.windows[0],left:35}]});
  assert.equal(await fill.getAttribute('data-tone'),'low');
  assert.equal(await bar.locator('.badge').isVisible(),false);
  await session.tick(exhausted);
  assert.equal(await bar.locator('.value').textContent(),'62,101');
  assert.equal(await fill.getAttribute('data-tone'),'critical');
  assert.equal((await fill.boundingBox()).width,0);
  assert.equal(await pace.isVisible(),false);
  await session.tick(view);
  assert.equal(await bar.locator('.value').textContent(),'63%');
  await page.evaluate(markup => { document.querySelector('header').innerHTML = markup; },layout);
  await meter.waitFor({timeout:2000});
  assert.equal(await bar.count(),1);
  assert.equal(await bar.locator('.value').textContent(),'63%');
  await page.evaluate(() => document.querySelector('header').replaceChildren());
  assert.equal(await session.tick(view),'waiting');
  await page.evaluate(markup => { document.querySelector('header').innerHTML = markup; },layout.replace('main-titlebar','header-toolbar'));
  await meter.waitFor({timeout:2000});
  // Store client: the full-width draggable menu row sits above the inset titlebar.
  await page.evaluate(() => {
    document.body.insertAdjacentHTML('afterbegin',
      '<div data-app-shell-frame data-app-shell-application-menu-bar>'+
      '<div class="h-toolbar-sm" style="display:flex;align-items:center;height:36px;padding:0 137px 0 6px;-webkit-app-region:drag">'+
      '<div style="width:96px"><button data-app-shell-sidebar-trigger></button></div>'+
      '<div id="menu" style="width:218px;height:24px"></div></div></div>');
  });
  const topRow = page.locator('.h-toolbar-sm');
  await topRow.locator('.meter').waitFor({timeout:2000});
  // Count selector scans on simulated message chunks in the actual isolated world.
  const scans = await channel.send('Runtime.evaluate', {contextId:world, awaitPromise:true, returnByValue:true,
    expression:`(async () => {
      const stream = document.createElement('article');
      document.querySelector('header').append(stream);
      const query = Element.prototype.querySelector;
      let count = 0;
      try {
        Element.prototype.querySelector = function (...args) {
          if (this.parentElement === stream) count++;
          return query.apply(this, args);
        };
        for (let i = 0; i < 200; i++) {
          const chunk = document.createElement('span');
          chunk.textContent = String(i);
          stream.append(chunk);
          await Promise.resolve();
        }
        return count;
      } finally {
        Element.prototype.querySelector = query;
        stream.remove();
      }
    })()`});
  console.log('Selector scans for 200 streamed elements:', scans.result.value);
  await page.evaluate(() => document.querySelector('[data-gptbubble-quota]').remove());
  await settled();
  assert.equal(await bar.count(),1,'a detached meter must recover even when the slot survives');
  assert.equal(await bar.locator('.value').textContent(),'63%');
  assert.equal(scans.result.value,0);
  console.log('PASS: no message scans with a stable menu, detached meter restored from cache');
  for (const [width,sidebar,menu] of [[2560,283,218],[2560,0,218],[1180,300,218],[1180,300,284],[768,260,218],[680,0,218],[550,0,218],[1180,0,218]]) {
    await page.setViewportSize({width,height:640});
    await page.evaluate(([sidebar,menu]) => {
      document.querySelector('header').style.marginLeft=sidebar+'px';
      document.querySelector('#menu').style.width=menu+'px';
    }, [sidebar, menu]);
    await settled();
    const b = await bar.boundingBox();
    assert.ok(b.x>=102+menu && b.x+b.width<=width-137 && b.y===6 && b.height===24,JSON.stringify({width,b}));
    if (width>=680) assert.ok(Math.abs(b.x+b.width/2-width/2)<.5, JSON.stringify({width,b}));
    if (width>=1180) assert.equal(b.width,224);
    assert.equal(await bar.count(),1);
    assert.equal(await bar.evaluate(el => getComputedStyle(el).appRegion),'no-drag');
    assert.equal(await topRow.evaluate(el => getComputedStyle(el).appRegion),'drag');
  }
  await page.evaluate(()=>document.querySelector('.h-toolbar-sm').replaceWith(document.querySelector('.h-toolbar-sm').cloneNode(true)));
  await settled();
  assert.equal(await bar.count(),1);
  assert.equal(await bar.locator('.value').textContent(),'63%');
  console.log('PASS: top menu row centered on window, independent of sidebar, responsive controls, drag area and remount');
  // The billing screen replaces the top menu without sidebar controls. Its
  // page toolbar is a separate transparent layer over the heading.
  await page.evaluate(() => {
    const frame = document.querySelector('[data-app-shell-frame]');
    frame.dataset.appShellApplicationMenuBar = 'true';
    frame.dataset.appShellPageSurface = 'settings';
    frame.append(document.querySelector('header'));
    frame.querySelector('header').style.cssText='position:absolute;top:36px;left:0;right:0;height:46px';
    frame.querySelector('header').insertAdjacentHTML('beforebegin',
      '<main style="padding:19px 85px"><h1 style="margin:0">使用情况和计费</h1></main>');
    frame.querySelector('.h-toolbar-sm').remove();
  });
  await settled();
  assert.equal(await bar.count(),0);
  assert.equal(await session.tick(view),'waiting');
  await page.evaluate(() => {
    const menu = document.createElement('div');
    menu.className = 'flex h-(--app-shell-application-menu-height) items-center';
    menu.style.cssText = 'display:flex;align-items:center;height:36px;padding:0 137px 0 6px;-webkit-app-region:drag';
    menu.innerHTML = '<div></div><div data-orientation="horizontal" style="width:218px"></div>';
    document.querySelector('[data-app-shell-frame]').prepend(menu);
  });
  await meter.waitFor({timeout:2000});
  for (const route of ['settings','chat','settings','chat']) {
    await page.evaluate(route => {
      const frame = document.querySelector('[data-app-shell-frame]');
      frame.dataset.appShellPageSurface = route;
      frame.firstElementChild.firstElementChild.innerHTML = route==='chat' ? '<button data-app-shell-sidebar-trigger></button>' : '';
      frame.querySelector('header').firstElementChild.replaceWith(frame.querySelector('header').firstElementChild.cloneNode(true));
    },route);
    await settled();
    const rect = await meter.boundingBox(), heading = await page.locator('h1').boundingBox();
    assert.equal(rect.y,6);
    assert.equal(rect.x+rect.width/2,590);
    assert.ok(rect.y+rect.height<=heading.y);
    assert.equal(await bar.count(),1);
    assert.equal(await page.locator('header [data-gptbubble-slot]').count(),0);
    assert.equal(await session.tick(view),'mounted');
  }
  await meter.dblclick();
  assert.equal(await creditRow.locator('span').last().textContent(),'62,101');
  await page.getByText('关闭',{exact:true}).click();
  console.log('PASS: billing page without sidebar controls, delayed menu and repeated route changes never cover the heading');
  // Deliver a late response after A -> B -> A in the isolated world.
  const checkBinding = await cdp.send('Runtime.evaluate',{contextId:world,returnByValue:true,
    expression:'('+function(){
      const a='01a2814c-7000-7000-8000-000000000123', b='01a2814c-7000-7000-8000-000000000456';
      const holder=document.createElement('section');
      holder.innerHTML='<div data-app-shell-active-page="true"><div data-composer-placement="thread"><div data-above-composer-conversation-id="'+a+'"></div></div></div>';
      document.body.append(holder);
      const el=holder.querySelector('[data-above-composer-conversation-id]');
      const ui=globalThis.__gptBubbleBar;
      const indicator=document.querySelector('[data-gptbubble-quota]').shadowRoot.querySelector('.context');
      const data={tokens:501,input:500,cached:100,output:1,context:[11,100]};
      const send=(key,stats=data)=>ui.tick(null,false,{...key,stats});
      const one=ui.sessionKey();
      send(one);
      const first=indicator.textContent;
      el.dataset.aboveComposerConversationId=b;
      send(one);
      const hiddenOnB=indicator.hidden && !indicator.textContent;
      const second=ui.sessionKey();
      el.dataset.aboveComposerConversationId=a;
      send(one);
      send(second);
      const rejected=indicator.hidden;
      const newest=ui.sessionKey();
      send(newest,{...data,context:[82,100]});
      const last=indicator.textContent;
      holder.append(holder.firstElementChild.cloneNode(true));
      const ambiguous=ui.sessionKey()==null && indicator.hidden;
      holder.lastElementChild.remove();
      el.style.display='contents';
      const layoutOnly=ui.sessionKey()==null;
      const row=document.createElement('div');
      row.setAttribute('data-app-action-sidebar-thread-row','');
      row.setAttribute('aria-current','page');
      row.setAttribute('data-sidebar-archive-thread-id',a);
      row.setAttribute('data-app-action-sidebar-thread-host-id','local');
      holder.append(row);
      const confirmed=ui.sessionKey()?.id===a;
      row.setAttribute('data-app-action-sidebar-thread-host-id','remote');
      const remote=ui.sessionKey()==null;
      row.setAttribute('data-app-action-sidebar-thread-host-id','local');
      row.setAttribute('data-sidebar-archive-thread-id',b);
      const conflict=ui.sessionKey()==null;
      holder.remove();
      ui.sessionKey();
      return {first,hiddenOnB,rejected,last,ambiguous,layoutOnly,confirmed,remote,conflict};
    }.toString()+')()'});
  assert.deepEqual(checkBinding.result.value,{first:'11%',hiddenOnB:true,rejected:true,last:'82%',ambiguous:true,layoutOnly:true,confirmed:true,remote:true,conflict:true});
  console.log('PASS: stale replies on A-B-A and ambiguous conversation composers are rejected');
  await meter.click({button:'right'});
  assert.equal((await bar.locator('.menu').boundingBox()).width,166);
  await page.getByText('退出本次增强').click();
  assert.equal(await session.tick(view),'exit');
  assert.equal(await bar.count(),0);
  assert.equal(await page.locator('[data-gptbubble-slot]').count(),0);
  assert.equal((await title.boundingBox()).width,before.width);
  await session.close();
  assert.deepEqual(errors,[]);
  console.log('PASS: tooltip, double-click, refresh, exhausted quota, remount, alternate toolbar, context menu and cleanup');
} finally { await browser.close(); }
