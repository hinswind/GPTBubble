// Compatibility bridge for the same isolated toolbar as native/src/session.rs.
// Never accept a path from the page or return chat text to the renderer.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';

const validId = /^[a-f0-9]{8}-[a-f0-9]{4}-7[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const natural = x => Number.isSafeInteger(x) && x >= 0;
const maxLine = 128 * 1024;
const usage = t => {
  if (!t) return null;
  const {input_tokens:i, cached_input_tokens:c=0, output_tokens:o, total_tokens:n} = t;
  return [i,c,o,n].every(natural) && c<=i && i+o===n ? [i,c,o] : null;
};

// Same bundled rate snapshot as the native helper. Unknown model => no estimate.
const rates = new Map();
function rate(models, usd, credits) {
  for (const model of models.split(' ')) rates.set('gpt-'+model, {usd,credits});
}
rate('6.3-astra 6.2-astra',[8,.4,40],[200,10,1000]);
rate('6-astra',[10,1,50],[250,25,1250]);
rate('6.2-sol 6.1-sol',[2,.1,10],[50,2.5,250]);
rate('6-sol',[2,.2,10],[50,5,250]);
rate('6.1-terra',[1,.05,5],[25,1.25,125]);
rate('6-luna',[.1,.01,.5],[2.5,.25,12.5]);
rate('5.6-sol',[5,.5,30],[125,12.5,750]);
rate('5.6-terra',[2,.2,12],[50,5,300]);
rate('5.6-luna',[.2,.02,1.2],[5,.5,30]);
rate('5.5',[5,.5,30]);
rate('5.4',[2.5,.25,15]);
rate('5.3-codex 5.2',[1.75,.175,14],[43.75,4.375,350]);
function addCost(prev, model, [i,c,o]) {
  const r = rates.get(model);
  if (!r || prev===null) return null;
  const cost = ([a,b,d],large=false) =>
    (((i-c)*a+c*b)*(large?2:1)+o*d*(large?1.5:1))/1e6;
  return {usd:(prev?.usd??0)+cost(r.usd,i>272000),
    credits:r.credits && prev?.credits!==null ? (prev?.credits??0)+cost(r.credits) : null};
}

class Stats {
  total = [0,0,0];
  context = null;
  compactions = [];
  begin(p) {
    if (typeof p.turn_id==='string' && p.turn_id!==this.turnId) {
      this.turnId=p.turn_id;
      this.turn=this.model=undefined;
    }
  }
  record(line,id,first,oversized) {
    const head=line.toString('utf8',0,256).split('"payload"')[0];
    if (!first && /"type"\s*:\s*"compacted"/.test(head)) {
      this.compactions.push([this.context,null]);
      this.context=null;
      return;
    }
    if (!first && (oversized || !/"(token_usage_record|token_count|turn_context|task_started|session_meta)"/.test(line.toString('utf8',0,256)))) return;
    const {type,payload:p}=JSON.parse(line.toString('utf8'));
    if (first) {
      if (oversized || type!=='session_meta' || p?.id!==id) throw Error('header');
      return;
    }
    if (type==='session_meta' || (type==='token_usage_record' && p?.thread_id!==id)) throw Error('identity');
    if (type==='turn_context' || (type==='event_msg' && p?.type==='task_started')) {
      this.begin(p);
      if (type==='turn_context') this.model=p.model;
      return;
    }
    const response=type==='token_usage_record';
    if (!response && !(type==='event_msg' && p?.type==='token_count')) return;
    const info=p.info;
    const total=usage(response?p.thread_token_usage:info?.total_token_usage);
    if (!total) return;
    if (!response) {
      const used=info.last_token_usage?.total_tokens, capacity=info.model_context_window;
      this.context=natural(used) && natural(capacity) && capacity>0 ? [used,capacity] : null;
      const last=this.compactions.at(-1);
      if (last && !last[1]) last[1]=this.context;
      if (this.records) return;
    }
    const delta=total.map((v,k)=>v-this.total[k]);
    if (!delta.every(natural) || delta[1]>delta[0]) return;
    if (response) this.records=true;
    if (!(delta[0]+delta[2])) return;
    if (response) this.begin(p);
    const actual=usage(p.usage);
    const model=response ? (actual && actual.every((v,k)=>v===delta[k]) ? p.model : null) : this.model;
    this.total=total;
    this.all=addCost(this.all,model,delta);
    this.turn=addCost(this.turn,model,delta);
  }
  view() {
    const [input,cached,output]=this.total;
    return input+output ? {input,cached,output,tokens:input+output,context:this.context,
      compactions:this.compactions,all:this.all??null,turn:this.turn??null} : null;
  }
}

function resolveFile(root,id) {
  if (!path.isAbsolute(root)) return;
  const timestamp=parseInt(id.slice(0,13).replace('-',''),16);
  let found;
  for (const delta of [0,-1,1]) {
    const date=new Date(timestamp+delta*86400000).toISOString().slice(0,10).split('-');
    const dir=path.join(root,...date);
    if (!fs.existsSync(dir)) continue;
    const real=fs.realpathSync(dir);
    if (path.relative(fs.realpathSync(root),real)!==date.join(path.sep)) continue;
    for (const entry of fs.readdirSync(real,{withFileTypes:true})) {
      if (!entry.isFile() || !entry.name.startsWith('rollout-') || !entry.name.endsWith('-'+id+'.jsonl')) continue;
      if (found) return;
      found=path.join(real,entry.name);
    }
  }
  return found;
}

class Cursor {
  stats=new Stats();
  offset=0;
  length=0;
  line=Buffer.alloc(maxLine);
  read(file,id) {
    const meta=fs.lstatSync(file);
    if (!meta.isFile() || meta.isSymbolicLink()) throw Error('not regular');
    if (this.ino!==meta.ino || this.created!==meta.birthtimeMs || meta.size<this.offset ||
        (meta.size===this.offset && this.modified!==meta.mtimeMs)) {
      this.stats=new Stats();
      this.header=false;
      this.offset=this.length=0;
      this.ino=meta.ino;
      this.created=meta.birthtimeMs;
    }
    this.modified=meta.mtimeMs;
    if (meta.size===this.offset) return this.stats.view();
    const fd=fs.openSync(file,'r');
    try {
      if (fs.fstatSync(fd).ino!==meta.ino) throw Error('changed');
      const block=Buffer.allocUnsafe(65536);
      const end=performance.now()+70;
      while (this.offset<meta.size) {
        const n=fs.readSync(fd,block,0,Math.min(block.length,meta.size-this.offset),this.offset);
        if (!n) break;
        for (let i=0;i<n;) {
          const nl=block.subarray(i,n).indexOf(10);
          const size=nl<0?n-i:nl;
          const room=Math.max(0,maxLine-this.length);
          if (room) block.copy(this.line,this.length,i,i+Math.min(room,size));
          this.length+=size;
          i+=size;
          if (nl<0) break;
          this.stats.record(this.line.subarray(0,this.length),id,!this.header,this.length>maxLine);
          this.header=true;
          this.length=0;
          i++;
        }
        this.offset+=n;
        if (performance.now()>end && this.offset<meta.size) return null;
      }
      return this.stats.view();
    } finally { fs.closeSync(fd); }
  }
}

export class SessionUsage {
  constructor(root=path.join(process.env.CODEX_HOME||path.join(os.homedir(),'.codex'),'sessions')) {
    this.root=root;
  }
  snapshot(key) {
    if (!key || typeof key.id!=='string' || !validId.test(key.id) || !natural(key.epoch)) {
      this.binding=null;
      return null;
    }
    const {id,epoch}=key;
    if (this.binding?.id!==id) this.binding={id,retry:0};
    const b=this.binding;
    try {
      if (!b.file && Date.now()>=b.retry) {
        b.retry=Date.now()+3000;
        b.file=resolveFile(this.root,id);
        b.cursor=new Cursor();
      }
      return b.file ? {id,epoch,stats:b.cursor.read(b.file,id)} : null;
    } catch {
      this.binding={id,retry:Date.now()+3000};
      return null;
    }
  }
}
