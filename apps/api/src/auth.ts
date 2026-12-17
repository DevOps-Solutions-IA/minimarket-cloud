import {Injectable,ServiceUnavailableException,HttpException,UnauthorizedException,ForbiddenException, BadRequestException} from "@nestjs/common";
import {randomBytes} from "node:crypto";
import {Database,Prisma} from "./db.js";
import {hashPassword,verifyPassword,tokenHash,newToken,readMfaKey,decryptMfa,matchTotp,encryptMfa} from "./credentials.js";
import {loginSchema,parse,staffManageSchema,catalogSchema,recoveryCompleteSchema} from "./contracts.js";
type Role="ADMIN"|"CASHIER";
type Credential={staff_id:string;role:Role;password_hash:string;mfa_ciphertext:string|null;version:bigint};
type Identity={tenant_id:string;store_id:string;staff_id:string;role:Role};
const denied=()=>new UnauthorizedException({code:"AUTH_DENIED"});
// Bounded local throttle and hashing concurrency. Distributed durable rate limiting remains B02/B20.
class LoginThrottle {
  private readonly buckets=new Map<string,{until:number;count:number}>();
  private active=0;
  check(ip:string,account:string){
    const now=Date.now();
    for(const [k,v] of this.buckets)if(v.until<=now)this.buckets.delete(k);
    for(const [key,limit] of [["ip:"+ip,30],["account:"+account,8]] as const){
      const current=this.buckets.get(key);
      if(!current&&this.buckets.size>=4096)throw new HttpException({code:"LOGIN_RATE_LIMIT"},429);
      if(current&&current.count>=limit)throw new HttpException({code:"LOGIN_RATE_LIMIT"},429);
      if(current)current.count++;else this.buckets.set(key,{until:now+60000,count:1});
    }
    if(this.active>=4)throw new ServiceUnavailableException({code:"LOGIN_BUSY"});
    this.active++;
    return ()=>{this.active--;};
  }
}
@Injectable()
export class AuthService {
  private readonly key=readMfaKey(process.env.MFA_ENCRYPTION_KEY);
  private readonly dummy=hashPassword(randomBytes(32).toString("hex"));
  private readonly throttle=new LoginThrottle();
  constructor(private readonly db:Database){}
  async login(raw:unknown,ip:string){
    const x=parse(loginSchema,raw);
    const release=this.throttle.check(ip,x.tenantId+":"+x.username);
    try {
      const [c]=await this.db.query<Credential>(Prisma.sql`SELECT staff_id,role::text AS role,password_hash,mfa_ciphertext,version FROM retail.auth_lookup(${x.tenantId}::uuid,${x.storeId}::uuid,${x.username})`);
      let good=false;
      try {good=await verifyPassword(c?.password_hash??await this.dummy,x.password);} catch {throw denied();}
      if(!c||!good)throw denied();
      let step:bigint|null=null;
      if(c.role==="ADMIN"||c.mfa_ciphertext!==null){
        if(!c.mfa_ciphertext||!x.mfaCode)throw denied();
        try {step=matchTotp(decryptMfa(c.mfa_ciphertext,this.key,x.tenantId+":"+c.staff_id),x.mfaCode);} catch {throw denied();}
        if(step===null)throw denied();
      }
      const token=newToken();
      const [session]=await this.db.query<{expires_at:Date}>(Prisma.sql`SELECT retail.auth_issue(${x.tenantId}::uuid,${x.storeId}::uuid,${c.staff_id}::uuid,${c.version}::bigint,${c.role}::retail.staff_role,${tokenHash(token)},${step}::bigint) AS expires_at`);
      if(!session)throw denied();
      return {accessToken:token,expiresAt:session.expires_at.toISOString(),tokenType:"Bearer"};
    } finally {release();}
  }
  async identity(token:string){
    const [a]=await this.db.query<Identity>(Prisma.sql`SELECT tenant_id,store_id,staff_id,role::text AS role FROM retail.auth_identity(${tokenHash(token)})`);
    if(!a)throw denied();return a;
  }
  private staffHashing=0;
  async staffManage(token:string,raw:unknown){
    const q=parse(staffManageSchema,raw);
    const a=await this.identity(token);
    if(a.role!=="ADMIN")throw new ForbiddenException({code:"FORBIDDEN"});
    let password:string|null=null,mfa:string|null=null;
    if(q.action==="create-admin"){
      const secret=Buffer.from(q.mfaSecretHex,"hex");
      if(matchTotp(secret,q.mfaCode)===null)throw new BadRequestException({code:"INVALID_MFA_PROOF"});
      mfa=encryptMfa(secret,this.key,a.tenant_id+":"+q.targetId);
    }
    if("password" in q){
      if(this.staffHashing>=2)throw new ServiceUnavailableException({code:"LOGIN_BUSY"});
      this.staffHashing++;
      try{password=await hashPassword(q.password);}finally{this.staffHashing--;}
    }
    const [row]=await this.db.query<{result:unknown}>(Prisma.sql`SELECT retail.api_staff_manage(${tokenHash(token)},${q.requestId}::uuid,${q.action},${q.targetId}::uuid,${"username" in q?q.username:null},${password},${"expectedVersion" in q?BigInt(q.expectedVersion):null}::bigint,${mfa}) AS result`);
    return row?.result;
  }
  async staffList(token:string,raw:unknown){
    const q=parse(catalogSchema,raw);
    const [row]=await this.db.query<{result:unknown}>(Prisma.sql`SELECT retail.api_staff_list(${tokenHash(token)},${q.after??null}::uuid,${Number(q.limit??"50")}::integer) AS result`);
    return row?.result;
  }
  async issueRecovery(token:string){
    const code=newToken();
    const [r]=await this.db.query<{issued:boolean}>(Prisma.sql`SELECT retail.api_recovery_issue(${tokenHash(token)},${tokenHash(code)}) AS issued`);
    if(!r?.issued)throw denied();
    return {recoveryCode:code};
  }
  async completeRecovery(raw:unknown,ip:string){
    const q=parse(recoveryCompleteSchema,raw);
    const release=this.throttle.check(ip,q.tenantId+":"+q.username);
    try{
      const digest=tokenHash(q.recoveryCode);
      const [target]=await this.db.query<{id:string|null}>(Prisma.sql`SELECT retail.api_recovery_target(${q.tenantId}::uuid,${q.storeId}::uuid,${q.username},${digest}) AS id`);
      if(!target?.id)throw denied();
      const secret=Buffer.from(q.mfaSecretHex,"hex");
      const step=matchTotp(secret,q.mfaCode);
      if(step===null)throw denied();
      const password=await hashPassword(q.password);
      const cipher=encryptMfa(secret,this.key,q.tenantId+":"+target.id);
      const [r]=await this.db.query<{recovered:boolean}>(Prisma.sql`SELECT retail.api_recovery_complete(${q.tenantId}::uuid,${q.storeId}::uuid,${q.username},${digest},${password},${cipher},${step}::bigint) AS recovered`);
      if(!r?.recovered)throw denied();
      return {recovered:true};
    }finally{release();}
  }
  async logout(token:string){
    const [r]=await this.db.query<{revoked:boolean}>(Prisma.sql`SELECT retail.auth_revoke(${tokenHash(token)}) AS revoked`);
    return {revoked:r?.revoked??false};
  }
}
