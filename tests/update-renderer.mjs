// Test transport for codex-page.mjs. The browser belongs to this fixture and
// communicates over Playwright's private pipe. No real CDP listener is opened.
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { writeFileSync, readFileSync, existsSync } from 'node:fs';
import { installQuotaBar } from './quota-bar.mjs';

const { chromium } = createRequire(import.meta.url)('playwright');
const browser = await chromium.launch({channel:'chrome',headless:true});
const page = await browser.newPage({viewport:{width:1180,height:700}});
const cdp = await page.context().newCDPSession(page);
const frame = {id:'a'.repeat(32),type:'page',url:'app://-/index.html'};
const menu = '<div class="h-toolbar-sm" style="display:flex;align-items:center;height:36px;padding:0 137px 0 6px"><div style="width:218px">Menu</div></div>';
const missingOnStart = existsSync('no-menu.flag');
const shortLoss = existsSync('short.flag');
await page.setContent('<style>body{margin:0}</style><main data-app-shell-frame data-app-shell-application-menu-bar>'+(missingOnStart ? '' : menu)+'</main>');
const bar = page.locator('[data-gptbubble-quota]');
let stage = missingOnStart ? 'lost' : 'first', lostAt = Date.now();
const mark = (file, value='ok') => writeFileSync(file, String(value),{flag:'wx'});
if (missingOnStart) mark('lost.ms',lostAt);
async function fail(error) {
  writeFileSync('failed.txt',String(error.stack ?? error));
  await browser.close();
  process.exit(1);
}
page.on('pageerror',fail);
export function listPages() { return [frame]; }
export function connect() {
  return {
    async send(method, params) {
      try {
        if (method === 'Runtime.evaluate' && params.expression.startsWith('if (location.protocol')) {
          // Only our blank document stands in for the Store shell.
          assert.equal(page.url(),'about:blank');
          const start = params.expression.indexOf('(' + installQuotaBar.toString());
          assert.ok(start > 0);
          params = {...params,expression:params.expression.slice(start)};
        }
        const response = await cdp.send(method,params);
        if (method === 'Page.getFrameTree') response.frameTree.frame.url = frame.url;
        assert.equal(response.exceptionDetails,undefined);
        if (method === 'Runtime.evaluate' && params.expression.includes('globalThis.__gptBubbleBar?.tick(')) {
          await observe(response.result.value);
        }
        return response;
      } catch (error) { await fail(error); }
    },
    close() {},
  };
}
async function observe(status) {
  if (stage === 'done') return;
  if (stage === 'lost') {
    assert.ok(Number.isFinite(status.missingMs));
    assert.equal(await bar.count(),0);
    if (shortLoss) {
      assert.ok(!existsSync('wpf.ready'));
      if (Date.now()-lostAt < 3200) return;
      await page.locator('main').evaluate((el,html)=>el.innerHTML=html,menu);
      stage = 'early';
      return;
    }
    if (!existsSync('wpf.ready')) return;
    const elapsed = Number(readFileSync('wpf.ready','utf8')) - lostAt;
    assert.ok(elapsed >= 4950 && elapsed < 6000, 'unexpected fallback time: '+elapsed+'ms');
    await page.locator('main').evaluate((el,html)=>el.innerHTML=html,menu);
    stage = 'standby';
    return;
  }
  if (stage === 'standby') {
    assert.equal(status,'mounted');
    assert.equal(await bar.count(),1);
    assert.equal(await bar.isVisible(),false,'both displays visible');
    assert.ok(!existsSync('wpf.closed'));
    mark('standby.ok');
    if (existsSync('flap.flag')) {
      // This tick reports a recovered toolbar. Remove it again before the
      // fixture releases WPF, exactly when a stale fallback used to be sent.
      await page.locator('main').evaluate(el=>el.replaceChildren());
      stage = 'flap';
      return;
    }
    stage = 'resume';
    return;
  }
  if (stage === 'flap') {
    assert.ok(Number.isFinite(status.missingMs));
    assert.equal(await bar.count(),0);
    assert.ok(!existsSync('wpf.closed'));
    await page.locator('main').evaluate((el,html)=>el.innerHTML=html,menu);
    mark('flap.ok');
    stage = 'resume';
    return;
  }
  if (stage === 'resume' && !(await bar.isVisible())) return;
  if (stage === 'first' && (await bar.locator('.value').textContent({timeout:2000})) !== '63%') return;
  assert.equal(status,'mounted');
  assert.equal(await bar.count(),1);
  assert.equal(await bar.isVisible(),true);
  assert.equal(await bar.locator('.period').textContent(),'每周');
  assert.equal(await bar.locator('.value').textContent(),'63%');
  assert.equal(await bar.locator('.badge').textContent(),'2');
  assert.equal(await bar.evaluate(el => getComputedStyle(el).position),'static');
  assert.equal(await page.evaluate(() => typeof globalThis.__gptBubbleBar),'undefined');
  const meter = await bar.locator('.meter').boundingBox();
  assert.equal(meter.x+meter.width/2,590);
  assert.equal(meter.y+meter.height/2,18);
  if (stage === 'first') {
    assert.ok(!existsSync('wpf.ready'));
    mark('dom.ready',meter.width);
    await page.locator('main').evaluate(el=>el.replaceChildren());
    lostAt=Date.now();
    mark('lost.ms',lostAt);
    stage='lost';
  } else {
    if (shortLoss) assert.ok(!existsSync('wpf.ready'));
    else assert.ok(existsSync('wpf.closed'),'DOM resumed before Bubble closed');
    mark('resumed.ok');
    stage='done';
  }
}
export async function finishFixture() {
  if (stage !== 'done' || await bar.count() !== 0) return fail(new Error('Incomplete handoff or stale DOM'));
  await browser.close();
  mark('clean.ok');
}
