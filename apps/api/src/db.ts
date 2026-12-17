import {Injectable,type OnModuleDestroy,type OnModuleInit} from "@nestjs/common";
import {PrismaClient,Prisma} from "@prisma/client";
@Injectable()
export class Database implements OnModuleInit,OnModuleDestroy {
  private readonly client=new PrismaClient({log:[]});
  private timer:ReturnType<typeof setInterval>|undefined;
  private expiryRun:Promise<void>|undefined;
  private alertTimer:ReturnType<typeof setInterval>|undefined;
  private alertRun:Promise<void>|undefined;
  async onModuleInit(){
    await this.client.$connect();
    this.timer=setInterval(()=>{
      if(this.expiryRun)return;
      this.expiryRun=this.expireBatch().catch(()=>{console.error("CART_EXPIRY_WORKER_FAILED");}).finally(()=>{this.expiryRun=undefined;});
    },2000);
    this.timer.unref();
    this.alertTimer=setInterval(()=>{
      if(this.alertRun)return;
      this.alertRun=this.scanAlerts().catch(()=>{console.error("ALERT_SCAN_FAILED");}).finally(()=>{this.alertRun=undefined;});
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
    if(this.timer)clearInterval(this.timer);
    if(this.alertTimer)clearInterval(this.alertTimer);
    await this.expiryRun;await this.alertRun;
    await this.client.$disconnect();
  }
  serializable<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$transaction(tx=>tx.$queryRaw<T[]>(sql),{isolationLevel:Prisma.TransactionIsolationLevel.Serializable,timeout:10000});}
  query<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$queryRaw<T[]>(sql);}
}
export {Prisma};
