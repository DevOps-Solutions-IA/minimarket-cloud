// B21 isolated laboratory only. Invoked by apps/api/tests/lab.py with synthetic fixture credentials.
import assert from "node:assert/strict";
import {randomUUID} from "node:crypto";
import {writeFileSync,statfsSync} from "node:fs";
import {loadavg,freemem,totalmem,cpus} from "node:os";
import {Database} from "../../dist/api/db.js";
import {performance} from "node:perf_hooks";
import {setTimeout as sleep} from "node:timers/promises";
import {Prisma,PrismaClient} from "@prisma/client";
import {createApi} from "../../dist/api/app.js";
const ids=JSON.parse(process.env.FIXTURE_IDS??"null");
const output=process.env.BENCHMARK_OUTPUT;
const stable=Number(process.env.BENCHMARK_STABLE??"15"),burst=Number(process.env.BENCHMARK_BURST??"5");
if(!ids||!output||!process.env.FIXTURE_OWNER_URL||!Number.isInteger(stable)||stable<1||stable>1800||!Number.isInteger(burst)||burst<1||burst>60)throw new Error("Explicit isolated laboratory parameters required");
const db=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_OWNER_URL}}});
const t=ids.tenant,s=ids.store;
let app;
const samples=[],requested=new Set(),ack=new Map(),errors={};
const resources=[],databaseSamples=[];
let sampling,telemetryErrors=0,phase="stable";
async function sampleDatabase(){
 let stage="database";
 try{
  const [r]=await db.$transaction(async tx=>{
   await tx.$executeRaw`SET LOCAL statement_timeout = '1500ms'`;
   return tx.$queryRaw(Prisma.sql`SELECT pg_database_size(current_database())::text AS db_bytes,
    d.xact_commit::text,d.xact_rollback::text,d.blks_read::text,d.blks_hit::text,d.deadlocks::text,d.temp_bytes::text,
    (SELECT count(*)::int FROM pg_stat_activity WHERE datname=current_database() AND state='active') AS active_connections,
    (SELECT count(*)::int FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock') AS lock_waiters,
    (SELECT count(*)::int FROM retail.suspended_cart WHERE status='HELD') AS held_carts,
    (SELECT count(*)::int FROM retail.document_delivery_job WHERE status IN ('PENDING','RETRY','UNCERTAIN','CLAIMED')) AS unresolved_documents,
    (SELECT count(*)::int FROM retail.offline_sale_lease l WHERE NOT EXISTS(SELECT 1 FROM retail.offline_sale_resolution x WHERE x.tenant_id=l.tenant_id AND x.store_id=l.store_id AND x.request_id=l.request_id)) AS unresolved_offline
   FROM pg_stat_database d WHERE d.datname=current_database()`);
  },{timeout:2000,maxWait:1000});
  stage="host";
  const disk=statfsSync(process.cwd(),{bigint:true});
  stage="sample";
  databaseSamples.push({elapsed:performance.now(),phase,...r,host:{loadavg:loadavg(),freeMemory:freemem(),totalMemory:totalmem(),logicalCpuCount:cpus().length,workspaceAvailableBytes:(disk.bavail*disk.bsize).toString()},workers:app.get(Database).metrics.snapshot().workers,incidentBuffer:app.get(Database).incidents.snapshot()});
 }catch{telemetryErrors++;console.error(JSON.stringify({event:"benchmark_telemetry_failed",stage}));}
}
function scheduleSample(){
 if(!sampling)sampling=sampleDatabase().finally(()=>{sampling=undefined;});
}

