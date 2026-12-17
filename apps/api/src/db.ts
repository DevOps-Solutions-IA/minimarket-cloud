import {Injectable,type OnModuleDestroy,type OnModuleInit} from "@nestjs/common";
import {PrismaClient,Prisma} from "@prisma/client";
@Injectable()
export class Database implements OnModuleInit,OnModuleDestroy {
  private readonly client=new PrismaClient({log:[]});
  private timer:ReturnType<typeof setInterval>|undefined;
  private expiryRun:Promise<void>|undefined;
  async onModuleInit(){
    await this.client.$connect();
    this.timer=setInterval(()=>{
      if(this.expiryRun)return;
      this.expiryRun=this.expireBatch().catch(()=>{console.error("CART_EXPIRY_WORKER_FAILED");}).finally(()=>{this.expiryRun=undefined;});
    },2000);
    this.timer.unref();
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
  async onModuleDestroy(){
    if(this.timer)clearInterval(this.timer);
    await this.expiryRun;
    await this.client.$disconnect();
  }
  serializable<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$transaction(tx=>tx.$queryRaw<T[]>(sql),{isolationLevel:Prisma.TransactionIsolationLevel.Serializable,timeout:10000});}
  query<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$queryRaw<T[]>(sql);}
}
export {Prisma};
