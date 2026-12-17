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
