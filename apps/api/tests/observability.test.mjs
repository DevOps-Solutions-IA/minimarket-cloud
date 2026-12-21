import test from "node:test";
import assert from "node:assert/strict";
import {OperationalMetrics} from "../../../dist/api/observability.js";
test("bounded route labels, histogram and no user-provided values",()=>{
 const m=new OperationalMetrics(["/v1/catalog","/v1/cash/checkout"]);
 m.observeHttp("/v1/catalog","GET",200,10);m.observeHttp("/v1/catalog","GET",200,30);
 for(let i=0;i<1000;i++)m.observeHttp("/private/"+i,"token-"+i,500,3000);
 m.observeHttp("/v1/catalog","GET",200,NaN);
 const x=m.snapshot();assert.equal(x.http.length,2);
 const row=x.http.find(x=>x.key==="/v1/catalog GET 2xx");
 assert.equal(row.count,2);assert.equal(row.histogram.reduce((a,b)=>a+b),2);assert.equal(row.histogram[0],1);assert.equal(row.histogram[2],1);
 assert.doesNotMatch(JSON.stringify(x),/\/private\/|token-/);
});
test("worker alert opens on third failure, deduplicates, and resolves on success",()=>{
 const events=[],m=new OperationalMetrics([],x=>events.push(x));
 for(let i=0;i<5;i++)m.observeWorker("cart_expiry",false,1);
 assert.equal(events.length,1);assert.equal(events[0].state,"OPEN");
 m.observeWorker("cart_expiry",true,1);m.observeWorker("cart_expiry",true,1);
 assert.equal(events.length,2);assert.equal(events[1].state,"RESOLVED");
 m.flush();assert.equal(events.at(-1).workers.cart_expiry.failed,5);assert.equal(events.at(-1).workers.cart_expiry.consecutiveFailures,0);
});
import {WorkerIncidents,classifyWorkerFailure} from "../../../dist/api/worker-incidents.js";
test("classifies allowlisted SQLSTATE and Prisma errors without raw message",()=>{
 assert.equal(classifyWorkerFailure({code:"P2010",meta:{code:"55P03"}}),"LOCK_TIMEOUT");
 assert.equal(classifyWorkerFailure({code:"P2010",meta:{code:"57014"}}),"STATEMENT_TIMEOUT");
 assert.equal(classifyWorkerFailure({code:"P2024"}),"POOL_TIMEOUT");
 assert.equal(classifyWorkerFailure({code:"P2028"}),"TRANSACTION_TIMEOUT");
 assert.equal(classifyWorkerFailure({code:"P2010",meta:{code:"40P01"}}),"DEADLOCK");
 assert.equal(classifyWorkerFailure({code:"P2034"}),"SERIALIZATION");
 assert.equal(classifyWorkerFailure({code:"P1001"}),"CONNECTION");
 assert.equal(classifyWorkerFailure({message:"private secret"}),"OTHER");
});
test("outage queues incident, retry reuses ID and recovery is journaled once",async()=>{
 const emitted=[],writes=[];let fail=true;
 const m=new WorkerIncidents(async e=>{writes.push(e);if(fail)throw Error("private secret");},e=>emitted.push(e));
 m.observe("cart_expiry",false,12,{code:"P2024",message:"private secret"});
 await m.flush();assert.equal(m.snapshot().pending,1);
 fail=false;await m.flush();assert.equal(writes[0].id,writes[1].id);
 m.observe("cart_expiry",true,3);m.observe("cart_expiry",true,3);
 await m.flush();assert.equal(writes.length,3);assert.equal(writes[2].state,"RECOVERED");
 assert.deepEqual(m.snapshot(),{pending:0,dropped:0});assert.doesNotMatch(JSON.stringify(emitted),/private secret/);
});
test("incident buffer overflow explicitly disclosed; one flush in flight",async()=>{
 const events=[];let release;const wait=new Promise(r=>release=r);
 const m=new WorkerIncidents(async()=>wait,e=>events.push(e),1);
 m.observe("inventory_alerts",false,1);m.observe("inventory_alerts",false,2);
 assert.deepEqual(m.snapshot(),{pending:1,dropped:1});
 assert.ok(events.some(e=>e.event==="worker_incident_buffer_overflow"));
 const a=m.flush(),b=m.flush();assert.equal(a,b);release();await a;assert.equal(m.snapshot().pending,0);
});

