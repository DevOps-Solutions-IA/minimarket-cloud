import test,{before,after} from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {createRetailClient} from "../../../packages/api-client/src/client.ts";
import {randomUUID,randomBytes} from "node:crypto";
import {PrismaClient,Prisma} from "@prisma/client";
import {createApi} from "../../../dist/api/app.js";
import {totp,matchTotp,encryptMfa,decryptMfa,readMfaKey,hashPassword,tokenHash} from "../../../dist/api/credentials.js";
const ids=JSON.parse(process.env.FIXTURE_IDS);
const password=process.env.FIXTURE_PASSWORD;
const secret=Buffer.from(process.env.FIXTURE_MFA_SECRET,"hex");
const owner=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_OWNER_URL}}});
const runtime=new PrismaClient();
let app,url,cashier,admin,shift,checkout,close;
const base={tenantId:ids.tenant,storeId:ids.store,username:"fixture-cashier",password};
async function http(path,{method="GET",token,body}={}){
 const headers={};if(token)headers.authorization="Bearer "+token;
 if(body!==undefined)headers["content-type"]="application/json";
 const r=await fetch(url+path,{method,headers,...(body!==undefined?{body:JSON.stringify(body)}:{})});
 return {status:r.status,body:await r.json(),headers:r.headers};
}
const post=(path,body,token)=>http(path,{method:"POST",body,token});
const ok=(r)=>{assert.equal(r.status,200,JSON.stringify(r.body));return r.body;};
const error=(r,status,code)=>{assert.equal(r.status,status,JSON.stringify(r.body));assert.equal(r.body.code,code);};
before(async()=>{app=await createApi();await app.listen(0,"127.0.0.1");url=await app.getUrl();});
after(async()=>{await app?.close();await runtime.$disconnect();await owner.$disconnect();});
test("RFC TOTP known vector and encrypted MFA scope binding",()=>{
 const key=readMfaKey(process.env.MFA_ENCRYPTION_KEY);
 assert.equal(totp(Buffer.from("12345678901234567890"),1n),"287082");
 const scope=ids.tenant+":"+ids.admin;const envelope=encryptMfa(secret,key,scope);
 assert.deepEqual(decryptMfa(envelope,key,scope),secret);
 assert.throws(()=>decryptMfa(envelope,key,ids.tenant+":"+ids.cashier));
 assert.equal(matchTotp(secret,totp(secret,1n),30000),1n);
 assert.equal(matchTotp(secret,"not-code",30000),null);
});
test("API health, versioned OpenAPI, no cache",async()=>{
 const r=await http("/v1/health");assert.deepEqual(ok(r),{status:"ok"});assert.equal(r.headers.get("cache-control"),"no-store");
 const doc=ok(await http("/v1/openapi.json"));assert.equal(doc.openapi,"3.1.0");assert.deepEqual(doc,JSON.parse(readFileSync("docs/api/openapi.v1.json","utf8")));
 assert.equal(Object.keys(doc.paths).length,9);
 assert.deepEqual(doc.paths["/v1/cash/checkout"].post.security,[{bearerAuth:[]}]);
 assert.deepEqual(doc.paths["/v1/auth/login"].post.security,[]);
});
test("unauthenticated and malformed tokens denied",async()=>{
 error(await http("/v1/catalog"),401,"SESSION_INVALID");
 error(await http("/v1/auth/me",{token:"short"}),401,"SESSION_INVALID");
 error(await http("/v1/auth/me",{token:randomBytes(32).toString("base64url")}),401,"SESSION_INVALID");
});
test("login rejects incorrect password, foreign store, injected/extra fields",async()=>{
 error(await post("/v1/auth/login",{...base,password:"incorrect-password"}),401,"AUTH_DENIED");
 error(await post("/v1/auth/login",{...base,storeId:ids.other_store}),401,"AUTH_DENIED");
 error(await post("/v1/auth/login",{...base,username:"fixture-cashier' OR 1=1"}),400,"INVALID_INPUT");
 error(await post("/v1/auth/login",{...base,role:"ADMIN"}),400,"INVALID_INPUT");
});
test("cashier authentication issues opaque, hashed, store-bound session",async()=>{
 const r=ok(await post("/v1/auth/login",base));cashier=r.accessToken;assert.match(cashier,/^[A-Za-z0-9_-]{43}$/);
 assert.equal(r.tokenType,"Bearer");assert.ok(Date.parse(r.expiresAt)>Date.now());
 const identity=ok(await http("/v1/auth/me",{token:cashier}));
 assert.deepEqual(identity,{tenant_id:ids.tenant,store_id:ids.store,staff_id:ids.cashier,role:"CASHIER"});
 const [row]=await owner.$queryRaw(Prisma.sql`SELECT token_hash,role::text AS role FROM retail.auth_session WHERE token_hash=${tokenHash(cashier)}`);
 assert.equal(row.token_hash,tokenHash(cashier));assert.notEqual(row.token_hash,cashier);
});
test("catalog only exposes session tenant/store and decimal strings",async()=>{
 const rows=ok(await http("/v1/catalog?limit=1",{token:cashier}));
 assert.equal(rows.length,1);assert.equal(rows[0].id,ids.product);
 assert.equal(rows[0].price_minor,"3333");assert.equal(rows[0].available,"9000");assert.equal(rows[0].price_version,"1");
 assert.equal(rows[0].base_unit,"GRAM");assert.equal(rows[0].cost_minor,undefined);
 assert.deepEqual(ok(await http("/v1/catalog?after="+ids.product,{token:cashier})),[]);
 error(await http("/v1/catalog?tenantId="+ids.other_tenant,{token:cashier}),400,"INVALID_INPUT");
});
test("generated SDK calls real authenticated API and rejects insecure remote origins",async()=>{
 assert.throws(()=>createRetailClient("http://example.invalid",cashier),/API_ORIGIN_INVALID/);
 assert.throws(()=>createRetailClient("https://user:pass@example.invalid",cashier),/API_ORIGIN_INVALID/);
 assert.throws(()=>createRetailClient(url,"bad"),/SESSION_TOKEN_INVALID/);
 const client=createRetailClient(url,cashier);
 const {data,response}=await client.GET("/v1/catalog",{params:{query:{limit:"1"}}});
 assert.equal(response.status,200);assert.equal(data[0].id,ids.product);
 const denied=await createRetailClient(url).GET("/v1/auth/me");
 assert.equal(denied.response.status,401);assert.equal(denied.error.code,"SESSION_INVALID");
});
test("runtime cannot read credentials, alter stock, or call raw commercial primitives",async()=>{
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT password_hash FROM retail.credential`),/permission denied/);
 await assert.rejects(runtime.$executeRaw(Prisma.sql`UPDATE retail.stock_balance SET on_hand=0`),/permission denied/);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT retail.require_actor(${ids.tenant}::uuid,${ids.store}::uuid,${ids.admin}::uuid)`),/permission denied/);
});
test("open cash shift, replay, and blind response",async()=>{
 const body={registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"};
 const a=ok(await post("/v1/cash/open",body,cashier));shift=a.id;
 assert.equal(a.opening_minor,"10000");assert.equal(a.expected_minor,undefined);
 assert.deepEqual(ok(await post("/v1/cash/open",body,cashier)),a);
 error(await post("/v1/cash/open",{...body,openingMinor:"10001"},cashier),409,"IDEMPOTENCY_CONFLICT");
 error(await post("/v1/cash/open",{...body,openingMinor:10000},cashier),400,"INVALID_INPUT");
});
test("checkout rejects authority spoofing, foreign product, stale prices",async()=>{
 const b={shiftId:shift,requestId:randomUUID(),receivedMinor:"5000",lines:[{product_id:ids.product,quantity:"1250",price_version:"1"}]};
 error(await post("/v1/cash/checkout",{...b,actorId:ids.admin},cashier),400,"INVALID_INPUT");
 error(await post("/v1/cash/checkout",{...b,lines:[{...b.lines[0],product_id:ids.other_product}]},cashier),409,"PRICE_UNAVAILABLE");
 error(await post("/v1/cash/checkout",{...b,lines:[{...b.lines[0],price_version:"2"}]},cashier),409,"STALE_PRICE");
 error(await post("/v1/cash/checkout",{...b,receivedMinor:"1"},cashier),400,"INSUFFICIENT_CASH");
});
test("concurrent HTTP checkout replay creates one atomic sale",async()=>{
 checkout={shiftId:shift,requestId:randomUUID(),receivedMinor:"5000",lines:[{product_id:ids.product,quantity:"1250",price_version:"1"}]};
 const rows=(await Promise.all(Array.from({length:8},()=>post("/v1/cash/checkout",checkout,cashier)))).map(ok);
 assert.ok(rows.every(x=>x.id===rows[0].id));assert.equal(rows[0].total_minor,"4166");assert.equal(rows[0].change_minor,"834");
 const [sale]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE request_id=${checkout.requestId}::uuid`);assert.equal(sale.n,1n);
 const products=ok(await http("/v1/catalog",{token:cashier}));assert.equal(products[0].available,"7750");
});
test("cashier denied administrative cash movement",async()=>{
 error(await post("/v1/cash/movements",{shiftId:shift,requestId:randomUUID(),kind:"ENTRY",amountMinor:"2000",reason:"Fixture"},cashier),403,"FORBIDDEN");
});
test("administrator requires enrolled MFA, valid TOTP, rejects same-step replay",async()=>{
 const a={...base,username:"fixture-admin"};
 error(await post("/v1/auth/login",a),401,"AUTH_DENIED");
 const step=BigInt(Math.floor(Date.now()/30000));const code=totp(secret,step);
 let invalid=(Number(code)+1)%1000000;
 while(matchTotp(secret,String(invalid).padStart(6,"0"))!==null)invalid=(invalid+1)%1000000;
 error(await post("/v1/auth/login",{...a,mfaCode:String(invalid).padStart(6,"0")}),401,"AUTH_DENIED");
 admin=ok(await post("/v1/auth/login",{...a,mfaCode:code})).accessToken;
 assert.equal(ok(await http("/v1/auth/me",{token:admin})).role,"ADMIN");
 error(await post("/v1/auth/login",{...a,mfaCode:code}),401,"AUTH_DENIED");
 error(await post("/v1/auth/login",{...base,tenantId:ids.other_tenant,storeId:ids.other_store,username:"fixture-other",mfaCode:code}),401,"AUTH_DENIED");
});
test("administrator cash movement and blind closure exact accounting",async()=>{
 const b={shiftId:shift,requestId:randomUUID(),kind:"ENTRY",amountMinor:"2000",reason:"Fixture entry"};
 const a=ok(await post("/v1/cash/movements",b,admin));assert.equal(a.amount_minor,"2000");
 assert.deepEqual(ok(await post("/v1/cash/movements",b,admin)),a);
 close={shiftId:shift,requestId:randomUUID(),countedMinor:"16000"};
 const c=ok(await post("/v1/cash/close",close,cashier));
 assert.equal(c.expected_minor,"16166");assert.equal(c.difference_minor,"-166");
 assert.deepEqual(ok(await post("/v1/cash/close",close,cashier)),c);
 assert.equal(ok(await post("/v1/cash/checkout",checkout,cashier)).total_minor,"4166");
 error(await post("/v1/cash/checkout",{...checkout,requestId:randomUUID()},cashier),409,"SHIFT_CLOSED");
 const [event]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.outbox WHERE aggregate_id=${shift}::uuid AND event_type='cash.shift.closed.v1'`);
 assert.equal(event.n,1n);
});
test("logout revokes session and rejects subsequent commerce",async()=>{
 assert.deepEqual(ok(await post("/v1/auth/logout",undefined,cashier)),{revoked:true});
 error(await http("/v1/auth/me",{token:cashier}),401,"SESSION_INVALID");
 error(await post("/v1/cash/checkout",checkout,cashier),401,"SESSION_INVALID");
 assert.deepEqual(ok(await post("/v1/auth/logout",undefined,cashier)),{revoked:false});
});
test("membership revocation and credential rotation invalidate sessions",async()=>{
 const token=ok(await post("/v1/auth/login",base)).accessToken;
 await owner.$executeRaw(Prisma.sql`UPDATE retail.staff_store SET active=false WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND staff_id=${ids.cashier}::uuid`);
 error(await http("/v1/catalog",{token}),401,"SESSION_INVALID");
 await owner.$executeRaw(Prisma.sql`UPDATE retail.staff_store SET active=true WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND staff_id=${ids.cashier}::uuid`);
 error(await http("/v1/auth/me",{token}),401,"SESSION_INVALID");
 const token2=ok(await post("/v1/auth/login",base)).accessToken;
 const replacement=await hashPassword(randomBytes(32).toString("hex"));
 await owner.$executeRaw(Prisma.sql`UPDATE retail.credential SET password_hash=${replacement} WHERE tenant_id=${ids.tenant}::uuid AND staff_id=${ids.cashier}::uuid`);
 error(await http("/v1/auth/me",{token:token2}),401,"SESSION_INVALID");
 error(await http("/v1/auth/me",{token}),401,"SESSION_INVALID");
});

test("expired administrator token cannot read or mutate",async()=>{
 await owner.$executeRaw(Prisma.sql`UPDATE retail.auth_session SET created_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE token_hash=${tokenHash(admin)}`);
 error(await http("/v1/auth/me",{token:admin}),401,"SESSION_INVALID");
 error(await post("/v1/cash/movements",{shiftId:shift,requestId:randomUUID(),kind:"ENTRY",amountMinor:"1",reason:"Fixture"},admin),401,"SESSION_INVALID");
});
test("bounded account login throttle",async()=>{
 const b={...base,username:"fixture-limit",password:"incorrect-password"};
 for(let i=0;i<8;i++)error(await post("/v1/auth/login",b),401,"AUTH_DENIED");
 error(await post("/v1/auth/login",b),429,"LOGIN_RATE_LIMIT");
});
