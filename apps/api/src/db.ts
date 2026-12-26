import {Injectable,type OnModuleDestroy,type OnModuleInit} from "@nestjs/common";
import {PrismaClient,Prisma} from "@prisma/client";
import {WorkerIncidents} from "./worker-incidents.js";
import {IncidentSpool} from "./incident-spool.js";
import {OperationalMetrics} from "./observability.js";
import {openApi} from "./contracts.js";
@Injectable()
export class Database implements OnModuleInit,OnModuleDestroy {
  readonly metrics=new OperationalMetrics(Object.keys(openApi().paths),event=>console.log(JSON.stringify(event)));
  private metricsTimer:ReturnType<typeof setInterval>|undefined;
  private readonly client=new PrismaClient({log:[]});
  private readonly spool=process.env.B18_INCIDENT_SPOOL_DIR===undefined?undefined:new IncidentSpool(process.env.B18_INCIDENT_SPOOL_DIR);
  readonly incidents=new WorkerIncidents(async e=>{
    await this.client.$transaction(async tx=>{
      await tx.$executeRaw`SET LOCAL statement_timeout = '1500ms'`;
      await tx.$queryRaw(Prisma.sql`SELECT retail.record_worker_incident(${e.id}::uuid,${e.instanceId}::uuid,${e.worker},${e.state},${e.category},${e.durationMs}::integer)`);
    },{timeout:2000,maxWait:1000});
  },event=>console.error(JSON.stringify(event)),128,this.spool?e=>this.spool!.append(e):undefined);
  private timer:ReturnType<typeof setInterval>|undefined;
  private expiryRun:Promise<void>|undefined;
  private alertTimer:ReturnType<typeof setInterval>|undefined;
  private alertRun:Promise<void>|undefined;
  async onModuleInit(){
    await this.client.$connect();
    if(process.env.API_METRICS_LOG==="1"){this.metricsTimer=setInterval(()=>this.metrics.flush(),60000);this.metricsTimer.unref();}
    this.timer=setInterval(()=>{
      if(this.expiryRun)return;
      void this.incidents.flush();
      const start=performance.now();
      this.expiryRun=this.expireBatch().then(()=>{const ms=performance.now()-start;this.metrics.observeWorker("cart_expiry",true,ms);this.incidents.observe("cart_expiry",true,ms);},error=>{const ms=performance.now()-start;this.metrics.observeWorker("cart_expiry",false,ms);this.incidents.observe("cart_expiry",false,ms,error);}).finally(()=>{this.expiryRun=undefined;});
    },2000);
    this.timer.unref();
    this.alertTimer=setInterval(()=>{
      if(this.alertRun)return;
      const start=performance.now();
      this.alertRun=this.scanAlerts().then(()=>{const ms=performance.now()-start;this.metrics.observeWorker("inventory_alerts",true,ms);this.incidents.observe("inventory_alerts",true,ms);},error=>{const ms=performance.now()-start;this.metrics.observeWorker("inventory_alerts",false,ms);this.incidents.observe("inventory_alerts",false,ms,error);}).finally(()=>{this.alertRun=undefined;});
    },10000);
    this.alertTimer.unref();
  }
  private async expireBatch(){
    for(let i=0;i<10;i++){
      const rows=await this.client.$transaction(async tx=>{
        await tx.$executeRaw`SET LOCAL lock_timeout = '1000ms'`;
        await tx.$executeRaw`SET LOCAL statement_timeout = '3000ms'`;
        return tx.$queryRaw<{expired:boolean}[]>`SELECT retail.expire_one_cart() AS expired`;
      },{timeout:4000,maxWait:2000});
      if(!rows[0]?.expired)break;
    }
  }
  private async scanAlerts(){
    await this.client.$transaction(async tx=>{
      await tx.$executeRaw`SET LOCAL lock_timeout = '1000ms'`;
      await tx.$executeRaw`SET LOCAL statement_timeout = '5000ms'`;
      await tx.$queryRaw`SELECT retail.scan_one_alert_store()`;
    },{timeout:6000,maxWait:2000});
  }
  async onModuleDestroy(){
    if(this.metricsTimer)clearInterval(this.metricsTimer);
    if(this.timer)clearInterval(this.timer);
    if(this.alertTimer)clearInterval(this.alertTimer);
    await this.expiryRun;await this.alertRun;
    await this.incidents.flush();
    console.log(JSON.stringify({event:"worker_incident_shutdown",...this.incidents.snapshot()}));
    try{this.spool?.close();}finally{await this.client.$disconnect();}
  }
  private readinessProbe:Promise<boolean>|undefined;
  async ready():Promise<boolean>{
    if(!this.readinessProbe){
      this.readinessProbe=this.probeDatabase().finally(()=>{this.readinessProbe=undefined;});
    }
    // Driver I/O may outlive a transaction deadline during network loss.
    // Limit HTTP response time and share any in-flight probe, rather than accumulating probes.
    let timer:ReturnType<typeof setTimeout>|undefined;
    try{
      return await Promise.race([this.readinessProbe,new Promise<boolean>(resolve=>{timer=setTimeout(()=>resolve(false),2500);})]);
    }finally{if(timer)clearTimeout(timer);}
  }
  private async probeDatabase():Promise<boolean>{
    try{
      const [row]=await this.client.$transaction(async tx=>{
        await tx.$executeRaw`SET LOCAL statement_timeout = '1500ms'`;
        return tx.$queryRaw<{ok:number}[]>`SELECT 1::int AS ok`;
      },{timeout:2000,maxWait:1000});
      return row?.ok===1;
    }catch{return false;}
  }
  async admitAuthentication(keyId:string,ip:string,account:string):Promise<boolean>{
    return this.client.$transaction(async tx=>{
      await tx.$executeRaw`SET LOCAL lock_timeout = '750ms'`;
      await tx.$executeRaw`SET LOCAL statement_timeout = '1500ms'`;
      const [row]=await tx.$queryRaw<{allowed:boolean}[]>(Prisma.sql`SELECT retail.auth_rate_admit(${keyId},${ip},${account}) AS allowed`);
      if(typeof row?.allowed!=="boolean")throw new Error("AUTH_RATE_INVALID_RESULT");
      return row.allowed;
    },{timeout:2000,maxWait:1000});
  }
  serializable<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$transaction(tx=>tx.$queryRaw<T[]>(sql),{isolationLevel:Prisma.TransactionIsolationLevel.Serializable,timeout:10000});}
  query<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$queryRaw<T[]>(sql);}
}
export {Prisma};
