import {Injectable,type OnModuleDestroy,type OnModuleInit} from "@nestjs/common";
import {PrismaClient,Prisma} from "@prisma/client";
@Injectable()
export class Database implements OnModuleInit,OnModuleDestroy {
  private readonly client=new PrismaClient({log:[]});
  async onModuleInit(){await this.client.$connect();}
  async onModuleDestroy(){await this.client.$disconnect();}
  query<T>(sql:Prisma.Sql):Promise<T[]> {return this.client.$queryRaw<T[]>(sql);}
}
export {Prisma};
