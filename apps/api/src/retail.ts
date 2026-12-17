import {Injectable,InternalServerErrorException} from "@nestjs/common";
import {Database,Prisma} from "./db.js";
import {tokenHash} from "./credentials.js";
import {parse,catalogSchema,openSchema,checkoutSchema,closeSchema,movementSchema} from "./contracts.js";
@Injectable()
export class RetailService {
  constructor(private readonly db:Database){}
  private async one(sql:Prisma.Sql){const [row]=await this.db.query<Record<string,unknown>>(sql);if(!row)throw new InternalServerErrorException({code:"UNEXPECTED_RESULT"});return row;}
  catalog(token:string,raw:unknown){
    const q=parse(catalogSchema,raw);
    return this.db.query(Prisma.sql`SELECT id,sku,name,base_unit::text AS base_unit,price_minor,price_version,available FROM retail.api_catalog(${tokenHash(token)},${q.after??null}::uuid,${Number(q.limit??"50")}::integer)`);
  }
  open(token:string,raw:unknown){
    const q=parse(openSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_open(${tokenHash(token)},${q.registerId}::uuid,${q.requestId}::uuid,${BigInt(q.openingMinor)}::bigint)`);
  }
  checkout(token:string,raw:unknown){
    const q=parse(checkoutSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_checkout(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${JSON.stringify(q.lines)}::jsonb,${BigInt(q.receivedMinor)}::bigint)`);
  }
  close(token:string,raw:unknown){
    const q=parse(closeSchema,raw);
    return this.one(Prisma.sql`SELECT * FROM retail.api_close(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${BigInt(q.countedMinor)}::bigint)`);
  }
  movement(token:string,raw:unknown){
    const q=parse(movementSchema,raw);
    return this.one(Prisma.sql`SELECT request_id,kind::text AS kind,amount_minor FROM retail.api_cash_movement(${tokenHash(token)},${q.shiftId}::uuid,${q.requestId}::uuid,${q.kind}::retail.cash_kind,${BigInt(q.amountMinor)}::bigint,${q.reason})`);
  }
}
