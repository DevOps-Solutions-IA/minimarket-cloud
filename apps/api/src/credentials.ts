import {createCipheriv,createDecipheriv,createHash,createHmac,randomBytes,timingSafeEqual} from "node:crypto";
import {hash,verify,type Options} from "@node-rs/argon2";
// NAPI declaration exposes an ambient const enum: 2 is Argon2id.
const options:Options={algorithm:2,memoryCost:65536,timeCost:3,parallelism:1,outputLen:32};
export const hashPassword=(password:string)=>hash(password,options);
export const verifyPassword=(encoded:string,password:string)=>verify(encoded,password);
export const tokenHash=(token:string)=>createHash("sha256").update(token,"ascii").digest("hex");
export const newToken=()=>randomBytes(32).toString("base64url");
export function readMfaKey(value:string|undefined):Buffer {
  if(!value||!/^[0-9a-f]{64}$/.test(value)) throw new Error("MFA_ENCRYPTION_KEY must be 32 bytes encoded as lowercase hex");
  return Buffer.from(value,"hex");
}
export function encryptMfa(secret:Buffer,key:Buffer,scope:string):string {
  if(secret.length<20||secret.length>64) throw new Error("INVALID_MFA_SECRET");
  const iv=randomBytes(12);const c=createCipheriv("aes-256-gcm",key,iv);
  c.setAAD(Buffer.from(scope));const encrypted=Buffer.concat([c.update(secret),c.final()]);
  return [iv,c.getAuthTag(),encrypted].map(b=>b.toString("hex")).join(".");
}
export function decryptMfa(value:string,key:Buffer,scope:string):Buffer {
  const fields=value.split(".");
  if(fields.length!==3||!fields.every(x=>/^(?:[0-9a-f]{2})+$/.test(x))) throw new Error("INVALID_MFA_ENVELOPE");
  const [iv,tag,data]=fields.map(x=>Buffer.from(x,"hex")) as [Buffer,Buffer,Buffer];
  if(iv.length!==12||tag.length!==16||data.length<20||data.length>64) throw new Error("INVALID_MFA_ENVELOPE");
  const c=createDecipheriv("aes-256-gcm",key,iv);c.setAAD(Buffer.from(scope));c.setAuthTag(tag);
  return Buffer.concat([c.update(data),c.final()]);
}
export function totp(secret:Buffer,step:bigint):string {
  const counter=Buffer.alloc(8);counter.writeBigUInt64BE(step);
  const h=createHmac("sha1",secret).update(counter).digest();
  const offset=h[h.length-1]!&15;
  return ((h.readUInt32BE(offset)&0x7fffffff)%1000000).toString().padStart(6,"0");
}
export function matchTotp(secret:Buffer,code:string,now=Date.now()):bigint|null {
  if(!/^[0-9]{6}$/.test(code)) return null;
  const current=BigInt(Math.floor(now/30000));let match:bigint|null=null;
  for(const step of [current-1n,current,current+1n]) {
    if(step>=0n&&timingSafeEqual(Buffer.from(totp(secret,step)),Buffer.from(code))) match=step;
  }
  return match;
}
