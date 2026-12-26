import {randomUUID} from "node:crypto";
export type WorkerName="cart_expiry"|"inventory_alerts";
export type FailureCategory="LOCK_TIMEOUT"|"STATEMENT_TIMEOUT"|"POOL_TIMEOUT"|"TRANSACTION_TIMEOUT"|"DEADLOCK"|"SERIALIZATION"|"CONNECTION"|"OTHER";
export type Incident=Readonly<{id:string;instanceId:string;worker:WorkerName;state:"FAILED"|"RECOVERED";category:FailureCategory|"RECOVERED";durationMs:number}>;
export function classifyWorkerFailure(error:unknown):FailureCategory{
 if(typeof error!=="object"||error===null)return "OTHER";
 const e=error as {code?:unknown;meta?:{code?:unknown}};
 const code=e.code,sql=e.meta?.code;
 if(sql==="55P03")return "LOCK_TIMEOUT";
 if(sql==="57014")return "STATEMENT_TIMEOUT";
 if(sql==="40P01")return "DEADLOCK";
 if(sql==="40001"||code==="P2034")return "SERIALIZATION";
 if(code==="P2024")return "POOL_TIMEOUT";
 if(code==="P2028")return "TRANSACTION_TIMEOUT";
 if(["P1001","P1002","P1008","P1017"].includes(String(code))||(typeof sql==="string"&&/^08[0-9A-Z]{3}$/.test(sql)))return "CONNECTION";
 return "OTHER";
}
// Only incident transitions, not successful polling. Stable event IDs survive an uncertain write.
// Bounded memory while DB unavailable; overflow is explicit and never called persisted.
export class WorkerIncidents {
 private readonly instanceId=randomUUID();
 private readonly pending:Incident[]=[];
 private readonly failed=new Set<WorkerName>();
 private running:Promise<void>|undefined;
 private dropped=0;
 constructor(private readonly persist:(e:Incident)=>Promise<void>,private readonly emit:(e:unknown)=>void,private readonly cap=128,private readonly appendIndependent?:(e:Incident)=>void){
  if(!Number.isInteger(cap)||cap<1||cap>1024)throw Error("Invalid incident capacity");
 }
 observe(worker:WorkerName,success:boolean,durationMs:number,error?:unknown){
  if(success&&!this.failed.has(worker))return;
  if(success)this.failed.delete(worker);else this.failed.add(worker);
  const event:Incident=Object.freeze({id:randomUUID(),instanceId:this.instanceId,worker,state:success?"RECOVERED":"FAILED",category:success?"RECOVERED":classifyWorkerFailure(error),durationMs:Math.max(0,Math.min(2147483647,Math.round(Number.isFinite(durationMs)?durationMs:0)))});
  if(this.appendIndependent)try{this.appendIndependent(event);}catch{this.emit({event:"worker_incident_spool_unavailable"});}
  this.emit({event:"worker_incident",...event});
  if(this.pending.length>=this.cap){this.dropped++;this.emit({event:"worker_incident_buffer_overflow",dropped:this.dropped});return;}
  this.pending.push(event);
 }
 flush():Promise<void>{
  if(!this.running)this.running=this.drain().finally(()=>{this.running=undefined;});
  return this.running;
 }
 private async drain(){
  for(let i=0;i<16&&this.pending.length;i++){
   const item=this.pending[0]!;
   try{await this.persist(item);}catch{this.emit({event:"worker_incident_persist_unavailable",pending:this.pending.length});return;}
   this.pending.shift();
  }
 }
 snapshot(){return {pending:this.pending.length,dropped:this.dropped};}
}
