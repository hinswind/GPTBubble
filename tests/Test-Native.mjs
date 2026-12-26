// Requires the separate --features fixture build. No login or live quota reads.
// The fixture never activates a Store app or shows a desktop window.
import assert from 'node:assert/strict';
import {execFileSync,spawn} from 'node:child_process';
import {randomBytes} from 'node:crypto';
import {appendFileSync, copyFileSync, existsSync, mkdirSync, readFileSync, rmdirSync, unlinkSync, writeFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import {join} from 'node:path';
import {tmpdir} from 'node:os';
import {setTimeout as delay} from 'node:timers/promises';
import {fileURLToPath} from 'node:url';

const {chromium}=createRequire(import.meta.url)('playwright');
const root=fileURLToPath(new URL('../',import.meta.url));
const exe=join(root,'native/target/fixture/release/GPTBubble.exe');
assert.ok(existsSync(exe),'Build with --features fixture --target-dir native/target/fixture first');
const key='bench-'+randomBytes(6).toString('hex');
const dir=join(tmpdir(),'GPTBubble-'+key);
const file=name=>join(dir,name);
const browser=await chromium.launch({headless:true,channel:'chrome',args:[
  '--enable-automation','--remote-debugging-address=127.0.0.1','--remote-debugging-port=0','--disable-background-networking'
]});
let worker,exit;
async function until(path,timeout){
  const start=performance.now();
  while(!existsSync(path)){
    if(worker?.exitCode!=null||performance.now()-start>timeout) throw Error('Missing '+path);
    await delay(40);
  }
  return Math.round(performance.now()-start);
}
const ids=['01a2814c-7000-7000-8000-000000000111','01a2814c-7000-7000-8000-000000000222','01a2814c-7000-7000-8000-000000000333'];
const day=join(dir,'sessions','2026','12','17');
const rollout=i=>join(day,'rollout-2026-12-17T08-00-00-'+ids[i]+'.jsonl');
const jsonl=rows=>rows.map(row=>JSON.stringify(row)+'\n').join('');
function count(input,cached,output,used){
  return {type:'event_msg',payload:{type:'token_count',info:{
    total_token_usage:{input_tokens:input,cached_input_tokens:cached,output_tokens:output,total_tokens:input+output},
    last_token_usage:{total_tokens:used},model_context_window:100000
  }}};
}
function createLog(i,owner,usage){
  const tokens=usage.payload.info.total_token_usage;
  const detail={type:'token_usage_record',payload:{thread_id:ids[owner],turn_id:'a',
    model:'gpt-6.3-astra',usage:tokens,thread_token_usage:tokens}};
  writeFileSync(rollout(i),jsonl([{type:'session_meta',payload:{id:ids[owner]}},
    {type:'turn_context',payload:{turn_id:'a',model:'gpt-6.3-astra'}},
    ...(i===1 ? [detail] : [
      count(100000,50000,10000,95000),
      {type:'compacted',payload:{summary:'x'.repeat(280000)}},
      count(100000,50000,10000,13000),
      count(100000,50000,10000,89000),
      {type:'compacted',payload:{}},
      count(100000,50000,10000,19000)
    ]),usage,usage]));
}
mkdirSync(dir);
try{
  mkdirSync(day,{recursive:true});
  createLog(0,0,count(100000,50000,10000,34000));
  createLog(1,1,count(200000,0,10000,87000));
  createLog(2,0,count(100000,50000,10000,34000)); // wrong header
  copyFileSync(join(root,'quota-bar.mjs'),file('quota-bar.mjs'));
  const session=await browser.newBrowserCDPSession();
  const args=(await session.send('Browser.getBrowserCommandLine')).arguments;
  const profile=args.find(a=>a.startsWith('--user-data-dir=')).slice('--user-data-dir='.length);
  const portFile=join(profile,'DevToolsActivePort');
  await until(portFile,5000);
  const port=Number(readFileSync(portFile,'utf8').split('\n')[0]);
  const pid=(await session.send('SystemInfo.getProcessInfo')).processInfo.find(p=>p.type==='browser').id;
  const url='about:blank#'+key;
  const page=await browser.newPage({viewport:{width:1500,height:820}});
  page.setDefaultTimeout(7000);
  await page.goto(url);
  const html='<style>body{margin:0}.h-toolbar-sm{display:flex;align-items:center;height:36px;padding:0 132px 0 8px}</style>'+
    '<div data-app-shell-frame data-app-shell-application-menu-bar><div class="h-toolbar-sm"><div style="width:218px">Menu</div></div></div>';
  const thread = `<aside><div data-app-action-sidebar-thread-row data-app-action-sidebar-thread-host-id="local" data-app-action-sidebar-thread-active="true" aria-current="page" data-sidebar-archive-thread-id="${ids[0]}"></div></aside>
    <section data-app-shell-active-page="true"><div data-composer-placement="thread"><div data-above-composer-conversation-id="${ids[0]}"></div></div></section>`;
  await page.setContent(html+thread);
  await page.evaluate(()=>{
    const windowData=(used,minutes,reset)=>({used_percent:used,limit_window_seconds:minutes*60,reset_at:reset});
    const data={rate_limit:{primary_window:windowData(7,300,2000000000),
      secondary_window:windowData(37,10080,2000001000)},credits:{balance:'62100.98'},
      rate_limit_reset_credits:{available_count:2}};
    window.reads=0;
    window.activeQuery={queryKey:['rate-limit-status','mock',null],isActive:()=>true,
      state:{data,dataUpdatedAt:1},options:{async queryFn({signal}){
        signal.throwIfAborted();
        window.reads++;
        return data;
      }}};
    const cache={findAll:({queryKey})=>queryKey[0]==='rate-limit-status'?[window.activeQuery]:[]};
    const client={getQueryCache:()=>cache,getQueryData:()=>data};
    window.__codexRoot={_internalRoot:{current:{memoizedProps:{client}}}};
  });
  worker=spawn(exe,['--fixture',String(pid),String(port),url],{cwd:dir,windowsHide:true,stdio:'inherit'});
  exit=new Promise((resolve,reject)=>{worker.once('exit',resolve);worker.once('error',reject)});
  await until(file('ready'),30000);
  const bar=page.locator('[data-gptbubble-quota]');
  const meter=bar.locator('.meter');
  async function single(){
    await meter.waitFor({state:'visible'});
    assert.equal(await bar.count(),1);
    assert.equal(await bar.locator('.value').innerText(),'63%');
  }
  await single();
  await meter.dblclick();
  assert.match(await bar.locator('.available').innerText(),/可用额度\s*62,101/);
  const indicator=bar.locator('.context');
  const expectContext=async pct=>{
    await indicator.getByText(pct,{exact:true}).waitFor({state:'visible'});
    const rect=await bar.boundingBox();
    assert.ok(Math.abs(rect.x+rect.width/2-750)<1);
  };
  await expectContext('34%');
  assert.match(await bar.locator('.session .total-tokens').innerText(),/110,000/);
  assert.match(await bar.locator('.session .cost').innerText(),/20.50 点 · 0.82 USD/);
  assert.match(await bar.locator('.session .cache').innerText(),/50%/);
  const history=bar.locator('.compressions');
  assert.equal(await history.evaluate(e=>e.open),false);
  assert.match(await history.innerText(),/上下文压缩 2 次\s*最近 89% → 19%/);
  await history.locator('summary').click();
  await history.locator('.growth').waitFor();
  assert.match(await history.innerText(),/净变化 \+15,000 Token/);
  assert.equal(await history.locator('.compression-item').count(),2);
  assert.match(await history.locator('.compression-item').first().innerText(),/释放 70,000/);
  assert.match(await history.locator('.compression-item').last().innerText(),/释放 82,000/);
  await bar.getByText('刷新用量',{exact:true}).click();
  await until(file('updated'),8000);
  const requests=()=>readFileSync(file('queries'),'utf8').trim().split(/\r?\n/).length;
  assert.equal(await page.evaluate(()=>window.reads),2);
  assert.equal(requests(),1);
  assert.equal(await bar.locator('.badge').getAttribute('data-tone'),'normal');
  // Simulate a desktop quota notification, then an unavailable desktop API.
  await page.evaluate(()=>{
    window.activeQuery.state.data.rate_limit.secondary_window.used_percent=38;
    window.activeQuery.state.dataUpdatedAt++;
  });
  await bar.getByText('62%',{exact:true}).waitFor({state:'visible'});
  assert.equal(await page.evaluate(()=>window.reads),3);
  assert.equal(requests(),1);
  if(process.argv.includes('--stress')){
    // Exercise real socket creation/cleanup against the local fixture only.
    const samples=[];
    for(let i=1;i<=24;i++){
      const used=38+(i%2);
      await page.evaluate(n=>{window.activeQuery.state.data.rate_limit.secondary_window.used_percent=n},used);
      await meter.click({button:'right'});
      await bar.getByText('刷新用量',{exact:true}).click();
      await bar.getByText((100-used)+'%',{exact:true}).waitFor({state:'visible'});
      if(i%4===0){
        const sample=execFileSync('pwsh.exe',['-NoLogo','-NoProfile','-NonInteractive','-Command',
          'Get-Process -Id '+worker.pid+' | Select-Object HandleCount,PrivateMemorySize64 | ConvertTo-Json -Compress'
        ],{windowsHide:true,encoding:'utf8'});
        samples.push({refresh:i,...JSON.parse(sample)});
      }
    }
    assert.equal(await page.evaluate(()=>window.reads),27);
    assert.equal(requests(),1);
    console.table(samples);
  }
  const move=async (composer,row)=>page.evaluate(([id,active])=>{
    document.querySelector('[data-above-composer-conversation-id]').setAttribute('data-above-composer-conversation-id',id);
    document.querySelector('[data-sidebar-archive-thread-id]').setAttribute('data-sidebar-archive-thread-id',active);
  },[ids[composer],ids[row]]);
  await indicator.dblclick();
  await bar.locator('.session').waitFor({state:'visible'});
  await move(1,0);
  await indicator.waitFor({state:'hidden',timeout:300});
  assert.equal(await bar.locator('.session').count(),0);
  await delay(1150);
  assert.equal(await indicator.isVisible(),false);
  await move(1,1);
  await expectContext('87%');
  await indicator.dblclick();
  assert.equal(await history.count(),0);
  assert.match(await bar.locator('.session .cost').innerText(),/50\.00 点 · 2\.00 USD/);
  assert.match(await bar.locator('.session .turn-cost').innerText(),/50\.00 点 · 2\.00 USD/);
  assert.doesNotMatch(await bar.locator('.session').innerText(),/110,000/);
  appendFileSync(rollout(0),jsonl([count(120000,50000,10000,41000)]));
  await delay(1150);
  await expectContext('87%');
  await move(2,2);
  await delay(1200);
  assert.equal(await indicator.isVisible(),false);
  await move(0,0);
  await move(1,1);
  await move(0,0);
  await expectContext('41%');
  await meter.dblclick();
  assert.equal(await history.evaluate(e=>e.open),false);
  await history.locator('summary').click();
  await history.locator('.growth').waitFor();
  assert.match(await history.innerText(),/净变化 \+22,000/);
  appendFileSync(rollout(0),jsonl([count(125000,50000,10000,42000)]));
  await expectContext('42%');
  assert.equal(await history.evaluate(e=>e.open),true);
  assert.match(await history.innerText(),/净变化 \+23,000/);
  await page.evaluate(()=>document.querySelector('[data-app-shell-active-page]').setAttribute('data-app-shell-active-page','false'));
  await indicator.waitFor({state:'hidden',timeout:300});
  await page.evaluate(()=>{ window.__codexRoot=null; });
  await meter.click({button:'right'});
  await bar.getByText('刷新用量',{exact:true}).click();
  await bar.getByText('63%',{exact:true}).waitFor({state:'visible'});
  assert.equal(requests(),2);
  await page.evaluate(()=>{window.row=document.querySelector('.h-toolbar-sm');window.row.remove()});
  const fallback=await until(file('bubble'),8000);
  assert.ok(fallback>4200&&fallback<6500);
  assert.equal(await bar.count(),0);
  await page.evaluate(()=>document.querySelector('[data-app-shell-frame]').prepend(window.row));
  const recovered=await until(file('recovered'),4500);
  await single();
  await page.reload();
  await page.setContent(html);
  await single();
  await meter.click({button:'right'});
  await bar.getByText('退出本次增强',{exact:true}).click();
  await bar.waitFor({state:'detached'});
  assert.equal(await Promise.race([exit,delay(8000,-1,{ref:false})]),0);
  console.log('PASS session totals, per-turn prices, switch isolation, native refresh, fallback, navigation and exit',{fallback,recovered});
}finally{
  if(worker&&worker.exitCode==null){
    writeFileSync(file('stop'),'1');
    await Promise.race([exit,delay(8000,-1,{ref:false})]);
  }
  await browser.close();
  for(const name of ['stop','ready','recovered','bubble','updated','queries','quota-bar.mjs']){
    if(existsSync(file(name)))unlinkSync(file(name));
  }
  for(const i of ids.keys())if(existsSync(rollout(i)))unlinkSync(rollout(i));
  for(const sub of [day,file('sessions/2026/12'),file('sessions/2026'),file('sessions'),dir])if(existsSync(sub))rmdirSync(sub);
}