import {randomUUID,createHash} from "node:crypto";
import {traceContext} from "../../../dist/api/trace-context.js";
import {IncidentSpool} from "../../../dist/api/incident-spool.js";
import {mkdtempSync,rmSync,readdirSync,readFileSync,chmodSync,symlinkSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {spawn,execFileSync} from "node:child_process";
import {once} from "node:events";
test("strict v00 trace context creates a new child and rejects malformed or zero identity",()=>{
 const tid="a".repeat(32),sid="b".repeat(16);
 const child=traceContext("00-"+tid+"-"+sid+"-01");
 assert.equal(child.traceId,tid);assert.equal(child.parentSpanId,sid);assert.notEqual(child.spanId,sid);
 for(const value of [undefined,["00-"+tid+"-"+sid+"-01"],"00-"+"0".repeat(32)+"-"+sid+"-01","00-"+tid+"-"+"0".repeat(16)+"-00","ff-"+tid+"-"+sid+"-01","00-"+tid.toUpperCase()+"-"+sid+"-01","00-"+tid+"-"+sid+"-01,secret"]){
  const root=traceContext(value);assert.equal(root.parentSpanId,null);assert.notEqual(root.traceId,tid);assert.match(root.traceId,/^[0-9a-f]{32}$/);
 }
});
test("actual worker incident is fsynced before SIGKILL and recovered by independent collector",async()=>{
 const root=mkdtempSync(join(tmpdir(),"minimarket-b18-spool-"));
 const code=`import {IncidentSpool} from './dist/api/incident-spool.js';import {WorkerIncidents} from './dist/api/worker-incidents.js';const s=new IncidentSpool(process.argv[1]);const w=new WorkerIncidents(async()=>{throw Error('DB unavailable')},()=>{},128,e=>s.append(e));w.observe('cart_expiry',false,12,{code:'P1001',message:'secret'});await w.flush();console.log('ready');setInterval(()=>{},1000);`;
 const child=spawn(process.execPath,["--input-type=module","-e",code,root],{stdio:["ignore","pipe","pipe"]});
 const closed=once(child,"close");let timeout;
 try{
  await Promise.race([once(child.stdout,"data").then(([v])=>assert.match(String(v),/ready/)),new Promise((_,reject)=>{timeout=setTimeout(()=>reject(Error("child failed to start")),5000);})]);clearTimeout(timeout);
  child.kill("SIGKILL");assert.deepEqual(await closed,[null,"SIGKILL"]);
  const file=readdirSync(root).find(f=>f.endsWith(".jsonl"));assert.ok(file);assert.equal(readdirSync(root).filter(f=>f.endsWith(".seal.json")).length,0);
  assert.doesNotMatch(readFileSync(join(root,file),"utf8"),/secret/);
  const args=["services/observability-collector/collector.py","--source-id",file,"--source",join(root,file),"--db",join(root,"collector.sqlite")];
  assert.equal(JSON.parse(execFileSync("python3",args)).accepted,1);
  assert.equal(JSON.parse(execFileSync("python3",args)).accepted,0);
  const counts=execFileSync("python3",["-c","import sqlite3,sys;c=sqlite3.connect(sys.argv[1]);print(c.execute('SELECT count(*) FROM alert_intents').fetchone()[0])",join(root,"collector.sqlite")],{encoding:"utf8"}).trim();
  assert.equal(counts,"1");
 }finally{clearTimeout(timeout);if(child.exitCode===null&&child.signalCode===null){child.kill("SIGKILL");await closed;}rmSync(root,{recursive:true,force:true});}
});
test("spool requires private real directory and reports unavailable without hiding worker failure",async()=>{
 const root=mkdtempSync(join(tmpdir(),"minimarket-b18-private-")),link=root+"-link";
 try{
  chmodSync(root,0o755);assert.throws(()=>new IncidentSpool(root),/DIRECTORY_INVALID/);chmodSync(root,0o700);
  symlinkSync(root,link);assert.throws(()=>new IncidentSpool(link),/DIRECTORY_INVALID/);
  const spool=new IncidentSpool(root);spool.close();
  const events=[], writes=[];const worker=new WorkerIncidents(async e=>{writes.push(e);},e=>events.push(e),128,e=>spool.append(e));
  worker.observe("cart_expiry",false,2,{code:"P1001"});await worker.flush();
  assert.ok(events.some(e=>e.event==="worker_incident_spool_unavailable"));assert.equal(writes.length,1);
 }finally{rmSync(link,{force:true});rmSync(root,{recursive:true,force:true});}
});

test("bounded worker spool rotates and seals exact closed segments without deleting files",()=>{
 const root=mkdtempSync(join(tmpdir(),"minimarket-b18-rotation-"));
 try{
  assert.throws(()=>new IncidentSpool(root,0),/LIMIT_INVALID/);
  const spool=new IncidentSpool(root,1024),ids=[];
  for(let i=0;i<18;i++){
   const id=randomUUID();ids.push(id);spool.append({id,instanceId:randomUUID(),worker:"cart_expiry",state:"FAILED",category:"LOCK_TIMEOUT",durationMs:i});
  }
  spool.close();spool.close();
  const files=readdirSync(root).filter(f=>f.endsWith(".jsonl"));
  assert.ok(files.length>1);const seen=[];
  for(const f of files){
   const raw=readFileSync(join(root,f)),seal=JSON.parse(readFileSync(join(root,f+".seal.json"),"utf8"));
   const lines=raw.toString("utf8").trimEnd().split("\n").map(JSON.parse);
   assert.ok(raw.length<=1024);assert.deepEqual(seal,{version:1,segment:f,bytes:raw.length,events:lines.length,sha256:createHash("sha256").update(raw).digest("hex")});
   seen.push(...lines.map(e=>e.id));
  }
  assert.deepEqual(seen.sort(),ids.sort());assert.equal(readdirSync(root).length,files.length*2);
 }finally{rmSync(root,{recursive:true,force:true});}
});
