import {createHash,randomUUID} from "node:crypto";
import {Prisma,PrismaClient} from "@prisma/client";
import {z} from "zod";
import {renderClosureReport} from "./reports.js";

const uuid=z.uuid();
const claimSchema=z.object({id:uuid,leaseId:uuid,attempt:z.number().int().min(1).max(5),target:z.string().min(1).max(200),snapshot:z.unknown()});
const outcomeSchema=z.discriminatedUnion("outcome",[
 z.strictObject({outcome:z.literal("DELIVERED"),reference:z.string().trim().min(1).max(200)}),
 z.strictObject({outcome:z.literal("NOT_SENT")}),
 z.strictObject({outcome:z.literal("UNKNOWN")})
]);
type Outcome=z.infer<typeof outcomeSchema>;
export type DocumentDispatch=Readonly<{jobId:string;target:string;sha256:string;filename:string;pdf:Uint8Array;signal:AbortSignal}>;
export type DocumentTransport=(request:DocumentDispatch)=>Promise<unknown>;
export type DispatchResult="IDLE"|"BLOCKED"|"BUSY"|"CANCELLED_OR_EXPIRED"|"DELIVERED"|"RETRY"|"FAILED"|"UNCERTAIN";

// Only a separately provisioned worker DB login can use these functions.
// No provider, recipient or session is supplied by this module.
export class DocumentDispatcher {
 private running=false;
 private transportPending=false;
 private readonly tenant:string;
 private readonly store:string;
 constructor(private readonly db:PrismaClient,scope:{tenantId:string;storeId:string},private readonly transport:DocumentTransport,private readonly timeoutMs=10000){
  this.tenant=uuid.parse(scope.tenantId);this.store=uuid.parse(scope.storeId);
  if(!Number.isInteger(timeoutMs)||timeoutMs<10||timeoutMs>30000)throw new Error("Invalid dispatch timeout");
 }
 private async finish(id:string,lease:string,outcome:Outcome,digest:string|null):Promise<DispatchResult>{
  const [r]=await this.db.$queryRaw<{state:string}[]>(Prisma.sql`SELECT retail.finish_document_delivery(${this.tenant}::uuid,${this.store}::uuid,${id}::uuid,${lease}::uuid,${outcome.outcome},${outcome.outcome==="DELIVERED"?digest:null},${outcome.outcome==="DELIVERED"?outcome.reference:null}) AS state`);
  if(!r||!["DELIVERED","RETRY","FAILED","UNCERTAIN"].includes(r.state))throw new Error("Invalid dispatch state");
  return r.state as DispatchResult;
 }
 async runOne():Promise<DispatchResult>{
  if(this.running||this.transportPending)return "BUSY";
  this.running=true;
  try{
   const lease=randomUUID();
   const [row]=await this.db.$queryRaw<{job:unknown}[]>(Prisma.sql`SELECT retail.claim_document_delivery(${this.tenant}::uuid,${this.store}::uuid,${lease}::uuid) AS job`);
   if(row?.job===null)return "IDLE";
   const job=claimSchema.parse(row?.job);
   if(job.leaseId!==lease)throw new Error("Invalid claim lease");
   let pdf:Uint8Array;
   try{
    pdf=await renderClosureReport(job.snapshot);
    if(pdf.length<5||pdf.length>16*1024*1024)throw new Error("Document size");
   }catch{
    return await this.finish(job.id,lease,{outcome:"NOT_SENT"},null);
   }
   const digest=createHash("sha256").update(pdf).digest("hex");
   const [gate]=await this.db.$queryRaw<{allowed:boolean}[]>(Prisma.sql`SELECT retail.authorize_document_dispatch(${this.tenant}::uuid,${this.store}::uuid,${job.id}::uuid,${lease}::uuid) AS allowed`);
   if(gate?.allowed===false)return "CANCELLED_OR_EXPIRED";
   if(gate?.allowed!==true)throw new Error("Missing dispatch authorization");
   const controller=new AbortController();
   let timer:ReturnType<typeof setTimeout>|undefined;
   this.transportPending=true;
   const pending=Promise.resolve().then(()=>this.transport({jobId:job.id,target:job.target,sha256:digest,filename:"cierre-"+job.id+".pdf",pdf,signal:controller.signal}))
    .then(value=>{const result=outcomeSchema.safeParse(value);return result.success?result.data:{outcome:"UNKNOWN" as const};},()=>({outcome:"UNKNOWN" as const}))
    .finally(()=>{this.transportPending=false;});
   let outcome:Outcome;
   try{
    outcome=await Promise.race([pending,new Promise<Outcome>(resolve=>{timer=setTimeout(()=>{controller.abort();resolve({outcome:"UNKNOWN"});},this.timeoutMs);})]);
   }finally{if(timer)clearTimeout(timer);}
   // If finishing fails after external dispatch, the lease is retained. Never auto-send again.
   return await this.finish(job.id,lease,outcome,digest);
  }finally{this.running=false;}
 }
}
