// Process-local, bounded, low-cardinality telemetry. No request contents or identities.
const buckets=[10,25,50,100,250,500,800,1000,2500,5000] as const;
const methods=["GET","POST","HEAD","OPTIONS","PUT","DELETE","PATCH"] as const;
type Worker="cart_expiry"|"inventory_alerts";
type Row={count:number;durationMs:number;maxMs:number;histogram:number[]};
type WorkerRow={runs:number;failed:number;consecutiveFailures:number;lastDurationMs:number};
const row=():Row=>({count:0,durationMs:0,maxMs:0,histogram:Array.from({length:buckets.length+1},()=>0)});
export class OperationalMetrics {
 private readonly http=new Map<string,Row>();
 private readonly workers:Record<Worker,WorkerRow>={cart_expiry:{runs:0,failed:0,consecutiveFailures:0,lastDurationMs:0},inventory_alerts:{runs:0,failed:0,consecutiveFailures:0,lastDurationMs:0}};
 private readonly started=new Date().toISOString();
 private readonly allowed:Set<string>;
 constructor(routes:readonly string[],private readonly emit:(x:unknown)=>void=()=>{}){
  this.allowed=new Set(routes.filter(x=>/^\/v1\/[a-z0-9/-]+$/.test(x)).slice(0,128));
 }
 observeHttp(path:string,method:string,status:number,ms:number){
  if(!Number.isFinite(ms)||ms<0)return;
  const route=this.allowed.has(path)?path:"other";
  const verb=(methods as readonly string[]).includes(method)?method:"OTHER";
  const statusClass=Number.isInteger(status)&&status>=100&&status<=599?Math.floor(status/100)+"xx":"other";
  const key=route+" "+verb+" "+statusClass;
  const r=this.http.get(key)??row();
  r.count++;r.durationMs+=ms;r.maxMs=Math.max(r.maxMs,ms);
  const index=buckets.findIndex(x=>ms<=x);const i=index<0?buckets.length:index;
  r.histogram[i]=(r.histogram[i]??0)+1;
  this.http.set(key,r);
 }
 observeWorker(name:Worker,success:boolean,ms:number){
  if(!Number.isFinite(ms)||ms<0)return;
  const w=this.workers[name],prior=w.consecutiveFailures;
  w.runs++;w.lastDurationMs=ms;
  if(success)w.consecutiveFailures=0;else{w.failed++;w.consecutiveFailures++;}
  if(prior<3&&w.consecutiveFailures>=3)this.emit({event:"worker_alert",worker:name,state:"OPEN",consecutiveFailures:w.consecutiveFailures});
  if(prior>=3&&success)this.emit({event:"worker_alert",worker:name,state:"RESOLVED",consecutiveFailures:0});
 }
 snapshot(){
  return {event:"operational_metrics",startedAt:this.started,asOf:new Date().toISOString(),scope:"process",bucketUpperMs:[...buckets,"+Inf"],http:[...this.http].sort(([a],[b])=>a<b?-1:a>b?1:0).map(([key,r])=>({key,count:r.count,durationMs:r.durationMs,maxMs:r.maxMs,histogram:[...r.histogram]})),workers:{cart_expiry:{...this.workers.cart_expiry},inventory_alerts:{...this.workers.inventory_alerts}},rssBytes:process.memoryUsage().rss,cpuMicros:process.cpuUsage()};
 }
 flush(){this.emit(this.snapshot());}
}
