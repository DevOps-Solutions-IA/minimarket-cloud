import {Injectable,ServiceUnavailableException,HttpException,UnauthorizedException,ForbiddenException, BadRequestException} from "@nestjs/common";
import {createHmac,randomBytes} from "node:crypto";
import {isIP,SocketAddress} from "node:net";
import {Database,Prisma} from "./db.js";
import {hashPassword,verifyPassword,tokenHash,newToken,readMfaKey,decryptMfa,matchTotp,encryptMfa} from "./credentials.js";
import {loginSchema,parse,staffManageSchema,catalogSchema,recoveryCompleteSchema} from "./contracts.js";
type Role="ADMIN"|"CASHIER";
type Credential={staff_id:string;role:Role;password_hash:string;mfa_ciphertext:string|null;version:bigint};
type Identity={tenant_id:string;store_id:string;staff_id:string;role:Role};
const denied=()=>new UnauthorizedException({code:"AUTH_DENIED"});
// Socket peer only: no untrusted X-Forwarded-For. Collapse IPv4-mapped IPv6.
export function canonicalAuthPeer(ip:string):string {
  const family=isIP(ip);
  if(!family||ip.includes("%"))throw new ServiceUnavailableException({code:"LOGIN_BUSY"});
  const address=new SocketAddress({address:ip,family:family===4?"ipv4":"ipv6"}).address;
  const mapped=address.startsWith("::ffff:")?address.slice(7):"";
  return isIP(mapped)===4?mapped:address;
}
class LoginThrottle {
  private active=0;
  private readonly key:Buffer;
  private readonly keyId:string;
  constructor(private readonly db:Database,rootKey:Buffer){
    // Domain-separated derived key, shared across replicas using the same existing MFA root.
    this.key=createHmac("sha256",rootKey).update("minimarket-auth-rate-key-v1","ascii").digest();
    this.keyId=this.digest("commitment","");
  }
  private digest(kind:string,value:string){return createHmac("sha256",this.key).update(kind+"\0"+value,"utf8").digest("hex");}
  async check(ip:string,tenantId:string,username:string){
    if(this.active>=4)throw new ServiceUnavailableException({code:"LOGIN_BUSY"});
    this.active++;
    try{
      const peer=this.digest("ip",canonicalAuthPeer(ip));
      const account=this.digest("account",tenantId.toLowerCase()+":"+username);
      let allowed:boolean;
      try{allowed=await this.db.admitAuthentication(this.keyId,peer,account);}
      catch{throw new ServiceUnavailableException({code:"DATABASE_UNAVAILABLE"});}
      if(!allowed)throw new HttpException({code:"LOGIN_RATE_LIMIT"},429);
    }catch(error){this.active--;throw error;}
    return ()=>{this.active--;};
  }
}
@Injectable()
export class AuthService {
  private readonly key=readMfaKey(process.env.MFA_ENCRYPTION_KEY);
  private readonly dummy=hashPassword(randomBytes(32).toString("hex"));
  private readonly throttle:LoginThrottle;
  constructor(private readonly db:Database){this.throttle=new LoginThrottle(db,this.key);}
  async login(raw:unknown,ip:string){
    const x=parse(loginSchema,raw);
    const release=await this.throttle.check(ip,x.tenantId,x.username);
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
    const release=await this.throttle.check(ip,q.tenantId,q.username);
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