const measureResource=()=>({elapsed:performance.now(),rss:process.memoryUsage().rss,cpu:process.cpuUsage()});
try{
 // Bulk synthetic history is fixture creation, not a measured production ingest.
 await db.$transaction(async tx=>{
  await tx.$executeRaw(Prisma.sql`INSERT INTO retail.product(tenant_id,id,sku,name,base_unit)
   SELECT ${t}::uuid,md5(${t}||':bench:'||g)::uuid,'BENCH-'||g,'Synthetic item '||g,'EACH' FROM generate_series(1,10000) g`);
  await tx.$executeRaw(Prisma.sql`INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor)
   SELECT tenant_id,${s}::uuid,id,1,100 FROM retail.product WHERE tenant_id=${t}::uuid AND sku LIKE 'BENCH-%'`);
  await tx.$executeRaw(Prisma.sql`INSERT INTO retail.current_price SELECT tenant_id,store_id,product_id,version FROM retail.product_price WHERE tenant_id=${t}::uuid AND product_id IN(SELECT id FROM retail.product WHERE tenant_id=${t}::uuid AND sku LIKE 'BENCH-%')`);
  await tx.$executeRaw(Prisma.sql`INSERT INTO retail.stock_balance(tenant_id,store_id,product_id,on_hand,version)
   SELECT tenant_id,${s}::uuid,id,100000,10 FROM retail.product WHERE tenant_id=${t}::uuid AND sku LIKE 'BENCH-%'`);
  await tx.$executeRaw(Prisma.sql`INSERT INTO retail.stock_movement(tenant_id,store_id,product_id,request_id,actor_id,kind,quantity,reason,physical_delta,reserved_delta,physical_after,reserved_after,balance_version)
   SELECT p.tenant_id,${s}::uuid,p.id,gen_random_uuid(),${ids.admin}::uuid,'RECEIVE',10000,'synthetic benchmark history',10000,0,g*10000,0,g FROM retail.product p CROSS JOIN generate_series(1,10) g WHERE p.tenant_id=${t}::uuid AND p.sku LIKE 'BENCH-%'`);
 },{timeout:120000,maxWait:5000});
 const [seed]=await db.$queryRaw(Prisma.sql`SELECT (SELECT count(*) FROM retail.product WHERE tenant_id=${t}::uuid AND sku LIKE 'BENCH-%') AS skus,(SELECT count(*) FROM retail.stock_movement WHERE tenant_id=${t}::uuid AND reason='synthetic benchmark history') AS movements`);
 assert.equal(seed.skus,10000n);assert.equal(seed.movements,100000n);
 const actors=Array.from({length:30},(_,i)=>({id:randomUUID(),name:"benchmark-"+i,register:randomUUID(),product:randomUUID()}));
 const supplier=randomUUID();
 await db.$executeRaw(Prisma.sql`INSERT INTO retail.supplier(tenant_id,id,name) VALUES(${t}::uuid,${supplier}::uuid,'Synthetic benchmark supplier')`);
 for(let i=0;i<actors.length;i++){
  const a=actors[i];
  await db.$executeRaw(Prisma.sql`INSERT INTO retail.staff(tenant_id,id,role) VALUES(${t}::uuid,${a.id}::uuid,'CASHIER')`);
  await db.$executeRaw(Prisma.sql`INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES(${t}::uuid,${s}::uuid,${a.id}::uuid)`);
  await db.$executeRaw(Prisma.sql`INSERT INTO retail.credential(tenant_id,staff_id,username,password_hash) SELECT ${t}::uuid,${a.id}::uuid,${a.name},password_hash FROM retail.credential WHERE tenant_id=${t}::uuid AND staff_id=${ids.cashier}::uuid`);
  if(i<10){
   const order=randomUUID(),receipt=randomUUID();
   await db.$transaction(async tx=>{
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES(${t}::uuid,${s}::uuid,${a.register}::uuid,${a.name})`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.product(tenant_id,id,sku,name,base_unit) VALUES(${t}::uuid,${a.product}::uuid,${"TRACKED-"+i},${"Tracked "+i},'EACH')`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES(${t}::uuid,${s}::uuid,${a.product}::uuid,1,100)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.current_price VALUES(${t}::uuid,${s}::uuid,${a.product}::uuid,1)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(${t}::uuid,${s}::uuid,${a.product}::uuid)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum) VALUES(${t}::uuid,${s}::uuid,${a.product}::uuid,0,1000000)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.purchase_order(tenant_id,store_id,id,supplier_id,actor_id) VALUES(${t}::uuid,${s}::uuid,${order}::uuid,${supplier}::uuid,${ids.admin}::uuid)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.purchase_line(tenant_id,store_id,order_id,product_id,ordered,received,unit_cost_minor,received_cost_minor) VALUES(${t}::uuid,${s}::uuid,${order}::uuid,${a.product}::uuid,1000000,1000000,50,50000000)`);
    await tx.$executeRaw(Prisma.sql`INSERT INTO retail.purchase_receipt(tenant_id,store_id,id,order_id,product_id,actor_id,quantity,cost_minor,batch) VALUES(${t}::uuid,${s}::uuid,${receipt}::uuid,${order}::uuid,${a.product}::uuid,${ids.admin}::uuid,1000000,50000000,'benchmark')`);
    await tx.$queryRaw(Prisma.sql`SELECT retail.apply_stock_movement(${t}::uuid,${s}::uuid,${a.product}::uuid,${receipt}::uuid,${ids.admin}::uuid,'RECEIVE',1000000,'benchmark tracked stock')::text`);
   });
  }
 }
 app=await createApi();await app.listen(0,"127.0.0.1");const url=await app.getUrl();
 async function http(path,token,body){
  const r=await fetch(url+path,{method:body?"POST":"GET",headers:{...(token?{authorization:"Bearer "+token}:{}),...(body?{"content-type":"application/json"}:{})},...(body?{body:JSON.stringify(body)}:{}),signal:AbortSignal.timeout(10000)});
  return {status:r.status,body:await r.json()};
 }
 for(let i=0;i<actors.length;i++){
  const a=actors[i],r=await http("/v1/auth/login",null,{tenantId:t,storeId:s,username:a.name,password:process.env.FIXTURE_PASSWORD});
  assert.equal(r.status,200);a.token=r.body.accessToken;
  if(i<10){const opened=await http("/v1/cash/open",a.token,{registerId:a.register,requestId:randomUUID(),openingMinor:"0"});assert.equal(opened.status,200);a.shift=opened.body.id;}
 }
 let stop=false;
 async function timed(operation,a,path,body){
  const start=performance.now();let result,unexpected=true;
  try{result=await http(path,a.token,body);unexpected=result.status!==200;if(unexpected)errors[result.body?.code??String(result.status)]=(errors[result.body?.code??String(result.status)]??0)+1;}
  catch{errors.TRANSPORT=(errors.TRANSPORT??0)+1;}
  samples.push({phase,operation,latency_ms:performance.now()-start,unexpected_error:unexpected});
  return result;
 }
 async function runPhase(name,seconds){
  phase=name;stop=false;const start=performance.now(),until=start+seconds*1000;let finished;
  const timer=setInterval(()=>resources.push(measureResource()),1000);timer.unref();
  scheduleSample();const dbTimer=setInterval(scheduleSample,10000);dbTimer.unref();
  try{
   await Promise.all(actors.map(async(a,i)=>{
    let cursor="",j=0;
    while(!stop&&performance.now()<until){
     if(samples.length>=990000){stop=true;break;}
     if(i<10){
      const requestId=randomUUID(),body={shiftId:a.shift,requestId,receivedMinor:"100",lines:[{product_id:a.product,quantity:"1",price_version:"1"}]};
      requested.add(requestId);const r=await timed("checkout",a,"/v1/cash/checkout",body);
      if(r?.status===200){ack.set(requestId,r.body.id);if(++j%10===0){const replay=await timed("checkout",a,"/v1/cash/checkout",body);if(replay?.status===200&&replay.body.id!==r.body.id)throw new Error("Replay identity diverged");}}
     }else{
      const r=await timed("catalog",a,"/v1/catalog?limit=50"+(cursor?"&after="+cursor:""));
      if(r?.status===200&&Array.isArray(r.body))cursor=r.body.at(-1)?.id??"";
     }
     if(name==="stable")await sleep(100);
    }
   }));
  }finally{finished=performance.now();clearInterval(timer);clearInterval(dbTimer);await sampling;}
  return (finished-start)/1000;
 }
 const stableSeconds=await runPhase("stable",stable),burstSeconds=await runPhase("burst",burst);
 await app.get(Database).incidents.flush();
 const workerSnapshot=app.get(Database).metrics.snapshot().workers,incidentBuffer=app.get(Database).incidents.snapshot();
 const durableIncidents=await db.$queryRaw(Prisma.sql`SELECT worker,state,category,count(*)::int AS count FROM retail.worker_incident GROUP BY worker,state,category ORDER BY worker,state,category`);
 const actorIds=actors.slice(0,10).map(a=>a.id);
 const rows=await db.$queryRaw(Prisma.sql`SELECT request_id,id FROM retail.sale WHERE tenant_id=${t}::uuid AND store_id=${s}::uuid AND actor_id IN (${Prisma.join(actorIds.map(x=>Prisma.sql`${x}::uuid`))})`);
 const actual=new Map(rows.map(r=>[r.request_id,r.id]));
 const lost=[...requested].filter(k=>!actual.has(k)).length;
 const duplicate=rows.length-actual.size;
 const [neg]=await db.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.stock_movement WHERE tenant_id=${t}::uuid AND (physical_after<0 OR reserved_after<0 OR reserved_after>physical_after)`);
 const [ledger]=await db.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.stock_reconciliation WHERE tenant_id=${t}::uuid AND NOT reconciled`);
 const [lot]=await db.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.stock_value v WHERE v.tenant_id=${t}::uuid AND (v.quantity<>(SELECT coalesce(sum(l.remaining),0) FROM retail.stock_lot l WHERE l.tenant_id=v.tenant_id AND l.store_id=v.store_id AND l.product_id=v.product_id) OR v.quantity<>(SELECT on_hand FROM retail.stock_balance b WHERE b.tenant_id=v.tenant_id AND b.store_id=v.store_id AND b.product_id=v.product_id))`);
 let mismatch=0;for(const [k,id] of ack)if(actual.get(k)!==id)mismatch++;
 const data={metadata:{run_kind:"real_benchmark",skus:Number(seed.skus),movements:Number(seed.movements),concurrent_registers:10,concurrent_readers:20,stable_duration_seconds:stableSeconds,burst_duration_seconds:burstSeconds,total_requests:samples.length,unexpected_errors:samples.filter(x=>x.unexpected_error).length,lost_operations:lost,duplicate_operations:duplicate,negative_stock_events:Number(neg.n)},samples,extra:{fixture:"10000 legacy catalog items and 100000 synthetic ledger movements; 10 tracked checkout products with canonical receipts",requested:requested.size,acknowledged:ack.size,committed:actual.size,identity_mismatch:mismatch,unreconciled_balances:Number(ledger.n),lot_mismatch:Number(lot.n),error_codes:errors,resources,databaseSamples,telemetryErrors,workerSnapshot,incidentBuffer,durableIncidents,scope:"isolated laboratory; not production certification"}};
 writeFileSync(output,JSON.stringify(data),{mode:0o600,flag:"wx"});
 console.log(JSON.stringify({metadata:data.metadata,extra:{...data.extra,resources:resources.length,databaseSamples:databaseSamples.length}}));
 assert.equal(lost,0);assert.equal(duplicate,0);assert.equal(neg.n,0n);assert.equal(ledger.n,0n);assert.equal(lot.n,0n);assert.equal(mismatch,0);
}finally{await app?.close();await db.$disconnect();}
