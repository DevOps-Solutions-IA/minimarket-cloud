import test,{before,after} from "node:test";
import assert from "node:assert/strict";
import {readFileSync,writeFileSync,mkdtempSync,rmSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {createServer as createHttpsServer} from "node:https";
import {execFileSync} from "node:child_process";
import {createTerminalEnrollment,terminalProofHeader} from "../../../services/offline-terminal/terminal-credential.mjs";
import {createOfflineHttpsTransport} from "../../../services/offline-sync/https-transport.mjs";
import {OfflineTerminalQueue} from "../../../services/offline-terminal/queue.mjs";
import {OfflineSyncCoordinator} from "../../../services/offline-sync/sync.mjs";
import {runOfflineRetryLoop} from "../../../services/offline-sync/retry-loop.mjs";
import {createRetailClient} from "../../../packages/api-client/src/client.ts";
import {randomUUID,randomBytes,createHash} from "node:crypto";
import {PDFDocument,PDFArray,PDFRawStream,decodePDFRawStream} from "pdf-lib";
import {PrismaClient,Prisma} from "@prisma/client";
import {DocumentDispatcher} from "../../../dist/api/document-dispatch.js";
import {createApi} from "../../../dist/api/app.js";
import {canonicalAuthPeer} from "../../../dist/api/auth.js";
import {observeDeclaredHttp,declaredOperations,sealCoverage} from "../../../tools/contracts/http-coverage.mjs";
import {validateOutboxEvent,outboxSchemas} from "../../../tools/contracts/outbox-contract.mjs";
const stopCoverage=observeDeclaredHttp();
import {totp,matchTotp,encryptMfa,decryptMfa,readMfaKey,hashPassword,tokenHash} from "../../../dist/api/credentials.js";
const ids=JSON.parse(process.env.FIXTURE_IDS);
const password=process.env.FIXTURE_PASSWORD;
const secret=Buffer.from(process.env.FIXTURE_MFA_SECRET,"hex");
const owner=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_OWNER_URL}}});
const runtime=new PrismaClient();
const verifier=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_VERIFIER_URL}}});
const delivery=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_DELIVERY_URL}}});
let app,url,cashier,admin,shift,checkout,close,terminalSecret,terminalEnrollment,terminalFile,terminalDir,tlsDir,tlsServer,tlsOrigin,tlsCA;
let tlsCalls=0,tlsDropNext=false,tlsRedirectNext=false;
const base={tenantId:ids.tenant,storeId:ids.store,username:"fixture-cashier",password};
async function http(path,{method="GET",token,body,terminalProof}={}){
 const headers={};if(token)headers.authorization="Bearer "+token;
 if(terminalProof!==undefined)headers["x-terminal-proof"]=terminalProof;
 if(body!==undefined)headers["content-type"]="application/json";
 const r=await fetch(url+path,{method,headers,...(body!==undefined?{body:JSON.stringify(body)}:{})});
 return {status:r.status,body:await r.json(),headers:r.headers};
}
const proofPaths=new Set(["/v1/offline/reserve","/v1/offline/reserve-batch","/v1/offline/reconcile","/v1/offline/budget/reserve","/v1/offline/budget/reconcile"]);
const post=(path,body,token,terminalProof=proofPaths.has(path)?terminalSecret:undefined)=>http(path,{method:"POST",body,token,terminalProof});
const terminalCredentialHash=proof=>createHash("sha256").update("minimarket-terminal-v1:"+proof,"ascii").digest("hex");
const ok=(r)=>{assert.equal(r.status,200,JSON.stringify(r.body));return r.body;};
const error=(r,status,code)=>{assert.equal(r.status,status,JSON.stringify(r.body));assert.equal(r.body.code,code);};
before(async()=>{app=await createApi();await app.listen(0,"127.0.0.1");url=await app.getUrl();});
after(async()=>{
 if(tlsServer){tlsServer.closeAllConnections();await new Promise(resolve=>tlsServer.close(resolve));}
 if(tlsDir)rmSync(tlsDir,{recursive:true,force:true});
 if(terminalDir)rmSync(terminalDir,{recursive:true,force:true});
 await app?.close();await runtime.$disconnect();await verifier.$disconnect();await delivery.$disconnect();await owner.$disconnect();stopCoverage();});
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
 assert.equal(Object.keys(doc.paths).length,68);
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
 const rows=[];
 for(let batch=0;batch<10;batch++)rows.push(...(await Promise.all(Array.from({length:10},()=>post("/v1/cash/checkout",checkout,cashier)))).map(ok));
 assert.equal(rows.length,100);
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
// Supply slice shares the authenticated fixture; no external provider or customer data.
let supplyProduct,category,supplier,order1,order2,supplyShift,firstReceipt,secondReceipt,thirdReceipt,earlyReceipt;
const cmd=(action,fields,requestId=randomUUID())=>({action,requestId,...fields});
const supply=(b,token=admin)=>post("/v1/supply/commands",b,token);
const report=async(id=supplyProduct)=>ok(await http("/v1/supply/report?productId="+id,{token:admin}));
const purchase=async(id=order1)=>ok(await http("/v1/supply/purchase?orderId="+id,{token:admin}));
const future=(days)=>new Date(Date.now()+days*86400000).toISOString().slice(0,10);
test("supply admin permission and historical unknown costs",async()=>{
 const b=cmd("category",{name:"Fixture Produce"});
 error(await supply(b,cashier),403,"FORBIDDEN");
 error(await http("/v1/supply/report?productId="+ids.product,{token:cashier}),403,"FORBIDDEN");
 error(await supply({...b,tenantId:ids.other_tenant}),400,"INVALID_INPUT");
 const legacy=await report(ids.product);
 assert.equal(legacy.valuationKnown,false);assert.equal(legacy.alert,"UNKNOWN");assert.equal(legacy.valueMinor,null);assert.equal(legacy.sales.grossMarginMinor,null);assert.equal(legacy.sales.unknownCostLines,"2");
 error(await supply(cmd("track",{productId:ids.product,minimum:"1",maximum:"100"})),409,"LEGACY_STOCK_RECONCILIATION_REQUIRED");
 error(await reportForeign(),400,"SUPPLY_PRODUCT_UNAVAILABLE");
 async function reportForeign(){return http("/v1/supply/report?productId="+ids.other_product,{token:admin});}
});
test("catalog category, supplier, product, code and optimistic price update",async()=>{
 const b=cmd("category",{name:"Fixture Produce"});category=ok(await supply(b)).id;
 assert.deepEqual(ok(await supply(b)),{id:category});
 error(await supply({...b,name:"Changed"}),409,"IDEMPOTENCY_CONFLICT");
 supplier=ok(await supply(cmd("supplier",{name:"Fixture Supplier"}))).id;
 supplyProduct=ok(await supply(cmd("product",{sku:"FRUVER-X",name:"Fixture Fruit",unit:"GRAM",categoryId:category}))).id;
 ok(await supply(cmd("product-update",{productId:supplyProduct,name:"Fixture Fruit Updated",categoryId:category,active:true})));
 const code=cmd("code",{productId:supplyProduct,kind:"PLU",code:"90001"});ok(await supply(code));
 error(await supply({...code,requestId:randomUUID()}),409,"RESOURCE_CONFLICT");
 const price=cmd("price",{productId:supplyProduct,priceMinor:"5000",expectedVersion:"0"});
 assert.equal(ok(await supply(price)).version,"1");
 assert.equal(ok(await supply(price)).version,"1");
 error(await supply({...price,requestId:randomUUID()}),409,"STALE_PRICE");
 assert.equal(ok(await supply(cmd("price",{productId:supplyProduct,priceMinor:"5000",expectedVersion:"1"}))).version,"2");
 ok(await supply(cmd("track",{productId:supplyProduct,minimum:"1000",maximum:"5000"})));
 const v=await report();assert.equal(v.valueMinor,"0");assert.equal(v.alert,"OUT");assert.equal(v.valuationKnown,true);assert.equal(v.minimum,"1000");
});
test("purchase partial receipts conserve exact cumulative cost and replay",async()=>{
 const b=cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"3000",unitCostMinor:"1001"}]});
 order1=ok(await supply(b)).id;assert.equal((await purchase()).status,"OPEN");
 const r1=cmd("receive",{orderId:order1,productId:supplyProduct,quantity:"333",batch:"batch-A",expiresOn:future(2)});
 firstReceipt=ok(await supply(r1)).id;
 const r=ok(await supply(r1));assert.equal(r.costMinor,"333");assert.equal(r.remaining,"2667");
 assert.equal((await purchase()).status,"PARTIAL");
 error(await supply({...r1,quantity:"334"}),409,"IDEMPOTENCY_CONFLICT");
 error(await supply(cmd("receive",{orderId:order1,productId:supplyProduct,quantity:"2668",batch:"overflow",expiresOn:null})),409,"RECEIPT_EXCEEDS_ORDER");
 error(await supply(cmd("receive",{orderId:order1,productId:supplyProduct,quantity:"1",batch:"expired",expiresOn:"2000-01-01"})),400,"INVALID_RECEIPT");
 const r2=cmd("receive",{orderId:order1,productId:supplyProduct,quantity:"667",batch:"batch-B",expiresOn:future(3)});
 const rr=await Promise.all(Array.from({length:5},()=>supply(r2)));rr.forEach(ok);assert.ok(rr.every(x=>x.body.id===rr[0].body.id));
 secondReceipt=rr[0].body.id;assert.equal(rr[0].body.costMinor,"668");
 const r3=ok(await supply(cmd("receive",{orderId:order1,productId:supplyProduct,quantity:"2000",batch:"batch-C",expiresOn:future(4)})));
 thirdReceipt=r3.id;assert.equal(r3.costMinor,"2002");assert.equal(r3.remaining,"0");
 const po=await purchase();assert.equal(po.status,"RECEIVED");assert.equal(po.receivedCostMinor,"3003");
 const v=await report();assert.equal(v.quantity,"3000");assert.equal(v.valueMinor,"3003");assert.equal(v.lotCount,"3");
});
test("weighted average across receipts and FEFO sale cost frozen",async()=>{
 order2=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"3001"}]}))).id;
 earlyReceipt=ok(await supply(cmd("receive",{orderId:order2,productId:supplyProduct,quantity:"1000",batch:"earliest",expiresOn:future(1)}))).id;
 let v=await report();assert.equal(v.valueMinor,"6004");assert.equal(v.quantity,"4000");assert.equal(v.alert,"NORMAL");assert.equal(v.lots[0].id,earlyReceipt);
 supplyShift=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const b={shiftId:supplyShift,requestId:randomUUID(),receivedMinor:"8000",lines:[{product_id:supplyProduct,quantity:"1500",price_version:"2"}]};
 const sale=ok(await post("/v1/cash/checkout",b,cashier));assert.equal(sale.total_minor,"7500");
 assert.deepEqual(ok(await post("/v1/cash/checkout",b,cashier)),sale);
 v=await report();assert.equal(v.quantity,"2500");assert.equal(v.valueMinor,"3752");assert.equal(v.lots[0].id,secondReceipt);assert.equal(v.lots[0].remaining,"500");assert.equal(v.lots[1].id,thirdReceipt);
 assert.deepEqual(v.sales,{revenueMinor:"7500",knownCostMinor:"2252",unknownCostLines:"0",grossMarginMinor:"5248"});
 const rows=await owner.$queryRaw(Prisma.sql`SELECT a.lot_id,a.quantity::text AS quantity FROM retail.lot_allocation a JOIN retail.sale_line sl ON sl.tenant_id=a.tenant_id AND sl.store_id=a.store_id AND sl.stock_request_id=a.request_id WHERE sl.sale_id=${sale.id}::uuid ORDER BY a.lot_id`);
 assert.deepEqual(Object.fromEntries(rows.map(x=>[x.lot_id,x.quantity])),{[earlyReceipt]:"1000",[firstReceipt]:"333",[secondReceipt]:"167"});
});
test("waste cost and expired stock guard; no unvalued tracked movements",async()=>{
 const w=cmd("waste",{productId:supplyProduct,quantity:"500",reason:"Fixture damaged produce"});
 assert.equal(ok(await supply(w)).costMinor,"750");assert.equal(ok(await supply(w)).costMinor,"750");
 let v=await report();assert.equal(v.valueMinor,"3002");assert.equal(v.quantity,"2000");assert.equal(v.wasteCostMinor,"750");
 // Synthetic date-passage fixture; application has no permission to edit lot expiry.
 await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_lot SET expires_on=DATE '2000-01-01' WHERE id=${thirdReceipt}::uuid`);
 v=await report();assert.equal(v.sellable,"0");
 const rows=ok(await http("/v1/catalog",{token:cashier}));assert.equal(rows.find(x=>x.id===supplyProduct).available,"0");
 const sale={shiftId:supplyShift,requestId:randomUUID(),receivedMinor:"10000",lines:[{product_id:supplyProduct,quantity:"1",price_version:"2"}]};
 error(await post("/v1/cash/checkout",sale,cashier),409,"INSUFFICIENT_UNEXPIRED_STOCK");
 assert.equal((await report()).quantity,"2000");
 await assert.rejects(owner.$queryRaw(Prisma.sql`SELECT retail.apply_stock_movement(${ids.tenant}::uuid,${ids.store}::uuid,${supplyProduct}::uuid,${randomUUID()}::uuid,${ids.admin}::uuid,'ADJUST',1::bigint,'fixture')`),/TRACKED_MOVEMENT_UNSUPPORTED/);
 assert.equal(ok(await supply(cmd("waste",{productId:supplyProduct,quantity:"2000",reason:"Fixture expired"}))).costMinor,"3002");
 v=await report();assert.equal(v.quantity,"0");assert.equal(v.valueMinor,"0");assert.equal(v.wasteCostMinor,"3752");assert.equal(v.sales.knownCostMinor,"2252");
 const c=ok(await post("/v1/cash/close",{shiftId:supplyShift,requestId:randomUUID(),countedMinor:"17500"},cashier));assert.equal(c.difference_minor,"0");
});
test("supply journal, valuation and runtime permissions are immutable",async()=>{
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.stock_value`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.stock_valuation SET cost_delta=0 WHERE product_id=${supplyProduct}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.purchase_receipt WHERE product_id=${supplyProduct}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT sum(cost_delta)::text AS value,sum(quantity_delta)::text AS quantity FROM retail.stock_valuation WHERE product_id=${supplyProduct}::uuid`);
 assert.deepEqual(r,{value:"0",quantity:"0"});
});
test("exact cost rounding at int64 boundary and competing partial receipts",async()=>{
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT retail.round_cost(9223372036854775807::numeric*4611686018427387903,9223372036854775807::bigint)::text AS rounded,retail.round_cost(4611686018427387903::numeric,9223372036854775807::bigint)::text AS below,retail.round_cost(4611686018427387904::numeric,9223372036854775807::bigint)::text AS above`);
 assert.deepEqual(r,{rounded:"4611686018427387903",below:"0",above:"1"});
 const b=cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1001"}]});
 const order=ok(await supply(b)).id;
 const attempts=[cmd("receive",{orderId:order,productId:supplyProduct,quantity:"1000",batch:"race-A",expiresOn:future(5)}),cmd("receive",{orderId:order,productId:supplyProduct,quantity:"1000",batch:"race-B",expiresOn:future(5)})];
 const results=await Promise.all(attempts.map(x=>supply(x)));
 assert.equal(results.filter(x=>x.status===200).length,1);
 error(results.find(x=>x.status!==200),409,"RECEIPT_EXCEEDS_ORDER");
 assert.equal((await purchase(order)).receivedCostMinor,"1001");
 const v=await report();assert.equal(v.quantity,"1000");assert.equal(v.valueMinor,"1001");
 assert.equal(v.sales.knownCostMinor,"2252");assert.equal(v.sales.grossMarginMinor,"5248");
});
test("multi-line purchase, foreign supplier/product and overflow rollback",async()=>{
 const other=ok(await supply(cmd("product",{sku:"FIXTURE-EACH",name:"Fixture Each",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:other,minimum:"2",maximum:"4"})));
 const b=cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"100",unitCostMinor:"1001"},{productId:other,quantity:"5",unitCostMinor:"20"}]});
 const order=ok(await supply(b)).id;
 assert.equal((await purchase(order)).lines.length,2);
 const bad=cmd("order",{supplierId:supplier,lines:[{productId:other,quantity:"2",unitCostMinor:"9223372036854775807"}]});
 error(await supply(bad),400,"INTEGER_OVERFLOW");
 const [count]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.purchase_order WHERE id=${bad.requestId}::uuid`);assert.equal(count.n,0n);
 error(await supply(cmd("order",{supplierId:randomUUID(),lines:[{productId:other,quantity:"1",unitCostMinor:"1"}]})),400,"SUPPLIER_UNAVAILABLE");
 error(await supply(cmd("order",{supplierId:supplier,lines:[{productId:ids.other_product,quantity:"1",unitCostMinor:"1"}]})),400,"SUPPLY_PRODUCT_UNAVAILABLE");
 ok(await supply(cmd("receive",{orderId:order,productId:other,quantity:"1",batch:"low",expiresOn:null})));
 assert.equal((await report(other)).alert,"LOW");
 ok(await supply(cmd("receive",{orderId:order,productId:other,quantity:"4",batch:"excess",expiresOn:null})));
 assert.equal((await report(other)).alert,"EXCESS");
 assert.equal((await purchase(order)).status,"PARTIAL");
});
let returnSale,returnShift,returnLot,refundFirst,refundSecond,refundCashClose;
const reconcile=(b,token=admin)=>post("/v1/reconciliation/commands",b,token);
const liability=async(orderId=order1)=>ok(await http("/v1/reconciliation/liability?orderId="+orderId,{token:admin}));
test("historical cash refund requires admin, known cost and original lot",async()=>{
 const snapshot=await report();returnLot=snapshot.lots[0].id;
 returnShift=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const sale=ok(await post("/v1/cash/checkout",{shiftId:returnShift,requestId:randomUUID(),receivedMinor:"5000",lines:[{product_id:supplyProduct,quantity:"1000",price_version:"2"}]},cashier));
 returnSale=sale.id;
 const b=cmd("refund",{saleId:returnSale,productId:supplyProduct,lotId:returnLot,shiftId:returnShift,quantity:"333",resellable:true,reason:"Fixture verified resale"});
 refundFirst=b;
 error(await reconcile(b,cashier),403,"FORBIDDEN");
 error(await reconcile({...b,resellable:false}),400,"INVALID_INPUT");
 error(await reconcile({...b,lotId:randomUUID()}),409,"REFUND_EXCEEDS_LOT");
 error(await reconcile({...b,quantity:"1001"}),409,"REFUND_EXCEEDS_SALE");
 error(await reconcile({...b,saleId:randomUUID()}),400,"REFUND_SALE_UNAVAILABLE");
 const result=ok(await reconcile(b));assert.equal(result.refundMinor,"1665");assert.equal(result.costMinor,"333");assert.equal(result.remaining,"667");
 assert.deepEqual(ok(await reconcile(b)),result);
 error(await reconcile({...b,quantity:"334"}),409,"IDEMPOTENCY_CONFLICT");
 const v=await report();assert.equal(v.quantity,"333");assert.equal(v.valueMinor,"333");assert.equal(v.refundMinor,"1665");assert.equal(v.returnedCostMinor,"333");
});
test("concurrent refund completes original amount and cost without duplication",async()=>{
 const base={saleId:returnSale,productId:supplyProduct,lotId:returnLot,shiftId:returnShift,quantity:"667",resellable:true,reason:"Fixture final partial refund"};
 const attempts=[cmd("refund",base),cmd("refund",base)];
 const results=await Promise.all(attempts.map(b=>reconcile(b)));
 assert.equal(results.filter(r=>r.status===200).length,1);
 error(results.find(r=>r.status!==200),409,"REFUND_EXCEEDS_SALE");
 const winner=results.findIndex(r=>r.status===200);refundSecond=attempts[winner];
 assert.equal(results[winner].body.refundMinor,"3335");assert.equal(results[winner].body.costMinor,"668");
 const v=await report();assert.equal(v.quantity,"1000");assert.equal(v.valueMinor,"1001");assert.equal(v.refundMinor,"5000");assert.equal(v.returnedCostMinor,"1001");
 assert.equal(v.lots[0].id,returnLot);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n,sum(refund_minor)::text AS total,sum(cost_minor)::text AS cost FROM retail.sale_refund WHERE sale_id=${returnSale}::uuid`);
 assert.deepEqual(r,{n:2n,total:"5000",cost:"1001"});
 const close=ok(await post("/v1/cash/close",{shiftId:returnShift,requestId:randomUUID(),countedMinor:"10000"},cashier));
 refundCashClose=close;assert.equal(close.expected_minor,"10000");assert.equal(close.difference_minor,"0");
 assert.equal(ok(await reconcile(refundSecond)).refundMinor,"3335");
 error(await reconcile({...refundSecond,requestId:randomUUID()}),409,"SHIFT_CLOSED");
});
test("lot count applies exact signed adjustment with optimistic stock version",async()=>{
 const v=await report();
 const b=cmd("count",{productId:supplyProduct,lotId:returnLot,expectedVersion:v.stockVersion,countedQuantity:"800",addedCostMinor:null,reason:"Fixture physical shortage"});
 error(await reconcile(b,cashier),403,"FORBIDDEN");
 error(await reconcile({...b,addedCostMinor:"0"}),400,"INVALID_STOCK_COUNT");
 const result=ok(await reconcile(b));assert.equal(result.quantityDelta,"-200");assert.equal(result.costDeltaMinor,"-200");
 assert.deepEqual(ok(await reconcile(b)),result);
 error(await reconcile({...b,requestId:randomUUID()}),409,"STALE_STOCK_COUNT");
 const after=await report();assert.equal(after.quantity,"800");assert.equal(after.valueMinor,"801");
 const plus=cmd("count",{productId:supplyProduct,lotId:returnLot,expectedVersion:after.stockVersion,countedQuantity:"900",addedCostMinor:"150",reason:"Fixture verified surplus cost"});
 error(await reconcile({...plus,addedCostMinor:null}),400,"INVALID_STOCK_COUNT");
 const r=ok(await reconcile(plus));assert.equal(r.quantityDelta,"100");assert.equal(r.costDeltaMinor,"150");
 const final=await report();assert.equal(final.valueMinor,"951");assert.equal(final.quantity,"900");
 const noop=ok(await reconcile(cmd("count",{productId:supplyProduct,lotId:returnLot,expectedVersion:final.stockVersion,countedQuantity:"900",addedCostMinor:null,reason:"Fixture confirmed count"})));
 assert.equal(noop.version,final.stockVersion);assert.equal(noop.quantityDelta,"0");assert.equal(noop.costDeltaMinor,"0");
});
test("supplier accrued liability and external payment recording with overpayment protection",async()=>{
 assert.deepEqual(await liability(),{orderId:order1,receivedMinor:"3003",paidMinor:"0",outstandingMinor:"3003"});
 error(await http("/v1/reconciliation/liability?orderId="+order1,{token:cashier}),403,"FORBIDDEN");
 const b=cmd("supplier-payment",{orderId:order1,amountMinor:"1000",reference:"fixture-bank-1"});
 const r=ok(await reconcile(b));assert.equal(r.outstandingMinor,"2003");
 assert.deepEqual(ok(await reconcile(b)),r);
 error(await reconcile({...b,amountMinor:"1001"}),409,"IDEMPOTENCY_CONFLICT");
 error(await reconcile(cmd("supplier-payment",{orderId:order1,amountMinor:"2004",reference:"fixture-over"})),409,"PAYMENT_EXCEEDS_LIABILITY");
 const contenders=[cmd("supplier-payment",{orderId:order1,amountMinor:"2003",reference:"fixture-bank-2"}),cmd("supplier-payment",{orderId:order1,amountMinor:"2003",reference:"fixture-bank-3"})];
 const results=await Promise.all(contenders.map(b=>reconcile(b)));
 assert.equal(results.filter(x=>x.status===200).length,1);error(results.find(x=>x.status!==200),409,"PAYMENT_EXCEEDS_LIABILITY");
 assert.deepEqual(await liability(),{orderId:order1,receivedMinor:"3003",paidMinor:"3003",outstandingMinor:"0"});
 assert.equal((await liability(order2)).outstandingMinor,"3001");
});
test("period finance distinguishes net sales, unknown costs, waste and recorded payments",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/finance/period?from="+day+"&to="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 error(await http("/v1/finance/period?from=2026-12-31&to=2026-01-01",{token:admin}),400,"INVALID_FINANCE_PERIOD");
 const r=ok(await http(path,{token:admin}));
 assert.equal(r.grossSalesMinor,"19999");assert.equal(r.refundMinor,"5000");assert.equal(r.netSalesMinor,"14999");assert.equal(r.knownCostMinor,"2252");assert.equal(r.unknownCostLines,"2");assert.equal(r.grossMarginMinor,null);
 assert.equal(r.wasteCostMinor,"3752");assert.equal(r.inventoryAdjustmentMinor,"-50");assert.equal(r.receiptsMinor,"7105");assert.equal(r.recordedSupplierPaymentsMinor,"3003");assert.equal(r.cashExpenseMinor,"0");
 const none=ok(await http("/v1/finance/period?from=2000-01-01&to=2000-01-01",{token:admin}));assert.equal(none.netSalesMinor,"0");assert.equal(none.grossMarginMinor,"0");
});
test("reconciliation ledgers immutable and runtime cannot bypass APIs",async()=>{
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.sale_refund`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.sale_refund SET refund_minor=0 WHERE sale_id=${returnSale}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.inventory_count WHERE product_id=${supplyProduct}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.supplier_payment WHERE order_id=${order1}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT v.quantity::text AS quantity,v.value_minor::text AS value,(SELECT sum(cost_delta)::text FROM retail.stock_valuation WHERE product_id=v.product_id AND tenant_id=v.tenant_id AND store_id=v.store_id) AS ledger,(SELECT sum(remaining)::text FROM retail.stock_lot WHERE product_id=v.product_id AND tenant_id=v.tenant_id AND store_id=v.store_id) AS lots FROM retail.stock_value v WHERE product_id=${supplyProduct}::uuid`);
 assert.deepEqual(r,{quantity:"900",value:"951",ledger:"951",lots:"900"});
 assert.equal(refundCashClose.expected_minor,"10000");assert.ok(refundFirst.requestId);
});
test("refund denies unknown historical cost, expired lot and insufficient cash",async()=>{
 const shiftA=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"0"},cashier)).id;
 const sale=ok(await post("/v1/cash/checkout",{shiftId:shiftA,requestId:randomUUID(),receivedMinor:"500",lines:[{product_id:supplyProduct,quantity:"100",price_version:"2"}]},cashier));
 ok(await post("/v1/cash/close",{shiftId:shiftA,requestId:randomUUID(),countedMinor:"500"},cashier));
 const shiftB=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"0"},cashier)).id;
 const b=cmd("refund",{saleId:sale.id,productId:supplyProduct,lotId:returnLot,shiftId:shiftB,quantity:"100",resellable:true,reason:"Fixture cash unavailable"});
 error(await reconcile(b),409,"REFUND_CASH_INSUFFICIENT");
 const [legacy]=await owner.$queryRaw(Prisma.sql`SELECT sale_id FROM retail.sale_line WHERE product_id=${ids.product}::uuid LIMIT 1`);
 error(await reconcile({...b,saleId:legacy.sale_id,productId:ids.product}),409,"REFUND_UNKNOWN_COST");
 // Synthetic date passage only; runtime cannot edit lot metadata.
 await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_lot SET expires_on=DATE '2000-01-01' WHERE id=${returnLot}::uuid`);
 error(await reconcile(b),409,"REFUND_LOT_EXPIRED");
 await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_lot SET expires_on=DATE '2099-01-01' WHERE id=${returnLot}::uuid`);
 const c=ok(await post("/v1/cash/close",{shiftId:shiftB,requestId:randomUUID(),countedMinor:"0"},cashier));assert.equal(c.expected_minor,"0");
 const [none]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale_refund WHERE sale_id=${sale.id}::uuid`);assert.equal(none.n,0n);
});
test("concurrent counts on same observed version accept at most one mutation",async()=>{
 const v=await report();const b={productId:supplyProduct,lotId:returnLot,expectedVersion:v.stockVersion,countedQuantity:"700",addedCostMinor:null,reason:"Fixture concurrent count"};
 const results=await Promise.all([reconcile(cmd("count",b)),reconcile(cmd("count",b))]);
 assert.equal(results.filter(x=>x.status===200).length,1);error(results.find(x=>x.status!==200),409,"STALE_STOCK_COUNT");
 const after=await report();assert.equal(after.quantity,"700");assert.equal(BigInt(after.stockVersion),BigInt(v.stockVersion)+1n);
});
let cartShift,adminShift,heldCart,holdBody,otherCart;
const cart=(b,token=cashier)=>post("/v1/cart/commands",b,token);
const cartHold=(shiftId,quantity,price_version="2")=>cmd("hold",{shiftId,ttlSeconds:300,lines:[{product_id:supplyProduct,quantity,price_version}]});
const cartList=async(shiftId,token=cashier)=>ok(await http("/v1/cart/held?shiftId="+shiftId,{token}));
test("terminal-owned reservation reduces sellable stock without changing physical stock or valuation",async()=>{
 const register=randomUUID();
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES(${ids.tenant}::uuid,${ids.store}::uuid,${register}::uuid,'Fixture second register')`);
 cartShift=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 adminShift=ok(await post("/v1/cash/open",{registerId:register,requestId:randomUUID(),openingMinor:"10000"},admin)).id;
 const prior=await report();
 holdBody=cartHold(cartShift,"500");const r=ok(await cart(holdBody));heldCart=r.id;
 assert.equal(r.status,"HELD");assert.deepEqual(ok(await cart(holdBody)),r);
 error(await cart({...holdBody,ttlSeconds:301}),409,"IDEMPOTENCY_CONFLICT");
 const v=await report();assert.equal(v.quantity,prior.quantity);assert.equal(v.valueMinor,prior.valueMinor);assert.equal(v.sellable,"200");assert.equal(v.lots[0].reserved,"500");
 const list=await cartList(cartShift);assert.equal(list.length,1);assert.equal(list[0].id,heldCart);assert.deepEqual(list[0].lines,holdBody.lines);
 error(await http("/v1/cart/held?shiftId="+cartShift,{token:admin}),403,"FORBIDDEN");
 error(await cart(cmd("release",{shiftId:adminShift,cartId:heldCart}),admin),403,"FORBIDDEN");
 error(await post("/v1/cash/close",{shiftId:cartShift,requestId:randomUUID(),countedMinor:"10000"},cashier),409,"SHIFT_HAS_HELD_CARTS");
});
test("parallel terminals cannot oversell or overreserve stock",async()=>{
 error(await post("/v1/cash/checkout",{shiftId:adminShift,requestId:randomUUID(),receivedMinor:"5000",lines:[{product_id:supplyProduct,quantity:"201",price_version:"2"}]},admin),409,"INSUFFICIENT_AVAILABLE_STOCK");
 const outcomes=await Promise.all([cart(cartHold(adminShift,"200"),admin),cart(cartHold(adminShift,"200"),admin)]);
 assert.equal(outcomes.filter(x=>x.status===200).length,1);error(outcomes.find(x=>x.status!==200),409,"INSUFFICIENT_AVAILABLE_STOCK");
 otherCart=outcomes.find(x=>x.status===200).body.id;
 const v=await report();assert.equal(v.sellable,"0");assert.equal(v.lots[0].reserved,"700");
 error(await supply(cmd("waste",{productId:supplyProduct,quantity:"1",reason:"Fixture reserved waste"})),409,"INSUFFICIENT_AVAILABLE_STOCK");
 error(await reconcile(cmd("count",{productId:supplyProduct,lotId:returnLot,expectedVersion:v.stockVersion,countedQuantity:"699",addedCostMinor:null,reason:"Fixture reserved count"})),409,"INSUFFICIENT_AVAILABLE_STOCK");
 const released=cmd("release",{shiftId:adminShift,cartId:otherCart});
 assert.equal(ok(await cart(released,admin)).status,"RELEASED");assert.equal(ok(await cart(released,admin)).status,"RELEASED");
 assert.equal((await report()).sellable,"200");
});
test("suspended checkout atomic replay and insufficient cash preserve reservation",async()=>{
 const b=cmd("checkout",{shiftId:cartShift,cartId:heldCart,receivedMinor:"1"});
 error(await cart(b),400,"INSUFFICIENT_CASH");assert.equal((await report()).lots[0].reserved,"500");
 const good={...b,receivedMinor:"3000"};
 const results=await Promise.all(Array.from({length:5},()=>cart(good)));results.forEach(ok);
 assert.ok(results.every(x=>x.body.saleId===results[0].body.saleId));assert.equal(results[0].body.totalMinor,"2500");assert.equal(results[0].body.changeMinor,"500");
 const v=await report();assert.equal(v.quantity,"200");assert.equal(v.sellable,"200");assert.equal(v.lots[0].reserved,"0");
 assert.deepEqual(await cartList(cartShift),[]);
 const [row]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE id=${results[0].body.saleId}::uuid`);assert.equal(row.n,1n);
 error(await cart({...good,requestId:randomUUID()}),409,"CART_NOT_HELD");
});
test("price changes fail closed and suspended cart can be released",async()=>{
 const b=cartHold(cartShift,"50");const r=ok(await cart(b));
 ok(await supply(cmd("price",{productId:supplyProduct,priceMinor:"6000",expectedVersion:"2"})));
 error(await cart(cmd("checkout",{shiftId:cartShift,cartId:r.id,receivedMinor:"1000"})),409,"STALE_PRICE");
 assert.equal((await report()).lots[0].reserved,"50");
 ok(await cart(cmd("release",{shiftId:cartShift,cartId:r.id})));
 assert.equal((await report()).sellable,"200");
 error(await cart(cartHold(cartShift,"1")),409,"STALE_PRICE");
});
test("expiry worker automatically releases due carts and never consumes stock",async()=>{
 const prior=await report();const r=ok(await cart(cartHold(cartShift,"100","3")));
 // Advance only the synthetic fixture's expiry, not the host clock.
 await owner.$executeRaw(Prisma.sql`UPDATE retail.suspended_cart SET created_at=clock_timestamp()-interval '2 minutes',expires_at=clock_timestamp()-interval '1 second' WHERE id=${r.id}::uuid`);
 const deadline=Date.now()+10000;
 let status;
 while(Date.now()<deadline){
  const [row]=await owner.$queryRaw(Prisma.sql`SELECT status FROM retail.suspended_cart WHERE id=${r.id}::uuid`);status=row.status;
  if(status==="EXPIRED")break;
  await new Promise(resolve=>setTimeout(resolve,100));
 }
 assert.equal(status,"EXPIRED");
 const v=await report();assert.equal(v.quantity,prior.quantity);assert.equal(v.valueMinor,prior.valueMinor);assert.equal(v.sellable,"200");assert.equal(v.lots[0].reserved,"0");
 error(await cart(cmd("checkout",{shiftId:cartShift,cartId:r.id,receivedMinor:"1000"})),409,"CART_NOT_HELD");
 const c=ok(await post("/v1/cash/close",{shiftId:cartShift,requestId:randomUUID(),countedMinor:"12500"},cashier));assert.equal(c.difference_minor,"0");
 ok(await post("/v1/cash/close",{shiftId:adminShift,requestId:randomUUID(),countedMinor:"10000"},admin));
});
test("cart stock event audit and restricted runtime",async()=>{
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.cart_lot`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.cart_stock_event WHERE cart_id=${heldCart}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT b.reserved::text AS aggregate,(SELECT sum(l.reserved)::text FROM retail.stock_lot l WHERE l.tenant_id=b.tenant_id AND l.store_id=b.store_id AND l.product_id=b.product_id) AS lots FROM retail.stock_balance b WHERE b.product_id=${supplyProduct}::uuid`);
 assert.deepEqual(r,{aggregate:"0",lots:"0"});
});
test("daily cash consolidation reconciles closed shifts without double counting",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/cash/daily?day="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const r=ok(await http(path,{token:admin}));
 assert.equal(r.basis,"SHIFT_CLOSE_DATE");assert.equal(r.closedShifts,"8");assert.equal(r.ledgerDifferenceMinor,"0");
 assert.equal(r.salesMinor,"22999");assert.equal(r.refundMinor,"5000");assert.equal(r.entriesMinor,"2000");
 assert.equal(r.differenceMinor,"-166");
 assert.equal(BigInt(r.expectedMinor),BigInt(r.openingMinor)+BigInt(r.salesMinor)-BigInt(r.refundMinor)+BigInt(r.entriesMinor)-BigInt(r.withdrawalsMinor)-BigInt(r.expensesMinor));
 assert.equal(BigInt(r.countedMinor)-BigInt(r.expectedMinor),BigInt(r.differenceMinor));
 const none=ok(await http("/v1/cash/daily?day=2000-01-01",{token:admin}));assert.equal(none.closedShifts,"0");assert.equal(none.expectedMinor,"0");
});
let mixedShift,mixedRequest,cardProof,transferProof,mixedSale,secondRequest,secondProof;
const mixed=(b,token=cashier)=>post("/v1/cash/checkout-mixed",b,token);
const mixedBody=(requestId,paymentIds,quantity="100",receivedMinor="400")=>({shiftId:mixedShift,requestId,receivedMinor,paymentIds,lines:[{product_id:supplyProduct,quantity,price_version:"3"}]});
const proof=(requestId,method,amount,shiftId=mixedShift)=>({id:randomUUID(),requestId,method,amount,shiftId,ref:randomUUID(),at:new Date(),digest:randomBytes(32).toString("hex")});
const record=(p,db=verifier)=>db.$queryRaw(Prisma.sql`SELECT retail.record_payment_confirmation(${ids.tenant}::uuid,${ids.store}::uuid,${p.id}::uuid,${p.shiftId}::uuid,${p.requestId}::uuid,'fixture-provider',${p.ref},${p.method},${BigInt(p.amount)}::bigint,'COP',${p.digest},${p.at}::timestamptz) AS id`);
const reverse=(p,ref,at,digest,db=verifier)=>db.$queryRaw(Prisma.sql`SELECT retail.record_unapplied_reversal(${ids.tenant}::uuid,${ids.store}::uuid,${p.id}::uuid,${ref},${digest},${at}::timestamptz) AS id`);
test("POS cannot manufacture external confirmations; independent role and scope",async()=>{
 mixedShift=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 mixedRequest=randomUUID();cardProof=proof(mixedRequest,"CARD","200");transferProof=proof(mixedRequest,"TRANSFER","100");
 const b=mixedBody(mixedRequest,[cardProof.id,transferProof.id]);
 error(await mixed(b),409,"PAYMENT_NOT_CONFIRMED");
 await assert.rejects(record(cardProof,runtime),/permission denied/);
 await assert.rejects(verifier.$queryRaw(Prisma.sql`SELECT retail.auth_identity('fake')`),/permission denied/);
 await assert.rejects(verifier.$queryRaw(Prisma.sql`SELECT * FROM retail.payment_confirmation`),/permission denied/);
 assert.equal((await record(cardProof))[0].id,cardProof.id);
 assert.equal((await record(cardProof))[0].id,cardProof.id);
 await assert.rejects(record({...cardProof,amount:"201"}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(record({...cardProof,id:randomUUID()}),e=>e.code==="P2010"&&e.meta?.code==="23505");
 error(await mixed(b),409,"PAYMENT_NOT_CONFIRMED");
 error(await mixed({...b,paymentIds:[cardProof.id],receivedMinor:"399"}),400,"INSUFFICIENT_CASH");
 assert.equal((await record(transferProof))[0].id,transferProof.id);
 error(await mixed({...b,paymentIds:[cardProof.id]}),409,"PAYMENT_SELECTION_INCOMPLETE");
 error(await mixed({...b,paymentIds:[cardProof.id,cardProof.id]}),400,"INVALID_PAYMENT_SELECTION");
 error(await mixed({...b,requestId:randomUUID()}),409,"PAYMENT_NOT_CONFIRMED");
 assert.equal((await report()).quantity,"200");
});
test("mixed sale atomic with exact cash change and no duplicated confirmation",async()=>{
 const b=mixedBody(mixedRequest,[cardProof.id,transferProof.id]);
 error(await mixed({...b,receivedMinor:"299"}),400,"INSUFFICIENT_CASH");
 const rs=await Promise.all(Array.from({length:5},()=>mixed(b)));rs.forEach(ok);
 mixedSale=rs[0].body;assert.ok(rs.every(r=>r.body.id===mixedSale.id));
 assert.deepEqual(mixedSale,{id:mixedSale.id,totalMinor:"600",cashMinor:"300",noncashMinor:"300",changeMinor:"100",currency:"COP"});
 assert.deepEqual(ok(await mixed({...b,paymentIds:[transferProof.id,cardProof.id]})),mixedSale);
 error(await mixed({...b,receivedMinor:"401"}),409,"IDEMPOTENCY_CONFLICT");
 error(await mixed({...b,requestId:randomUUID()}),409,"PAYMENT_NOT_CONFIRMED");
 const [ledger]=await owner.$queryRaw(Prisma.sql`SELECT amount_minor::text AS cash FROM retail.cash_movement WHERE sale_id=${mixedSale.id}::uuid`);assert.equal(ledger.cash,"300");
 const [n]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale_payment WHERE sale_id=${mixedSale.id}::uuid`);assert.equal(n.n,2n);
 assert.equal((await report()).quantity,"100");
 error(await reconcile(cmd("refund",{saleId:mixedSale.id,productId:supplyProduct,lotId:returnLot,shiftId:mixedShift,quantity:"1",resellable:true,reason:"Fixture unsafe cash refund"})),409,"MIXED_REFUND_UNSUPPORTED");
 await assert.rejects(reverse(cardProof,randomUUID(),new Date(),randomBytes(32).toString("hex")),/UNAPPLIED_REVERSAL_REQUIRED/);
});
test("fully electronic sale contributes zero cash and cannot be replayed as cash",async()=>{
 secondRequest=randomUUID();secondProof=proof(secondRequest,"TRANSFER","300");await record(secondProof);
 const b=mixedBody(secondRequest,[secondProof.id],"50","0");
 const s=ok(await mixed(b));assert.equal(s.cashMinor,"0");assert.equal(s.noncashMinor,"300");assert.equal(s.changeMinor,"0");
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT amount_minor::text AS cash FROM retail.cash_movement WHERE sale_id=${s.id}::uuid`);assert.equal(r.cash,"0");
 const {paymentIds,...cashBody}=b;assert.equal(paymentIds.length,1);
 error(await post("/v1/cash/checkout",cashBody,cashier),409,"IDEMPOTENCY_CONFLICT");
});
test("unapplied overpayment blocks close until independently reversed",async()=>{
 const req=randomUUID(),p=proof(req,"CARD","301");await record(p);
 const b=mixedBody(req,[p.id],"50","0");
 error(await mixed(b),409,"NONCASH_EXCEEDS_TOTAL");
 error(await post("/v1/cash/close",{shiftId:mixedShift,requestId:randomUUID(),countedMinor:"10300"},cashier),409,"SHIFT_HAS_UNAPPLIED_PAYMENTS");
 const ref=randomUUID(),at=new Date(),digest=randomBytes(32).toString("hex");
 await assert.rejects(reverse(p,ref,at,digest,runtime),/permission denied/);
 assert.equal((await reverse(p,ref,at,digest))[0].id,p.id);
 assert.equal((await reverse(p,ref,at,digest))[0].id,p.id);
 error(await mixed(b),409,"PAYMENT_NOT_CONFIRMED");
 const c=ok(await post("/v1/cash/close",{shiftId:mixedShift,requestId:randomUUID(),countedMinor:"10300"},cashier));assert.equal(c.expected_minor,"10300");assert.equal(c.difference_minor,"0");
 assert.equal((await report()).quantity,"50");
});
test("late confirmation remains visible and electronic totals reconcile independently of cash",async()=>{
 const late=proof(randomUUID(),"CARD","17");await record(late);
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/payments/daily?day="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const r=ok(await http(path,{token:admin}));
 assert.equal(r.confirmedCardMinor,"518");assert.equal(r.confirmedTransferMinor,"400");
 assert.equal(r.appliedConfirmedMinor,"600");assert.equal(r.unappliedConfirmedMinor,"17");assert.equal(r.reversedConfirmedMinor,"301");assert.equal(r.unappliedCount,"1");
 assert.equal(r.noncashSalesMinor,"600");assert.equal(r.cashSalesMinor,"23299");assert.equal(r.grossSalesMinor,"23899");
 const daily=ok(await http("/v1/cash/daily?day="+day,{token:admin}));assert.equal(daily.salesMinor,"23299");assert.equal(daily.ledgerDifferenceMinor,"0");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.payment_confirmation`),/permission denied/);
});
let operatingShift,operatingCart,operatingSale,createdCashier,finalizedDay;
const cancel=(b,token=admin)=>post("/v1/sales/cancel",b,token);
const cancelBody=(saleId,shiftId)=>({requestId:randomUUID(),saleId,shiftId,resellable:true,reason:"Fixture physical verification"});
const completedRefund=(p,cancelId,db=verifier)=>db.$queryRaw(Prisma.sql`SELECT retail.record_completed_refund(${ids.tenant}::uuid,${ids.store}::uuid,${p.id}::uuid,${cancelId}::uuid,${BigInt(p.amount)}::bigint,${randomUUID()},${randomBytes(32).toString("hex")},${new Date()}::timestamptz) AS id`);
test("full mixed cancellation requires independent original tender refunds and restores history",async()=>{
 operatingShift=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const b=cancelBody(mixedSale.id,operatingShift);
 error(await cancel(b,cashier),403,"FORBIDDEN");
 error(await cancel(b),409,"ELECTRONIC_REFUND_REQUIRED");
 const prior=await report();
 await assert.rejects(completedRefund(cardProof,b.requestId,runtime),/permission denied/);
 await completedRefund(cardProof,b.requestId);
 error(await cancel(b),409,"ELECTRONIC_REFUND_REQUIRED");
 assert.equal((await report()).quantity,prior.quantity);
 await completedRefund(transferProof,b.requestId);
 const outcomes=await Promise.all(Array.from({length:4},()=>cancel(b)));
 outcomes.forEach(ok);
 assert.deepEqual(outcomes[0].body,{id:b.requestId,saleId:mixedSale.id,refundMinor:"600",cashRefundMinor:"300",electronicRefundMinor:"300"});
 assert.ok(outcomes.every(x=>x.body.id===b.requestId));
 error(await cancel({...b,requestId:randomUUID()}),409,"IDEMPOTENCY_CONFLICT");
 const after=await report();assert.equal(BigInt(after.quantity),BigInt(prior.quantity)+100n);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT sum(refund_minor)::text AS refund,sum(cash_refund_minor)::text AS cash,sum(cost_minor)::text AS cost FROM retail.sale_refund WHERE cancellation_id=${b.requestId}::uuid`);
 const [v]=await owner.$queryRaw(Prisma.sql`SELECT (-v.cost_delta)::text AS cost FROM retail.sale_line l JOIN retail.stock_valuation v ON v.tenant_id=l.tenant_id AND v.store_id=l.store_id AND v.request_id=l.stock_request_id WHERE l.sale_id=${mixedSale.id}::uuid`);
 assert.deepEqual(r,{refund:"600",cash:"300",cost:v.cost});
 error(await cancel(cancelBody(returnSale,operatingShift)),409,"SALE_ALREADY_PARTIALLY_REFUNDED");
});
test("mixed suspended checkout consumes confirmations and rolls back failed recovery",async()=>{
 const h=ok(await cart(cartHold(operatingShift,"100","3")));operatingCart=h.id;
 const b=cmd("checkout-mixed",{shiftId:operatingShift,cartId:h.id,receivedMinor:"250",paymentIds:[randomUUID()]});
 error(await cart(b),409,"PAYMENT_NOT_CONFIRMED");
 assert.equal((await report()).lots[0].reserved,"100");
 const p=proof(b.requestId,"TRANSFER","400",operatingShift);await record(p);
 b.paymentIds=[p.id];
 error(await cart({...b,receivedMinor:"199"}),400,"INSUFFICIENT_CASH");
 assert.equal((await report()).lots[0].reserved,"100");
 const r=ok(await cart(b));operatingSale=r.saleId;
 assert.equal(r.status,"SOLD");assert.equal(r.cashMinor,"200");assert.equal(r.noncashMinor,"400");assert.equal(r.changeMinor,"50");
 assert.deepEqual(ok(await cart(b)),r);
 assert.equal((await report()).quantity,"50");assert.equal((await report()).lots[0].reserved,"0");
});
test("multiline cash sale cancellation is atomic, exact and cannot partially reverse unknown cost",async()=>{
 const [each]=await owner.$queryRaw(Prisma.sql`SELECT id FROM retail.product WHERE tenant_id=${ids.tenant}::uuid AND sku='FIXTURE-EACH'`);
 ok(await supply(cmd("price",{productId:each.id,priceMinor:"20",expectedVersion:"0"})));
 const b={shiftId:operatingShift,requestId:randomUUID(),receivedMinor:"340",lines:[{product_id:supplyProduct,quantity:"50",price_version:"3"},{product_id:each.id,quantity:"2",price_version:"1"}]};
 const sale=ok(await post("/v1/cash/checkout",b,cashier));
 assert.equal(sale.total_minor,"340");
 const r=ok(await cancel(cancelBody(sale.id,operatingShift)));assert.equal(r.cashRefundMinor,"340");assert.equal(r.electronicRefundMinor,"0");
 assert.equal((await report()).quantity,"50");assert.equal((await report(each.id)).quantity,"5");
 const legacy=ok(await post("/v1/cash/checkout",{...b,requestId:randomUUID(),receivedMinor:"63",lines:[{product_id:supplyProduct,quantity:"10",price_version:"3"},{product_id:ids.product,quantity:"1",price_version:"1"}]},cashier));
 const pre=await report();const rejected=cancelBody(legacy.id,operatingShift);
 error(await cancel(rejected),409,"REFUND_UNKNOWN_COST");
 assert.deepEqual(await report(),pre);
 const [n]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale_cancellation WHERE id=${rejected.requestId}::uuid`);assert.equal(n.n,0n);
 const close=ok(await post("/v1/cash/close",{shiftId:operatingShift,requestId:randomUUID(),countedMinor:"9963"},cashier));
 assert.equal(close.expected_minor,"9963");assert.equal(close.difference_minor,"0");
});
test("delivery target requires admin and explicit versioned authorization",async()=>{
 const q={requestId:randomUUID(),expectedVersion:"0",target:"synthetic-test-recipient",enabled:true};
 error(await post("/v1/reports/delivery-target",q,cashier),403,"FORBIDDEN");
 assert.deepEqual(ok(await post("/v1/reports/delivery-target",q,admin)),{version:"1",enabled:true});
 assert.deepEqual(ok(await post("/v1/reports/delivery-target",q,admin)),{version:"1",enabled:true});
 error(await post("/v1/reports/delivery-target",{...q,requestId:randomUUID()},admin),409,"STALE_DELIVERY_TARGET");
});
test("daily closure snapshots prior closed shifts once and cannot be rewritten",async()=>{
 const [dt]=await owner.$queryRaw(Prisma.sql`SELECT ((clock_timestamp() AT TIME ZONE 'America/Bogota')::date-1)::text AS day`);
 const day=dt.day;const register=randomUUID();const sh=randomUUID();const oldOpen=randomUUID();
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES(${ids.tenant}::uuid,${ids.store}::uuid,${register}::uuid,'Fixture prior day register')`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.cash_shift(tenant_id,store_id,id,register_id,actor_id,open_request_id,opening_minor,opened_at) VALUES(${ids.tenant}::uuid,${ids.store}::uuid,${oldOpen}::uuid,${register}::uuid,${ids.admin}::uuid,${randomUUID()}::uuid,0,(${day}::date+time '10:00') AT TIME ZONE 'America/Bogota')`);
 const b={requestId:randomUUID(),day};
 error(await post("/v1/cash/finalize-day",b,cashier),403,"FORBIDDEN");
 error(await post("/v1/cash/finalize-day",b,admin),409,"DAY_HAS_OPEN_SHIFTS");
 ok(await post("/v1/cash/close",{shiftId:oldOpen,requestId:randomUUID(),countedMinor:"0"},admin));
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.cash_shift(tenant_id,store_id,id,register_id,actor_id,open_request_id,opening_minor,opened_at,close_request_id,closed_at,close_actor_id,expected_minor,counted_minor,difference_minor) VALUES(${ids.tenant}::uuid,${ids.store}::uuid,${sh}::uuid,${register}::uuid,${ids.admin}::uuid,${randomUUID()}::uuid,1234,(${day}::date+time '11:00') AT TIME ZONE 'America/Bogota',${randomUUID()}::uuid,(${day}::date+time '12:00') AT TIME ZONE 'America/Bogota',${ids.admin}::uuid,1234,1234,0)`);
 const result=ok(await post("/v1/cash/finalize-day",b,admin));finalizedDay=result;
 assert.equal(result.cash.closedShifts,"1");assert.equal(result.cash.expectedMinor,"1234");assert.equal(result.cash.ledgerDifferenceMinor,"0");
 assert.deepEqual(ok(await post("/v1/cash/finalize-day",b,admin)),result);
 assert.deepEqual(ok(await http("/v1/cash/finalized-day?day="+day,{token:admin})),result);
 error(await post("/v1/cash/finalize-day",{...b,requestId:randomUUID()},admin),409,"DAY_ALREADY_FINALIZED");
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.daily_closure SET snapshot='{}' WHERE id=${b.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 const late=proof(randomUUID(),"CARD","11",sh);late.at=new Date(day+"T15:00:00-05:00");await record(late);
 assert.equal(ok(await http("/v1/payments/daily?day="+day,{token:admin})).unappliedConfirmedMinor,"11");
 assert.deepEqual(ok(await http("/v1/cash/finalized-day?day="+day,{token:admin})),result);
});
test("administrator provisions cashier, resets credentials and manages activation without leaking secrets",async()=>{
 const newPass=randomBytes(24).toString("hex"),replacement=randomBytes(24).toString("hex");
 createdCashier=randomUUID();const b=cmd("create",{targetId:createdCashier,username:"fixture-managed",password:newPass});
 const manage=(x,token=admin)=>post("/v1/staff/commands",x,token);
 error(await manage(b,cashier),403,"FORBIDDEN");assert.deepEqual(ok(await manage(b)),{id:createdCashier,version:"1"});
 error(await manage(b),409,"IDEMPOTENCY_CONFLICT");
 const login={...base,username:"fixture-managed",password:newPass};
 const token=ok(await post("/v1/auth/login",login)).accessToken;
 const list=ok(await http("/v1/staff",{token:admin}));assert.deepEqual(list.find(x=>x.id===createdCashier),{id:createdCashier,username:"fixture-managed",role:"CASHIER",active:true,version:"1"});
 error(await http("/v1/staff",{token}),403,"FORBIDDEN");
 error(await manage(cmd("reset",{targetId:ids.admin,expectedVersion:"1",password:replacement})),403,"FORBIDDEN");
 const reset=cmd("reset",{targetId:createdCashier,expectedVersion:"1",password:replacement});
 assert.equal(ok(await manage(reset)).version,"2");
 error(await http("/v1/auth/me",{token}),401,"SESSION_INVALID");
 error(await post("/v1/auth/login",login),401,"AUTH_DENIED");
 const next=ok(await post("/v1/auth/login",{...login,password:replacement})).accessToken;
 error(await manage({...reset,requestId:randomUUID()}),409,"STALE_CREDENTIAL_VERSION");
 ok(await manage(cmd("deactivate",{targetId:createdCashier,expectedVersion:"2"})));
 error(await http("/v1/auth/me",{token:next}),401,"SESSION_INVALID");
 ok(await manage(cmd("activate",{targetId:createdCashier,expectedVersion:"2"})));
 assert.equal(ok(await http("/v1/staff",{token:admin})).find(x=>x.id===createdCashier).active,true);
 const [audit]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.staff_admin_event WHERE target_id=${createdCashier}::uuid`);assert.equal(audit.n,4n);
});
test("administrator enrollment validates MFA and requires both factors",async()=>{
 const target=randomUUID(),secret2=randomBytes(20),password2=randomBytes(24).toString("hex"),code=totp(secret2,BigInt(Math.floor(Date.now()/30000)));
 const b=cmd("create-admin",{targetId:target,username:"fixture-new-admin",password:password2,mfaSecretHex:secret2.toString("hex"),mfaCode:code});
 let bad=(Number(code)+1)%1000000;while(matchTotp(secret2,String(bad).padStart(6,"0"))!==null)bad=(bad+1)%1000000;
 error(await post("/v1/staff/commands",{...b,mfaCode:String(bad).padStart(6,"0")},admin),400,"INVALID_MFA_PROOF");
 assert.equal(ok(await post("/v1/staff/commands",b,admin)).id,target);
 const login={...base,username:"fixture-new-admin",password:password2};
 error(await post("/v1/auth/login",login),401,"AUTH_DENIED");
 const t=ok(await post("/v1/auth/login",{...login,mfaCode:code})).accessToken;
 assert.equal(ok(await http("/v1/auth/me",{token:t})).role,"ADMIN");
});
test("administrator recovery is scoped, one-time and revokes old sessions",async()=>{
 const target=randomUUID(),originalSecret=randomBytes(20),originalPassword=randomBytes(24).toString("hex");
 const username="fixture-recovery-admin",step=BigInt(Math.floor(Date.now()/30000));
 const enrollment=cmd("create-admin",{targetId:target,username,password:originalPassword,mfaSecretHex:originalSecret.toString("hex"),mfaCode:totp(originalSecret,step)});
 ok(await post("/v1/staff/commands",enrollment,admin));
 const login={...base,username,password:originalPassword,mfaCode:enrollment.mfaCode};
 const token=ok(await post("/v1/auth/login",login)).accessToken;
 error(await post("/v1/auth/recovery/issue",undefined,cashier),403,"FORBIDDEN");
 const first=ok(await post("/v1/auth/recovery/issue",undefined,token)).recoveryCode;
 const code=ok(await post("/v1/auth/recovery/issue",undefined,token)).recoveryCode;
 assert.notEqual(first,code);
 const nextSecret=randomBytes(20),nextPassword=randomBytes(24).toString("hex");
 const previousStep=BigInt(Math.floor(Date.now()/30000))-1n;
 const payload={tenantId:ids.tenant,storeId:ids.store,username,recoveryCode:code,password:nextPassword,mfaSecretHex:nextSecret.toString("hex"),mfaCode:totp(nextSecret,previousStep)};
 error(await post("/v1/auth/recovery/complete",{...payload,recoveryCode:first}),401,"AUTH_DENIED");
 error(await post("/v1/auth/recovery/complete",{...payload,storeId:randomUUID()}),401,"AUTH_DENIED");
 const results=await Promise.all([post("/v1/auth/recovery/complete",payload),post("/v1/auth/recovery/complete",payload)]);
 assert.deepEqual(results.map(r=>r.status).sort(),[200,401]);
 assert.deepEqual(results.find(r=>r.status===200).body,{recovered:true});
 error(await http("/v1/auth/me",{token}),401,"SESSION_INVALID");
 error(await post("/v1/auth/login",login),401,"AUTH_DENIED");
 error(await post("/v1/auth/login",{...login,password:nextPassword,mfaCode:undefined}),401,"AUTH_DENIED");
 const fresh=ok(await post("/v1/auth/login",{...login,password:nextPassword,mfaCode:totp(nextSecret,BigInt(Math.floor(Date.now()/30000)))})).accessToken;
 assert.equal(ok(await http("/v1/auth/me",{token:fresh})).staff_id,target);
 const [r]=await owner.$queryRaw(Prisma.sql`SELECT token_hash,used_at FROM retail.account_recovery WHERE tenant_id=${ids.tenant}::uuid AND staff_id=${target}::uuid`);
 assert.equal(r.token_hash,tokenHash(code));assert.ok(r.used_at);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.account_recovery`),/permission denied/);
});
test("database-backed net analytics preserves unknown margin and stock thresholds",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/analytics?from="+day+"&to="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const r=ok(await http(path,{token:admin}));assert.equal(r.basis,"NET_EVENT_DATE");
 const finance=ok(await http("/v1/finance/period?from="+day+"&to="+day,{token:admin}));
 assert.equal(r.products.reduce((n,p)=>n+BigInt(p.netRevenueMinor),0n).toString(),finance.netSalesMinor);
 assert.equal(r.products.find(x=>x.id===ids.product).grossMarginMinor,null);
 const item=r.alerts.find(x=>x.id===supplyProduct);assert.equal(item.available,"40");assert.equal(item.state,"LOW");
 assert.ok(r.products.every(x=>BigInt(x.quantityRank)>=1n));
 assert.equal(ok(await http(path+"&limit=1",{token:admin})).products.length,1);
 assert.ok(finalizedDay.id&&operatingCart&&operatingSale);
});
const refreshAlerts=(token=admin)=>post("/v1/analytics/alerts/refresh",undefined,token);
const alertHistory=async()=>ok(await http("/v1/analytics/alerts/history",{token:admin}));
test("persistent alerts deduplicate transitions and preserve resolved history",async()=>{
 error(await refreshAlerts(cashier),403,"FORBIDDEN");
 const [each]=await owner.$queryRaw(Prisma.sql`SELECT id FROM retail.product WHERE tenant_id=${ids.tenant}::uuid AND sku='FIXTURE-EACH'`);
 ok(await refreshAlerts());const before=await alertHistory();
 assert.ok(before.some(x=>x.productId===supplyProduct&&x.type==="LOW"&&x.transition==="OPENED"));
 const excess=before.find(x=>x.productId===each.id&&x.type==="EXCESS"&&x.transition==="OPENED");assert.ok(excess);
 assert.equal(ok(await refreshAlerts()).transitions,"0");
 await Promise.all([refreshAlerts(),refreshAlerts()]).then(rs=>rs.forEach(ok));
 assert.deepEqual(await alertHistory(),before);
 ok(await supply(cmd("waste",{productId:each.id,quantity:"1",reason:"Fixture alert resolution"})));
 ok(await refreshAlerts());
 const after=await alertHistory();
 const resolved=after.find(x=>x.productId===each.id&&x.type==="EXCESS"&&x.transition==="RESOLVED");
 assert.ok(resolved&&BigInt(resolved.id)>BigInt(excess.id));
 assert.ok(after.some(x=>x.id===excess.id));
 assert.equal(ok(await refreshAlerts()).transitions,"0");
 assert.deepEqual(ok(await http("/v1/analytics/alerts/history?after="+resolved.id,{token:admin})),[]);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.inventory_alert_event`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.inventory_alert_event SET observed=0 WHERE id=${BigInt(excess.id)}`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("late provider facts produce append-only daily reconciliation revisions",async()=>{
 const day=finalizedDay.day,b={requestId:randomUUID(),day,reason:"Fixture late confirmation"};
 error(await post("/v1/cash/reconcile-day",b,cashier),403,"FORBIDDEN");
 const first=ok(await post("/v1/cash/reconcile-day",b,admin));assert.equal(first.version,"1");assert.equal(first.status,"UNRESOLVED");
 assert.equal(first.previous.payments.unappliedConfirmedMinor,"0");assert.equal(first.current.payments.unappliedConfirmedMinor,"11");
 assert.deepEqual(ok(await post("/v1/cash/reconcile-day",b,admin)),first);
 error(await post("/v1/cash/reconcile-day",{...b,requestId:randomUUID()},admin),409,"NO_RECONCILIATION_CHANGE");
 const [late]=await owner.$queryRaw(Prisma.sql`SELECT id FROM retail.payment_confirmation WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND amount_minor=11 AND (confirmed_at AT TIME ZONE 'America/Bogota')::date=${day}::date`);
 assert.ok(late?.id);
 await reverse(late,randomUUID(),new Date(),randomBytes(32).toString("hex"));
 const next=ok(await post("/v1/cash/reconcile-day",{...b,requestId:randomUUID(),reason:"Fixture confirmed external reversal"},admin));
 assert.equal(next.version,"2");assert.equal(next.status,"RECONCILED");assert.equal(next.current.payments.unappliedConfirmedMinor,"0");assert.equal(next.current.payments.reversedConfirmedMinor,"11");
 assert.deepEqual(ok(await http("/v1/cash/finalized-day?day="+day,{token:admin})),finalizedDay);
 assert.deepEqual(ok(await http("/v1/cash/day-revisions?day="+day,{token:admin})),[first,next]);
 assert.deepEqual(ok(await http("/v1/cash/day-revisions?day="+day+"&after=1",{token:admin})),[next]);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.daily_reconciliation SET snapshot='{}' WHERE id=${b.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("partial mixed refunds preserve original tender caps, exact inventory cost and cash",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const [original]=await owner.$queryRaw(Prisma.sql`SELECT confirmation_id AS id FROM retail.sale_payment WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND sale_id=${operatingSale}::uuid`);
 const [lot]=await owner.$queryRaw(Prisma.sql`SELECT a.lot_id FROM retail.sale_line l JOIN retail.lot_allocation a ON a.tenant_id=l.tenant_id AND a.store_id=l.store_id AND a.request_id=l.stock_request_id WHERE l.sale_id=${operatingSale}::uuid`);
 const body=cmd("refund-mixed",{saleId:operatingSale,productId:supplyProduct,lotId:lot.lot_id,shiftId:sh,quantity:"25",cashRefundMinor:"50",resellable:true,reason:"Fixture partial tender refund"});
 const makeProof=(requestId,amount)=>({id:randomUUID(),requestId,amount,ref:randomUUID(),digest:randomBytes(32).toString("hex"),at:new Date()});
 const attest=(p,db=verifier)=>db.$queryRaw(Prisma.sql`SELECT retail.record_partial_refund(${ids.tenant}::uuid,${ids.store}::uuid,${p.id}::uuid,${original.id}::uuid,${p.requestId}::uuid,${BigInt(p.amount)}::bigint,${p.ref},${p.digest},${p.at}::timestamptz) AS id`);
 error(await reconcile(body,cashier),403,"FORBIDDEN");
 error(await reconcile(body),409,"ELECTRONIC_REFUND_REQUIRED");
 const first=makeProof(body.requestId,"100");
 await assert.rejects(attest(first,runtime),/permission denied/);
 const [usedRef]=await owner.$queryRaw(Prisma.sql`SELECT provider_reference AS ref FROM retail.payment_reversal WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid LIMIT 1`);
 await assert.rejects(attest({...first,ref:usedRef.ref}),e=>e.code==="P2010"&&e.meta?.code==="23505");
 await attest(first);await attest(first);
 await assert.rejects(attest({...first,amount:"101"}),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(attest(makeProof(randomUUID(),"301")),/REFUND_EXCEEDS_TENDER/);
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const payments=async()=>ok(await http("/v1/payments/daily?day="+day,{token:admin}));
 assert.equal((await payments()).pendingPartialRefundMinor,"100");
 error(await reconcile({...body,cashRefundMinor:"49"}),409,"ELECTRONIC_REFUND_REQUIRED");
 const before=await report();const outcomes=await Promise.all(Array.from({length:4},()=>reconcile(body)));
 outcomes.forEach(ok);const r=outcomes[0].body;
 assert.ok(outcomes.every(x=>JSON.stringify(x.body)===JSON.stringify(r)));
 assert.equal(r.refundMinor,"150");assert.equal(r.cashRefundMinor,"50");assert.equal(r.electronicRefundMinor,"100");
 assert.equal((await payments()).pendingPartialRefundMinor,"0");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)+25n);
 error(await reconcile({...body,requestId:randomUUID(),quantity:"76"}),409,"REFUND_EXCEEDS_SALE");
 const b2={...body,requestId:randomUUID(),quantity:"75",cashRefundMinor:"150"};
 const p2=makeProof(b2.requestId,"300");await attest(p2);const r2=ok(await reconcile(b2));
 assert.equal(r2.refundMinor,"450");assert.equal(r2.electronicRefundMinor,"300");assert.equal(r2.remaining,"0");
 const [history]=await owner.$queryRaw(Prisma.sql`SELECT sum(r.cost_minor)::text AS cost,(SELECT (-v.cost_delta)::text FROM retail.sale_line l JOIN retail.stock_valuation v ON v.tenant_id=l.tenant_id AND v.store_id=l.store_id AND v.request_id=l.stock_request_id WHERE l.sale_id=${operatingSale}::uuid) AS original FROM retail.sale_refund r WHERE r.sale_id=${operatingSale}::uuid`);
 assert.equal(history.cost,history.original);
 assert.equal((await payments()).partialRefundMinor,"400");
 error(await cancel(cancelBody(operatingSale,sh)),409,"SALE_ALREADY_PARTIALLY_REFUNDED");
 const closed=ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"9800"},cashier));
 assert.equal(closed.expected_minor,"9800");assert.equal(closed.difference_minor,"0");
});
test("margin ranking is numeric and excludes unknown cost",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const r=ok(await http("/v1/analytics?from="+day+"&to="+day,{token:admin}));
 assert.equal(r.products.find(x=>x.id===ids.product).marginRank,null);
 const known=r.products.filter(x=>x.grossMarginMinor!==null);
 assert.ok(known.length>=2);
 for(const p of known)assert.equal(BigInt(p.marginRank),1n+BigInt(known.filter(x=>BigInt(x.grossMarginMinor)>BigInt(p.grossMarginMinor)).length));
});
test("automatic alert worker persists transitions without a refresh request",async()=>{
 const [each]=await owner.$queryRaw(Prisma.sql`SELECT id FROM retail.product WHERE tenant_id=${ids.tenant}::uuid AND sku='FIXTURE-EACH'`);
 const before=await alertHistory();
 const lot=(await report(each.id)).lots[0];
 const current=await report(each.id);
 ok(await reconcile(cmd("count",{productId:each.id,lotId:lot.id,expectedVersion:current.stockVersion,countedQuantity:(BigInt(lot.remaining)+1n).toString(),addedCostMinor:"1",reason:"Fixture automatic alert"})));
 await owner.$executeRaw(Prisma.sql`UPDATE retail.inventory_alert_scan SET scanned_at=clock_timestamp()-interval '2 minutes' WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid`);
 const deadline=Date.now()+26000;
 let event;
 while(Date.now()<deadline){
  const rows=await alertHistory();
  event=rows.find(x=>x.productId===each.id&&x.type==="EXCESS"&&x.transition==="OPENED"&&!before.some(old=>old.id===x.id));
  if(event)break;
  await new Promise(resolve=>setTimeout(resolve,250));
 }
 assert.ok(event,"automatic alert scan did not persist transition");
});
test("replenishment policies are scoped versioned and idempotent",async()=>{
 const policy=(b,token=admin)=>post("/v1/analytics/replenishment/policy",b,token);
 const q={requestId:randomUUID(),productId:supplyProduct,expectedVersion:"0",leadDays:2,safetyDays:1,shelfDays:null};
 error(await policy(q,cashier),403,"FORBIDDEN");
 error(await policy({...q,productId:ids.other_product}),400,"SUPPLY_PRODUCT_UNAVAILABLE");
 error(await policy({...q,leadDays:366}),400,"INVALID_INPUT");
 const first=ok(await policy(q));assert.equal(first.version,"1");assert.deepEqual(ok(await policy(q)),first);
 error(await policy({...q,leadDays:3}),409,"IDEMPOTENCY_CONFLICT");
 const a={...q,requestId:randomUUID(),expectedVersion:"1",leadDays:3},b={...a,requestId:randomUUID(),leadDays:4};
 const results=await Promise.all([policy(a),policy(b)]);
 assert.equal(results.filter(r=>r.status===200).length,1);
 error(results.find(r=>r.status!==200),409,"STALE_REPLENISHMENT_POLICY");
 const second=results.find(r=>r.status===200).body;assert.equal(second.version,"2");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.replenishment_policy`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.replenishment_policy SET lead_days=0 WHERE product_id=${supplyProduct}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("persistent replenishment accounts for net demand, pending orders, units and shelf limits",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/analytics/replenishment?from="+day+"&to="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const snapshot=async()=>ok(await http(path,{token:admin}));
 const prior=await snapshot();assert.equal(prior.windowDays,"1");assert.equal(prior.includesPartialDay,true);
 const fruit=prior.items.find(x=>x.id===supplyProduct),each=prior.items.find(x=>x.unit==="EACH");
 assert.equal(fruit.unit,"GRAM");assert.equal(each.policyVersion,null);assert.equal(each.suggestedOrderQuantity,null);assert.equal(each.status,"POLICY_REQUIRED");
 assert.ok(!prior.items.some(x=>x.id===ids.other_product||x.id===ids.product));
 assert.equal(BigInt(fruit.netDemand),BigInt(fruit.soldQuantity)-BigInt(fruit.returnedQuantity));
 const stats=await report();assert.equal(fruit.availableQuantity,stats.sellable);
 const calc=x=>{const demand=BigInt(x.netDemand),stock=BigInt(x.availableQuantity),incoming=BigInt(x.incomingQuantity),min=BigInt(x.minimum),max=BigInt(x.maximum);
 const raw=demand*BigInt(x.leadDays+x.safetyDays)>min?demand*BigInt(x.leadDays+x.safetyDays):min;
 const target=raw<max?raw:max;const cap=x.shelfDays===null?target:(demand*BigInt(x.shelfDays)<target?demand*BigInt(x.shelfDays):target);
 return {target:target.toString(),suggestion:(cap>stock+incoming?cap-stock-incoming:0n).toString()};};
 let expected=calc(fruit);assert.equal(fruit.targetQuantity,expected.target);assert.equal(fruit.suggestedOrderQuantity,expected.suggestion);
 ok(await post("/v1/analytics/replenishment/policy",{requestId:randomUUID(),productId:supplyProduct,expectedVersion:"2",leadDays:30,safetyDays:10,shelfDays:1},admin));
 const bounded=(await snapshot()).items.find(x=>x.id===supplyProduct);expected=calc(bounded);assert.equal(bounded.suggestedOrderQuantity,expected.suggestion);assert.equal(bounded.cappedByMaxStock,true);assert.equal(bounded.cappedByShelfLife,BigInt(bounded.netDemand)<BigInt(bounded.targetQuantity));
 ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"10000",unitCostMinor:"1001"}]})));
 const final=(await snapshot()).items.find(x=>x.id===supplyProduct);assert.equal(BigInt(final.incomingQuantity),BigInt(bounded.incomingQuantity)+10000n);assert.equal(final.suggestedOrderQuantity,"0");
 assert.equal((await report()).quantity,stats.quantity);
 const first=ok(await http(path+"&limit=1",{token:admin})).items;assert.equal(first.length,1);
 const rest=ok(await http(path+"&after="+first[0].id,{token:admin})).items;assert.deepEqual([...first,...rest].map(x=>x.id),prior.items.map(x=>x.id));
 const empty=ok(await http("/v1/analytics/replenishment?from=2000-01-01&to=2000-01-01",{token:admin})).items.find(x=>x.id===supplyProduct);assert.equal(empty.status,"NO_NET_DEMAND");assert.equal(empty.daysOfStock,null);
});
async function fetchPDF(kind,id,token=admin){
 return fetch(url+"/v1/reports/closure?kind="+kind+"&id="+id,{headers:{authorization:"Bearer "+token}});
}
async function pdfFacts(response){
 assert.equal(response.status,200);assert.equal(response.headers.get("content-type"),"application/pdf");
 assert.equal(response.headers.get("cache-control"),"no-store");
 const bytes=Buffer.from(await response.arrayBuffer());
 assert.equal(response.headers.get("x-report-sha256"),createHash("sha256").update(bytes).digest("hex"));
 assert.equal(bytes.subarray(0,5).toString(),"%PDF-");
 const doc=await PDFDocument.load(bytes);let content="";
 for(const page of doc.getPages()){
  const arr=page.node.Contents();assert.ok(arr instanceof PDFArray);
  for(let i=0;i<arr.size();i++){
   const stream=arr.lookup(i);assert.ok(stream instanceof PDFRawStream);
   const decoded=Buffer.from(decodePDFRawStream(stream).decode()).toString("latin1");
   for(const match of decoded.matchAll(/<([0-9A-Fa-f]+)> Tj/g))content+=Buffer.from(match[1],"hex").toString("latin1")+"\n";
  }
 }
 return {bytes,content,pages:doc.getPageCount()};
}
test("private shift PDF preserves original cash, cost gaps and closure identity",async()=>{
 const r=await fetchPDF("SHIFT",shift,cashier);assert.equal(r.status,403);
 const missing=await fetchPDF("SHIFT",randomUUID());assert.equal(missing.status,400);assert.equal((await missing.json()).code,"REPORT_UNAVAILABLE");
 const pdf=await pdfFacts(await fetchPDF("SHIFT",shift));
 assert.match(pdf.content,/fixture-cashier/);assert.ok(pdf.content.includes(shift));assert.ok(pdf.content.includes("Efectivo esperado: COP 161,66"));
 assert.ok(pdf.content.includes("Diferencia: -COP 1,66"));
 const [snap]=await owner.$queryRaw(Prisma.sql`SELECT snapshot FROM retail.closure_report WHERE closure_id=${shift}::uuid AND kind='SHIFT'`);
 assert.equal(snap.snapshot.cash.expectedMinor,"16166");assert.equal(snap.snapshot.sales.unknownCostLines,"1");
 assert.ok(pdf.content.includes("Productos sin valoración: 1"));
 assert.deepEqual((await pdfFacts(await fetchPDF("SHIFT",shift))).bytes,pdf.bytes);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.closure_report`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.closure_report SET snapshot='{}' WHERE closure_id=${shift}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("daily PDF uses immutable original close and captured inventory, not later revisions",async()=>{
 const [row]=await owner.$queryRaw(Prisma.sql`SELECT snapshot FROM retail.closure_report WHERE closure_id=${finalizedDay.id}::uuid AND kind='DAY'`);
 assert.deepEqual(row.snapshot.daily,finalizedDay);
 const first=await pdfFacts(await fetchPDF("DAY",finalizedDay.id));
 assert.ok(first.pages>=2);assert.ok(first.content.includes("Informe consolidado diario"));assert.ok(first.content.includes("Efectivo esperado: COP 12,34"));assert.ok(first.content.includes("Confirmaciones pendientes: COP 0,00"));
 assert.ok(first.content.includes("Valor conocido:"));assert.ok(first.content.includes("Stock bajo:"));
 const current=await report();assert.notEqual(row.snapshot.inventory.knownValueMinor,current.valueMinor);
 assert.deepEqual((await pdfFacts(await fetchPDF("DAY",finalizedDay.id))).bytes,first.bytes);
 const [event]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.outbox WHERE aggregate_id=${finalizedDay.id}::uuid AND event_type='cash.day.report.captured.v1'`);
 assert.equal(event.n,1n);
});
test("durable document queue claims once, retries definite non-send, quarantines uncertainty",async()=>{
 const claim=(lease,db=delivery,tenant=ids.tenant,store=ids.store)=>db.$queryRaw(Prisma.sql`SELECT retail.claim_document_delivery(${tenant}::uuid,${store}::uuid,${lease}::uuid) AS job`).then(r=>r[0].job);
 const finish=(job,lease,outcome,digest=null,ref=null)=>delivery.$queryRaw(Prisma.sql`SELECT retail.finish_document_delivery(${ids.tenant}::uuid,${ids.store}::uuid,${job}::uuid,${lease}::uuid,${outcome},${digest},${ref}) AS state`).then(r=>r[0].state);
 await assert.rejects(claim(randomUUID(),runtime),/permission denied/);
 await assert.rejects(claim(randomUUID(),delivery,ids.other_tenant,ids.other_store),/DELIVERY_SCOPE_DENIED/);
 await assert.rejects(delivery.$queryRaw(Prisma.sql`SELECT * FROM retail.closure_report`),/permission denied/);
 const jobs=await Promise.all([claim(randomUUID()),claim(randomUUID())]);assert.equal(jobs.filter(Boolean).length,1);
 const job=jobs.find(Boolean);assert.equal(job.snapshot.id,finalizedDay.id);assert.equal(job.target,"synthetic-test-recipient");assert.equal(job.attempt,1);
 await assert.rejects(finish(job.id,randomUUID(),"NOT_SENT"),/DELIVERY_LEASE_INVALID/);
 assert.equal(await finish(job.id,job.leaseId,"NOT_SENT"),"RETRY");
 assert.equal(await claim(randomUUID()),null);
 await owner.$executeRaw(Prisma.sql`UPDATE retail.document_delivery_job SET next_at=clock_timestamp()-interval '1 second' WHERE id=${job.id}::uuid`);
 const second=await claim(randomUUID());assert.equal(second.attempt,2);assert.equal(second.id,job.id);
 await owner.$executeRaw(Prisma.sql`UPDATE retail.document_delivery_job SET lease_until=clock_timestamp()-interval '1 second' WHERE id=${job.id}::uuid`);
 assert.equal(await claim(randomUUID()),null);assert.equal(await claim(randomUUID()),null);
 await assert.rejects(finish(job.id,second.leaseId,"NOT_SENT"),/INVALID_DELIVERY_OUTCOME/);
 const pdf=await pdfFacts(await fetchPDF("DAY",finalizedDay.id));
 assert.equal(await finish(job.id,second.leaseId,"DELIVERED",createHash("sha256").update(pdf.bytes).digest("hex"),"synthetic-confirmation"),"DELIVERED");
 const states=await owner.$queryRaw(Prisma.sql`SELECT state FROM retail.document_delivery_event WHERE job_id=${job.id}::uuid ORDER BY id`);
 assert.deepEqual(states.map(x=>x.state),["PENDING","CLAIMED","RETRY","CLAIMED","UNCERTAIN","DELIVERED"]);
 assert.equal(await claim(randomUUID()),null);
});
test("document dispatcher renders identical PDF, checks current target and persists outcomes",async()=>{
 const makeJob=async()=>{
  const id=randomUUID();
  await owner.$executeRaw(Prisma.sql`INSERT INTO retail.closure_report(tenant_id,store_id,kind,closure_id,captured_at,snapshot) SELECT tenant_id,store_id,kind,${id}::uuid,captured_at,jsonb_set(snapshot,'{id}',to_jsonb(${id}::text)) FROM retail.closure_report WHERE closure_id=${finalizedDay.id}::uuid AND kind='DAY'`);
  return id;
 };
 const scope={tenantId:ids.tenant,storeId:ids.store};
 const jobState=async(id)=>(await owner.$queryRaw(Prisma.sql`SELECT id,status,attempts,document_sha256 FROM retail.document_delivery_job WHERE closure_id=${id}::uuid`))[0];
 const first=await makeJob();const pdf=await pdfFacts(await fetchPDF("DAY",first));
 const calls=[];
 const worker=new DocumentDispatcher(delivery,scope,async q=>{
   calls.push(q.jobId);assert.equal(q.target,"synthetic-test-recipient");
   assert.deepEqual(Buffer.from(q.pdf),pdf.bytes);
   assert.equal(q.sha256,createHash("sha256").update(pdf.bytes).digest("hex"));
   return {outcome:"DELIVERED",reference:"fixture-worker-receipt"};
 });
 assert.equal(await worker.runOne(),"DELIVERED");
 assert.equal(calls.length,1);assert.equal((await jobState(first)).status,"DELIVERED");
 assert.equal(await worker.runOne(),"IDLE");
 const second=await makeJob();
 const noSend=new DocumentDispatcher(delivery,scope,async()=>({outcome:"NOT_SENT"}));
 assert.equal(await noSend.runOne(),"RETRY");assert.equal(await noSend.runOne(),"IDLE");
 const third=await makeJob();
 let resolveTransport;
 const slow=new DocumentDispatcher(delivery,scope,()=>new Promise(resolve=>{resolveTransport=resolve;}),20);
 assert.equal(await slow.runOne(),"UNCERTAIN");assert.equal(await slow.runOne(),"BUSY");
 resolveTransport({outcome:"DELIVERED",reference:"late-fixture"});
 await new Promise(resolve=>setImmediate(resolve));
 assert.equal((await jobState(third)).status,"UNCERTAIN");
 assert.equal(await slow.runOne(),"IDLE");
 const fourth=await makeJob();
 const lease=randomUUID();
 const [claim]=await delivery.$queryRaw(Prisma.sql`SELECT retail.claim_document_delivery(${ids.tenant}::uuid,${ids.store}::uuid,${lease}::uuid) AS job`);
 assert.equal(claim.job.snapshot.id,fourth);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT retail.authorize_document_dispatch(${ids.tenant}::uuid,${ids.store}::uuid,${claim.job.id}::uuid,${lease}::uuid)`),/permission denied/);
 const target={requestId:randomUUID(),expectedVersion:"1",target:"synthetic-test-recipient",enabled:false};
 ok(await post("/v1/reports/delivery-target",target,admin));
 const [gate]=await delivery.$queryRaw(Prisma.sql`SELECT retail.authorize_document_dispatch(${ids.tenant}::uuid,${ids.store}::uuid,${claim.job.id}::uuid,${lease}::uuid) AS allowed`);
 assert.equal(gate.allowed,false);assert.equal((await jobState(fourth)).status,"CANCELLED");
 assert.equal((await jobState(second)).status,"RETRY");
});
test("readiness reaches PostgreSQL and request correlation is server-generated",async()=>{
 const a=await http("/v1/ready"),b=await http("/v1/ready");
 assert.deepEqual(ok(a),{status:"ready"});assert.deepEqual(ok(b),{status:"ready"});
 const uuid=/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
 assert.match(a.headers.get("x-request-id"),uuid);assert.match(b.headers.get("x-request-id"),uuid);
 assert.notEqual(a.headers.get("x-request-id"),b.headers.get("x-request-id"));
 const raw=await fetch(url+"/v1/ready",{headers:{"x-request-id":"untrusted-client-marker"}});
 assert.match(raw.headers.get("x-request-id"),uuid);
 assert.equal(raw.headers.get("cache-control"),"no-store");
});
test("trusted terminal enrollment is scoped, role-gated and does not disclose secrets",async()=>{
 terminalDir=mkdtempSync(join(tmpdir(),"minimarket-terminal-credential-"));terminalFile=join(terminalDir,"credential.json");
 const metadata=createTerminalEnrollment(terminalFile,ids.register);
 terminalEnrollment=metadata.enrollmentId;terminalSecret=terminalProofHeader(terminalFile,metadata)["x-terminal-proof"];
 const enroll={...metadata,reason:"Fixture administrator verified device fingerprint"};
 error(await post("/v1/offline/terminal/enroll",enroll,cashier),403,"FORBIDDEN");
 error(await post("/v1/offline/terminal/enroll",{...enroll,terminalId:randomUUID()},admin),403,"FORBIDDEN");
 const r=ok(await post("/v1/offline/terminal/enroll",enroll,admin));
 assert.deepEqual(r,{enrollmentId:terminalEnrollment,terminalId:ids.register,status:"ACTIVE"});
 assert.deepEqual(ok(await post("/v1/offline/terminal/enroll",enroll,admin)),r);
 error(await post("/v1/offline/terminal/enroll",{...enroll,reason:"changed"},admin),409,"IDEMPOTENCY_CONFLICT");
 error(await post("/v1/offline/terminal/enroll",{...enroll,enrollmentId:randomUUID(),credentialHash:terminalCredentialHash(randomBytes(32).toString("base64url"))},admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 assert.deepEqual(ok(await post("/v1/offline/terminal/status",{terminalId:ids.register},admin)),{terminalId:ids.register,activeEnrollmentId:terminalEnrollment});
 error(await post("/v1/offline/terminal/status",{terminalId:ids.register},cashier),403,"FORBIDDEN");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_terminal_credential`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_terminal_credential WHERE id=${terminalEnrollment}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("offline HTTPS transport validates TLS, fixed origin, credential scope and refuses redirects",async()=>{
 tlsDir=mkdtempSync(join(tmpdir(),"minimarket-offline-tls-"));
 const key=join(tlsDir,"key.pem"),cert=join(tlsDir,"cert.pem");
 execFileSync("openssl",["req","-x509","-newkey","rsa:2048","-nodes","-days","1","-subj","/CN=minimarket-offline-lab","-addext","subjectAltName=IP:127.0.0.1","-keyout",key,"-out",cert],{stdio:"ignore"});
 tlsCA=readFileSync(cert);
 // Laboratory-only TLS termination; forward only the two authorized paths to the real isolated API.
 tlsServer=createHttpsServer({key:readFileSync(key),cert:tlsCA,minVersion:"TLSv1.2"},async(req,res)=>{
  try{
   tlsCalls++;
   if(tlsRedirectNext){tlsRedirectNext=false;res.writeHead(307,{location:"https://127.0.0.1:1/forbidden"});res.end();return;}
   if(req.method!=="POST"||!["/v1/offline/reconcile","/v1/offline/budget/reconcile"].includes(req.url)){res.writeHead(404).end();return;}
   const chunks=[];let length=0;
   for await(const chunk of req){length+=chunk.length;if(length>262144){res.destroy();return;}chunks.push(chunk);}
   const forward=await fetch(url+req.url,{method:"POST",headers:{authorization:req.headers.authorization,"x-terminal-proof":req.headers["x-terminal-proof"],traceparent:req.headers.traceparent,"content-type":"application/json"},body:Buffer.concat(chunks)});
   const data=Buffer.from(await forward.arrayBuffer());
   if(tlsDropNext){tlsDropNext=false;res.destroy();return;}
   res.writeHead(forward.status,{"content-type":"application/json"});res.end(data);
  }catch{res.destroy();}
 });
 await new Promise(resolve=>tlsServer.listen(0,"127.0.0.1",resolve));tlsOrigin="https://127.0.0.1:"+tlsServer.address().port;
 const options={origin:tlsOrigin,terminalId:ids.register,enrollmentId:terminalEnrollment,credentialPath:terminalFile,getAccessToken:()=>cashier,ca:tlsCA};
 const transport=createOfflineHttpsTransport(options),payload={terminalId:ids.register,canonicalPayload:"{}",payloadHash:"0".repeat(64),totalMinor:"0",receivedMinor:"0",changeMinor:"0"};
 const signal=()=>({signal:AbortSignal.timeout(3000)}),start=tlsCalls;
 for(const origin of ["http://127.0.0.1","https://user:pass@example.invalid","https://example.invalid/path","https://example.invalid/?x=1"])
  assert.throws(()=>createOfflineHttpsTransport({...options,origin}),/OFFLINE_ORIGIN_INVALID/);
 await assert.rejects(transport({...payload,terminalId:randomUUID()},signal()),/OFFLINE_TRANSPORT_SCOPE_INVALID/);
 await assert.rejects(createOfflineHttpsTransport({...options,getAccessToken:()=>"invalid"})(payload,signal()),/OFFLINE_SESSION_UNAVAILABLE/);
 await assert.rejects(createOfflineHttpsTransport({...options,enrollmentId:randomUUID()})(payload,signal()),/TERMINAL_SCOPE_INVALID/);
 await assert.rejects(createOfflineHttpsTransport({...options,ca:undefined})(payload,signal()),/OFFLINE_TRANSPORT_REQUEST_FAILED/);
 assert.equal(tlsCalls,start);
 tlsRedirectNext=true;await assert.rejects(transport(payload,signal()),/OFFLINE_TRANSPORT_HTTP_REJECTED/);assert.equal(tlsCalls,start+1);
 await assert.rejects(transport(payload,signal()),/OFFLINE_TRANSPORT_HTTP_REJECTED/);assert.equal(tlsCalls,start+2);
});
test("actual HTTPS terminal trace correlates with API child span, sanitized collector and invalid parent rejection",async()=>{
 const traces=[],apiLogs=[],old=process.env.API_ACCESS_LOG,prior=console.log;
 process.env.API_ACCESS_LOG="1";
 console.log=(value,...rest)=>{try{const e=JSON.parse(value);if(e.event==="http_request")apiLogs.push(e);}catch{}prior(value,...rest);};
 try{
  const transport=createOfflineHttpsTransport({origin:tlsOrigin,terminalId:ids.register,enrollmentId:terminalEnrollment,credentialPath:terminalFile,getAccessToken:()=>cashier,ca:tlsCA,observeTrace:e=>traces.push(e)});
  await assert.rejects(transport({terminalId:ids.register,canonicalPayload:"{}",payloadHash:"0".repeat(64),totalMinor:"0",receivedMinor:"0",changeMinor:"0"},{signal:AbortSignal.timeout(3000)}),/OFFLINE_TRANSPORT_HTTP_REJECTED/);
  assert.equal(traces.length,1);
  const client=traces[0],server=apiLogs.find(e=>e.traceId===client.traceId);
  assert.ok(server);assert.equal(server.parentSpanId,client.spanId);assert.notEqual(server.spanId,client.spanId);assert.equal(client.outcome,"OFFLINE_TRANSPORT_HTTP_REJECTED");
  const response=await fetch(url+"/v1/health",{headers:{traceparent:"not-valid-secret"}});await response.json();
  const invalid=apiLogs.find(e=>e.requestId===response.headers.get("x-request-id"));assert.ok(invalid);assert.equal(invalid.parentSpanId,null);assert.doesNotMatch(JSON.stringify(apiLogs),/not-valid-secret/);
  const source=join(tlsDir,"traces.jsonl"),db=join(tlsDir,"trace-collector.sqlite");
  writeFileSync(source,[client,server].map(e=>JSON.stringify(e)).join("\n")+"\n",{mode:0o600});
  const result=JSON.parse(execFileSync("python3",["services/observability-collector/collector.py","--source-id","trace-lab","--source",source,"--db",db]));
  assert.equal(result.accepted,2);
  const count=execFileSync("python3",["-c","import sqlite3,sys;c=sqlite3.connect(sys.argv[1]);print(c.execute(\"SELECT count(*) FROM events WHERE json_extract(payload,'$.traceId')=?\",(sys.argv[2],)).fetchone()[0])",db,client.traceId],{encoding:"utf8"}).trim();
  assert.equal(count,"2");
 }finally{console.log=prior;if(old===undefined)delete process.env.API_ACCESS_LOG;else process.env.API_ACCESS_LOG=old;}
});
const terminalTransport=()=>createOfflineHttpsTransport({origin:tlsOrigin,terminalId:ids.register,enrollmentId:terminalEnrollment,credentialPath:terminalFile,getAccessToken:()=>cashier,ca:tlsCA});
test("authoritative preallocated offline checkout reconciles a real SQLite intent to PostgreSQL once",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const requestId=randomUUID(),body={requestId,shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:[{product_id:supplyProduct,quantity:"10",price_version:"3"}]};
 const reserve=b=>post("/v1/offline/reserve",b,cashier);
 error(await reserve({...body,terminalId:randomUUID()}),403,"FORBIDDEN");
 error(await http("/v1/offline/reserve",{method:"POST",body,token:cashier}),403,"FORBIDDEN");
 error(await post("/v1/offline/reserve",body,cashier,randomBytes(32).toString("base64url")),403,"FORBIDDEN");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT retail.api_offline_reserve(${tokenHash(cashier)},${requestId}::uuid,${sh}::uuid,${ids.register}::uuid,${JSON.stringify(body.lines)}::jsonb,300)`),/permission denied/);
 const before=await report(),lease=ok(await reserve(body));
 assert.equal(lease.totalMinor,"60");assert.deepEqual(ok(await reserve(body)),lease);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-10n);
 error(await cart(cmd("release",{shiftId:sh,cartId:requestId})),409,"OFFLINE_LEASE_REQUIRED");
 error(await post("/v1/cash/checkout",{shiftId:sh,requestId,receivedMinor:"100",lines:body.lines},cashier),409,"OFFLINE_LEASE_REQUIRED");
 error(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10000"},cashier),409,"SHIFT_HAS_HELD_CARTS");
 const dir=mkdtempSync(join(tmpdir(),"minimarket-server-offline-")),identity={tenantId:lease.tenantId,storeId:lease.storeId,terminalId:lease.terminalId};
 const queue=OfflineTerminalQueue.open(join(dir,"terminal.sqlite"),{...identity,nowMs:BigInt(lease.issuedAtMs)});
 try{
  for(const a of lease.allocations){
   queue.upsertCatalogPrice({productId:a.productId,priceVersion:BigInt(a.priceVersion),baseUnit:a.baseUnit,priceMinor:BigInt(a.priceMinor),effectiveAtMs:BigInt(lease.issuedAtMs),nowMs:BigInt(lease.issuedAtMs)});
   queue.grantStockAllocation({allocationId:a.allocationId,productId:a.productId,allocatedQty:BigInt(a.quantity),expiresAtMs:BigInt(lease.expiresAtMs),nowMs:BigInt(lease.issuedAtMs)});
  }
  const intent=queue.enqueueCashCheckout({storeId:lease.storeId,shiftId:sh,cashierId:lease.cashierId,requestId,receivedMinor:100n,lines:[{productId:supplyProduct,quantity:10n,priceVersion:3n}],nowMs:BigInt(lease.issuedAtMs)});
  const request={canonicalPayload:intent.canonicalPayload,payloadHash:intent.payloadHash,totalMinor:"60",receivedMinor:"100",changeMinor:"40"};
  error(await post("/v1/offline/reconcile",{...request,payloadHash:"0".repeat(64)},cashier),400,"INVALID_OFFLINE_INTENT");
  error(await post("/v1/offline/reconcile",request,admin),403,"FORBIDDEN");
  error(await http("/v1/offline/reconcile",{method:"POST",body:request,token:cashier}),403,"FORBIDDEN");
  const calls=tlsCalls;tlsDropNext=true;
  let retryClock=BigInt(Date.now());
  const sync=new OfflineSyncCoordinator({queue,transport:terminalTransport(),nowMs:()=>retryClock});
  const policy={shiftId:sh,baseDelayMs:6000,maxDelayMs:12000};
  assert.equal((await sync.syncDue(policy)).outcome,"UNCERTAIN");
  assert.equal(tlsDropNext,false);
  const [committed]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE request_id=${requestId}::uuid`);
  assert.equal(committed.n,1n);
  assert.equal(await sync.syncDue(policy),null);
  retryClock+=6000n;
  const abort=new AbortController(),watch=setInterval(()=>{if(queue.getIntent(requestId).status==="acknowledged")abort.abort();},100);
  try{
   const result=await runOfflineRetryLoop({coordinator:sync,signal:AbortSignal.any([abort.signal,AbortSignal.timeout(10000)]),...policy,pollMs:100});
   assert.deepEqual(result,{attempted:1,acknowledged:1,uncertain:0,conflict:0});
  }finally{clearInterval(watch);}
  const ack={saleId:queue.getIntent(requestId).serverSaleId};assert.ok(ack.saleId);assert.equal(tlsCalls-calls,2);
  const receipts=await Promise.all(Array.from({length:3},()=>post("/v1/offline/reconcile",request,cashier)));
  receipts.forEach(x=>assert.equal(ok(x).saleId,ack.saleId));
  assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-10n);
  const [n]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE request_id=${requestId}::uuid`);assert.equal(n.n,1n);
  const closed=ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10060"},cashier));assert.equal(closed.difference_minor,"0");
 }finally{queue.close();rmSync(dir,{recursive:true,force:true});}
});
test("expired exact quotes preserve evidence, permit verified late sale, and require explicit no-sale review",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const req=randomUUID(),lateId=randomUUID(),before=await report(),b={requestId:req,shiftId:sh,terminalId:ids.register,ttlSeconds:30,lines:[{product_id:supplyProduct,quantity:"10",price_version:"3"}]};
 // Historical unbound lease constructed only by the fixture owner using the prior function.
 const [legacy]=await owner.$queryRaw(Prisma.sql`SELECT retail.api_offline_reserve(${tokenHash(cashier)},${req}::uuid,${sh}::uuid,${ids.register}::uuid,${JSON.stringify(b.lines)}::jsonb,30) AS quote`);
 const lease=legacy.quote;
 error(await post("/v1/offline/reserve",b,cashier),403,"FORBIDDEN");
 const late=ok(await post("/v1/offline/reserve",{...b,requestId:lateId},cashier));
 const cancel={requestId:req,reason:"Fixture physical count and offline journal show no completed sale",verifiedNoPhysicalSale:true};
 error(await post("/v1/offline/abandon",cancel,cashier),403,"FORBIDDEN");
 error(await post("/v1/offline/abandon",cancel,admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 await new Promise(resolve=>setTimeout(resolve,Math.max(0,Number(late.expiresAtMs)-Date.now())+2600));
 const [row]=await owner.$queryRaw(Prisma.sql`SELECT status FROM retail.suspended_cart WHERE id=${req}::uuid`);
 assert.equal(row.status,"HELD");assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-20n);
 error(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10000"},cashier),409,"SHIFT_HAS_HELD_CARTS");
 const make=(q)=>{const canonicalPayload=JSON.stringify({tenantId:ids.tenant,storeId:ids.store,terminalId:ids.register,shiftId:sh,cashierId:q.cashierId,requestId:q.requestId,tenderMethod:"CASH",receivedMinor:"100",lines:[{productId:supplyProduct,quantity:"10",priceVersion:"3"}]});return {canonicalPayload,payloadHash:createHash("sha256").update(canonicalPayload).digest("hex"),totalMinor:"60",receivedMinor:"100",changeMinor:"40"};};
 const legacyBody=make(lease),lateBody=make(late);
 const pending=ok(await http("/v1/offline/reconcile",{method:"POST",body:legacyBody,token:cashier}));assert.equal(pending.reason,"QUOTE_EXPIRED");assert.equal(pending.outcome,"PENDING_REVIEW");
 const latePending=ok(await post("/v1/offline/reconcile",lateBody,cashier));assert.equal(latePending.reason,"QUOTE_EXPIRED");
 assert.equal(ok(await post("/v1/offline/quote/status",{requestId:lateId},admin)).state,"PENDING_REVIEW");
 error(await post("/v1/offline/abandon",cancel,admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 const cancelReview={requestId:req,action:"NO_PHYSICAL_SALE",reason:cancel.reason,verifiedEvidence:true};
 error(await post("/v1/offline/quote/review",cancelReview,cashier),403,"FORBIDDEN");
 const resolved=ok(await post("/v1/offline/quote/review",cancelReview,admin));assert.equal(resolved.status,"NO_PHYSICAL_SALE");
 assert.deepEqual(ok(await post("/v1/offline/quote/review",cancelReview,admin)),resolved);
 const beforeReplay=await report();
 assert.deepEqual(ok(await post("/v1/offline/abandon",cancel,admin)),{requestId:req,status:"ABANDONED"});
 error(await post("/v1/offline/abandon",{...cancel,reason:"Mismatched evidence"},admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 error(await post("/v1/offline/abandon",cancel,cashier),403,"FORBIDDEN");
 const afterReplay=await report();assert.equal(afterReplay.quantity,beforeReplay.quantity);assert.equal(afterReplay.sellable,beforeReplay.sellable);
 assert.equal(ok(await http("/v1/offline/reconcile",{method:"POST",body:legacyBody,token:cashier})).outcome,"NO_PHYSICAL_SALE");
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-10n);assert.equal((await report()).quantity,before.quantity);
 const approval={requestId:lateId,action:"APPROVE_LATE",reason:"Fixture matches completed receipt and cash",verifiedEvidence:true};
 assert.equal(ok(await post("/v1/offline/quote/review",approval,admin)).status,"APPROVE_LATE");
 const results=await Promise.all([post("/v1/offline/reconcile",lateBody,cashier),post("/v1/offline/reconcile",lateBody,cashier)]);results.forEach(ok);assert.equal(results[0].body.outcome,"ACKNOWLEDGED");assert.deepEqual(results[0].body,results[1].body);
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-10n);
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10060"},cashier)).difference_minor,"0");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_quote_exception`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_quote_review WHERE request_id=${req}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("catalog import is atomic, scoped, priced, tracked and idempotent",async()=>{
 const row=(sku)=>({productId:randomUUID(),categoryId:category,sku,name:"Import "+sku,unit:"EACH",priceMinor:"999",minimum:"2",maximum:"10",codes:[{code:"IMP-"+sku,kind:"ALTERNATE"}]});
 const a=row("IMPORT-A"),b=row("IMPORT-B"),payload=cmd("catalog-import",{rows:[b,a]});
 error(await supply(payload,cashier),403,"FORBIDDEN");
 const bad={...payload,rows:[a,{...b,codes:a.codes}]};
 error(await supply(bad),409,"RESOURCE_CONFLICT");
 const [none]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.product WHERE id IN (${a.productId}::uuid,${b.productId}::uuid)`);
 assert.equal(none.n,0n);
 const imported=ok(await supply(payload));assert.deepEqual(imported.importedIds,[a.productId,b.productId]);
 assert.deepEqual(ok(await supply(payload)),imported);
 error(await supply({...payload,rows:[a]}),409,"IDEMPOTENCY_CONFLICT");
 const facts=await report(a.productId);assert.equal(facts.quantity,"0");assert.equal(facts.valueMinor,"0");assert.equal(facts.valuationKnown,true);
 const [price]=await owner.$queryRaw(Prisma.sql`SELECT price_minor,version FROM retail.product_price WHERE product_id=${a.productId}::uuid`);
 assert.equal(price.price_minor,999n);assert.equal(price.version,1n);
});
test("catalog import advisory preview identifies row errors, tenant conflicts and concurrent commit",async()=>{
 const row=(sku)=>({productId:randomUUID(),categoryId:category,sku,name:"Preview "+sku,unit:"EACH",priceMinor:"999",minimum:"2",maximum:"10",codes:[{code:"PRE-"+sku,kind:"ALTERNATE"}]});
 const a=row("PREVIEW-A"),b=row("PREVIEW-B"),foreign=randomUUID();
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.category VALUES(${ids.other_tenant}::uuid,${foreign}::uuid,'Foreign fixture category')`);
 const preview=(rows,token=admin)=>post("/v1/catalog/import-preview",{rows},token);
 error(await preview([a],cashier),403,"FORBIDDEN");
 error(await preview([{}],cashier),403,"FORBIDDEN");
 assert.deepEqual(ok(await preview([a,b])),{canImport:true,basis:"ADVISORY_SNAPSHOT",rows:[{rowNumber:1,errors:[]},{rowNumber:2,errors:[]}]});
 const invalid=ok(await preview([a,{...a,categoryId:foreign,minimum:"11",maximum:"10"}, {...b,priceMinor:12},{...b,codes:[...b.codes,...b.codes]}]));
 assert.equal(invalid.canImport,false);
 assert.deepEqual(invalid.rows.map(r=>r.errors),[["DUPLICATE_PRODUCT_ID","DUPLICATE_SKU","DUPLICATE_CODE"],["THRESHOLD_ORDER","DUPLICATE_PRODUCT_ID","DUPLICATE_SKU","DUPLICATE_CODE","CATEGORY_UNAVAILABLE"],["INVALID_ROW"],["DUPLICATE_CODE"]]);
 const [none]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.product WHERE tenant_id=${ids.tenant}::uuid AND id IN (${a.productId}::uuid,${b.productId}::uuid)`);assert.equal(none.n,0n);
 // Advisory preview is not permission to commit against an older snapshot. Existing constraints win.
 const x=cmd("catalog-import",{rows:[a]}),y=cmd("catalog-import",{rows:[{...a,productId:randomUUID()}]});
 const rr=await Promise.all([supply(x),supply(y)]);assert.equal(rr.filter(r=>r.status===200).length,1);
 error(rr.find(r=>r.status!==200),409,"RESOURCE_CONFLICT");
 const winner=rr[0].status===200?x:y;const actual=winner.rows[0];
 assert.deepEqual(ok(await preview([actual,b])).rows,[{rowNumber:1,errors:["PRODUCT_ID_EXISTS","SKU_EXISTS","CODE_EXISTS"]},{rowNumber:2,errors:[]}]);
 assert.deepEqual(ok(await supply(winner)),rr.find(r=>r.status===200).body);
 assert.equal((await report(actual.productId)).quantity,"0");
 const [n]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.product WHERE tenant_id=${ids.tenant}::uuid AND sku=${a.sku}`);assert.equal(n.n,1n);
 error(await preview([]),400,"INVALID_INPUT");
 error(await preview(Array.from({length:51},()=>a)),400,"INVALID_INPUT");
});
test("actual CSV and XLSX local decoder feed the same authorized preview and one atomic import",async()=>{
 const dir=mkdtempSync(join(tmpdir(),"minimarket-import-"));const python=process.env.B03_CATALOG_PYTHON??"python3";
 const row=[randomUUID(),category,"FILE-"+randomUUID(),"Synthetic fruit, premium","GRAM","9007199254740993","0","1000",JSON.stringify([{code:"CODE-"+randomUUID(),kind:"ALTERNATE"}])];
 try{
  execFileSync(python,["-c",`import csv,json,sys
from pathlib import Path
from openpyxl import Workbook
p=Path(sys.argv[1]); row=json.loads(sys.argv[2]); columns=["productId","categoryId","sku","name","unit","priceMinor","minimum","maximum","codes"]
with (p/"test.csv").open("w",encoding="utf-8-sig",newline="") as f: csv.writer(f).writerows([columns,row])
wb=Workbook(); ws=wb.active; ws.title="catalog"; ws.append(columns); ws.append(row); wb.save(p/"test.xlsx"); wb.close()`,dir,JSON.stringify(row)]);
  const decode=(name)=>JSON.parse(execFileSync(python,["tools/catalog-import/parse_catalog.py",join(dir,name)],{encoding:"utf8"}));
  const csv=decode("test.csv"),xlsx=decode("test.xlsx");assert.deepEqual(csv,xlsx);
  assert.equal(csv.rows[0].priceMinor,row[5]);
  const a=ok(await post("/v1/catalog/import-preview",csv,admin)),b=ok(await post("/v1/catalog/import-preview",xlsx,admin));assert.deepEqual(a,b);assert.equal(a.canImport,true);
  const body=cmd("catalog-import",csv);const result=ok(await supply(body));assert.deepEqual(result.importedIds,[row[0]]);
  assert.deepEqual(ok(await supply(body)),result);
  const conflict=ok(await post("/v1/catalog/import-preview",xlsx,admin));assert.equal(conflict.canImport,false);assert.deepEqual(conflict.rows[0].errors,["PRODUCT_ID_EXISTS","SKU_EXISTS","CODE_EXISTS"]);
  assert.equal((await report(row[0])).quantity,"0");
 }finally{rmSync(dir,{recursive:true,force:true});}
});
test("purchase cancellation preserves received liability, blocks new receipts and removes incoming forecast",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1001"}]}))).id;
 ok(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"100",batch:"cancel-fixture",expiresOn:null})));
 const before=await report(),original=await purchase(oid),debt=await liability(oid);
 const today=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const forecast=async()=>ok(await http("/v1/analytics/replenishment?from="+today+"&to="+today,{token:admin})).items.find(x=>x.id===supplyProduct);
 const incoming=await forecast();
 const command=cmd("cancel-pending-purchase",{orderId:oid,reason:"Fixture supplier cancellation"});
 error(await supply(command,cashier),403,"FORBIDDEN");
 assert.equal(ok(await supply(command)).status,"CANCELLED_PENDING");assert.deepEqual(ok(await supply(command)),{id:oid,status:"CANCELLED_PENDING"});
 error(await supply({...command,requestId:randomUUID()}),409,"PURCHASE_NOT_CANCELLABLE");
 error(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"1",batch:"late",expiresOn:null})),409,"PURCHASE_NOT_CANCELLABLE");
 const final=await purchase(oid);assert.equal(final.receivedCostMinor,original.receivedCostMinor);assert.equal(final.lines[0].remaining,"0");assert.equal(final.lines[0].cancelled,"900");assert.deepEqual(await liability(oid),debt);
 assert.equal((await report()).quantity,before.quantity);assert.equal((await report()).valueMinor,before.valueMinor);
 assert.equal(BigInt((await forecast()).incomingQuantity),BigInt(incoming.incomingQuantity)-900n);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.purchase_cancellation WHERE order_id=${oid}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("concurrent purchase receipt and cancellation serialize without losing received stock",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1001"}]}))).id;
 const before=await report();
 const receipt=cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"100",batch:"race-fixture",expiresOn:null});
 const cancel=cmd("cancel-pending-purchase",{orderId:oid,reason:"Fixture concurrent cancellation"});
 const [r,c]=await Promise.all([supply(receipt),supply(cancel)]);
 assert.equal(ok(c).status,"CANCELLED_PENDING");
 const received=r.status===200?100n:0n;
 if(received===0n)error(r,409,"PURCHASE_NOT_CANCELLABLE");
 const final=await purchase(oid);
 assert.equal(final.lines[0].received,received.toString());assert.equal(final.lines[0].cancelled,(1000n-received).toString());
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)+received);
 assert.equal((await liability(oid)).outstandingMinor,received===0n?"0":"100");
 error(await supply(cmd("cancel-pending-purchase",{orderId:order1,reason:"Already received"})),409,"PURCHASE_NOT_CANCELLABLE");
});
test("converted purchase receipt is exact, audited and rejects fractional base units",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1500",unitCostMinor:"1001"}]}))).id;
 const q=cmd("receive-converted",{orderId:oid,productId:supplyProduct,quantity:"3",numerator:"500",denominator:"1",sourceUnit:"500g package",batch:"converted-fixture",expiresOn:null});
 error(await supply({...q,numerator:"1",denominator:"2"}),400,"INEXACT_CONVERSION");
 error(await supply({...q,quantity:"4"}),409,"RECEIPT_EXCEEDS_ORDER");
 const before=await report(),r=ok(await supply(q));
 assert.equal(r.quantity,"1500");assert.equal(r.costMinor,"1502");
 assert.deepEqual(ok(await supply(q)),r);error(await supply({...q,sourceUnit:"changed"}),409,"IDEMPOTENCY_CONFLICT");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)+1500n);
 assert.equal((await purchase(oid)).status,"RECEIVED");
 const [audit]=await owner.$queryRaw(Prisma.sql`SELECT input FROM retail.admin_command WHERE request_id=${q.requestId}::uuid`);
 assert.equal(audit.input.numerator,"500");assert.equal(audit.input.sourceUnit,"500g package");
});
test("supplier return reduces exact payable and specific free lot, with carrying cost separated",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1001"}]}))).id;
 const receipt=ok(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"1000",batch:"supplier-return-fixture",expiresOn:null}))).id;
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const finance=async()=>ok(await http("/v1/finance/period?from="+day+"&to="+day,{token:admin}));
 const before=await report(),prior=await finance();
 const q=cmd("supplier-return",{receiptId:receipt,quantity:"333",creditReference:"fixture-credit-"+randomUUID(),reason:"Verified supplier credit and goods returned"});
 error(await reconcile(q,cashier),403,"FORBIDDEN");
 error(await reconcile({...q,quantity:"1001"}),409,"SUPPLIER_RETURN_EXCEEDS_AVAILABLE");
 const rr=await Promise.all(Array.from({length:3},()=>reconcile(q)));rr.forEach(ok);assert.deepEqual(rr[0].body,rr[1].body);
 const r=rr[0].body;assert.equal(r.creditMinor,"333");assert.equal(r.outstandingMinor,"668");
 const after=await report();assert.equal(BigInt(after.quantity),BigInt(before.quantity)-333n);
 assert.equal(BigInt(after.valueMinor),BigInt(before.valueMinor)-BigInt(r.costMinor));
 assert.equal(after.lots.find(x=>x.id===receipt).remaining,"667");
 assert.deepEqual(await liability(oid),{orderId:oid,receivedMinor:"1001",paidMinor:"0",outstandingMinor:"668",supplierCreditMinor:"333"});
 error(await reconcile(cmd("supplier-payment",{orderId:oid,amountMinor:"669",reference:"excess-"+randomUUID()})),409,"PAYMENT_EXCEEDS_LIABILITY");
 const current=await finance();assert.equal(current.inventoryAdjustmentMinor,prior.inventoryAdjustmentMinor);
 assert.equal(BigInt(current.supplierCreditMinor)-BigInt(prior.supplierCreditMinor??"0"),333n);
 assert.equal(BigInt(current.supplierReturnCostMinor)-BigInt(prior.supplierReturnCostMinor??"0"),BigInt(r.costMinor));
 const rest=ok(await reconcile(cmd("supplier-return",{receiptId:receipt,quantity:"667",creditReference:"fixture-credit-"+randomUUID(),reason:"Remainder"})));
 assert.equal(rest.creditMinor,"668");assert.equal((await liability(oid)).outstandingMinor,"0");
 error(await reconcile({...q,requestId:randomUUID(),creditReference:"new-"+randomUUID()}),409,"SUPPLIER_RETURN_EXCEEDS_AVAILABLE");
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.supplier_return WHERE id=${q.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("supplier return never invents a refund against a settled payable",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"100",unitCostMinor:"1000"}]}))).id;
 const receipt=ok(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"100",batch:"settled-fixture",expiresOn:null}))).id;
 ok(await reconcile(cmd("supplier-payment",{orderId:oid,amountMinor:"100",reference:"settled-"+randomUUID()})));
 const before=await report();
 error(await reconcile(cmd("supplier-return",{receiptId:receipt,quantity:"100",creditReference:"settled-credit-"+randomUUID(),reason:"Requires actual refund reconciliation"})),409,"SUPPLIER_RETURN_EXCEEDS_LIABILITY");
 assert.equal((await report()).quantity,before.quantity);assert.equal((await liability(oid)).outstandingMinor,"0");
});
test("supplier return respects reserved lot and races safely with payment",async()=>{
 const pid=ok(await supply(cmd("product",{sku:"SUPPLIER-RESERVED-FIXTURE",name:"Fixture reserved return",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:pid,minimum:"1",maximum:"20"})));
 ok(await supply(cmd("price",{productId:pid,priceMinor:"200",expectedVersion:"0"})));
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:pid,quantity:"10",unitCostMinor:"100"}]}))).id;
 const receipt=ok(await supply(cmd("receive",{orderId:oid,productId:pid,quantity:"10",batch:"reserved-return",expiresOn:null}))).id;
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const held=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines:[{product_id:pid,quantity:"6",price_version:"1"}]}))).id;
 const q=cmd("supplier-return",{receiptId:receipt,quantity:"5",creditReference:"reserved-"+randomUUID(),reason:"Fixture return"});
 error(await reconcile(q),409,"SUPPLIER_RETURN_EXCEEDS_AVAILABLE");
 const before=await report(pid);assert.equal(before.sellable,"4");
 const returns={...q,quantity:"4"};
 const payment=cmd("supplier-payment",{orderId:oid,amountMinor:"1000",reference:"race-"+randomUUID()});
 const [r,c]=await Promise.all([reconcile(returns),reconcile(payment)]);
 assert.equal([r,c].filter(x=>x.status===200).length,1);
 if(r.status!==200)error(r,409,"SUPPLIER_RETURN_EXCEEDS_LIABILITY");
 if(c.status!==200)error(c,409,"PAYMENT_EXCEEDS_LIABILITY");
 assert.equal((await report(pid)).lots[0].reserved,"6");
 assert.equal((await report(pid)).quantity,r.status===200?"6":"10");
 assert.equal((await liability(oid)).outstandingMinor,r.status===200?"600":"0");
 ok(await cart(cmd("release",{shiftId:sh,cartId:held})));
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10000"},cashier)).difference_minor,"0");
});
test("administrator-authorized exact discount is bound to checkout and immutable receipt",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const q={shiftId:sh,requestId:randomUUID(),receivedMinor:"1000",lines:[{product_id:supplyProduct,quantity:"100",price_version:"3",discount_minor:"100"}]};
 const auth={shiftId:sh,requestId:q.requestId,lines:q.lines,reason:"Fixture approved discount"};
 error(await post("/v1/cash/checkout",q,cashier),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 error(await post("/v1/sales/discount-authorize",auth,cashier),403,"FORBIDDEN");
 const approved=ok(await post("/v1/sales/discount-authorize",auth,admin));assert.equal(approved.requestId,q.requestId);
 assert.deepEqual(ok(await post("/v1/sales/discount-authorize",auth,admin)),approved);
 error(await post("/v1/cash/checkout",{...q,lines:[{...q.lines[0],discount_minor:"101"}]},cashier),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 const before=await report(),r=ok(await post("/v1/cash/checkout",q,cashier));assert.equal(r.total_minor,"500");assert.equal(r.change_minor,"500");
 const path="/v1/sales/receipt?saleId="+r.id;
 const receipt=ok(await http(path,{token:cashier}));assert.equal(receipt.kind,"COMMERCIAL_NON_FISCAL");assert.equal(receipt.lines[0].grossMinor,"600");assert.equal(receipt.lines[0].discountMinor,"100");assert.equal(receipt.totalMinor,"500");
 assert.deepEqual(ok(await post("/v1/cash/checkout",q,cashier)),r);assert.deepEqual(ok(await http(path,{token:admin})),receipt);
 const pdfPath=url+"/v1/sales/receipt-pdf?saleId="+r.id;
 const pdf=await pdfFacts(await fetch(pdfPath,{headers:{authorization:"Bearer "+cashier}}));
 assert.deepEqual((await pdfFacts(await fetch(pdfPath,{headers:{authorization:"Bearer "+admin}}))).bytes,pdf.bytes);
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-100n);
 const lot=(await owner.$queryRaw(Prisma.sql`SELECT la.lot_id FROM retail.lot_allocation la JOIN retail.sale_line sl ON sl.tenant_id=la.tenant_id AND sl.store_id=la.store_id AND sl.stock_request_id=la.request_id WHERE sl.sale_id=${r.id}::uuid LIMIT 1`))[0].lot_id;
 const refund=ok(await reconcile(cmd("refund",{saleId:r.id,productId:supplyProduct,lotId:lot,shiftId:sh,quantity:"1",reason:"Fixture discounted refund",resellable:true})));assert.equal(refund.refundMinor,"5");
 assert.deepEqual(ok(await http(path,{token:cashier})),receipt);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.sale_receipt SET snapshot='{}'::jsonb WHERE sale_id=${r.id}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10495"},cashier)).difference_minor,"0");
});
test("versioned supplier factors reject stale version and weight label resolves exact grams",async()=>{
 const f=cmd("conversion-version",{supplierId:supplier,productId:supplyProduct,sourceUnit:"fixture-box",expectedVersion:"0",numerator:"500",denominator:"1"});
 error(await supply(f,cashier),403,"FORBIDDEN");assert.equal(ok(await supply(f)).version,"1");
 assert.equal(ok(await supply({...f,requestId:randomUUID(),expectedVersion:"1",numerator:"250"})).version,"2");
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"500",unitCostMinor:"1000"}]}))).id;
 const r=cmd("receive-versioned",{orderId:oid,productId:supplyProduct,quantity:"2",sourceUnit:"fixture-box",conversionVersion:"1",batch:"versioned",expiresOn:null});
 error(await supply(r),409,"STALE_CONVERSION");assert.equal(ok(await supply({...r,conversionVersion:"2"})).quantity,"500");
 ok(await supply(cmd("code",{productId:supplyProduct,code:"98765",kind:"PLU"})));
 const code12="229876500250";const digit=(10-[...code12].reduce((n,v,i)=>n+Number(v)*(i%2?3:1),0)%10)%10;const code=code12+digit;
 const route="/v1/catalog/weight-label?code=";
 error(await http(route+code,{token:cashier}),400,"INVALID_WEIGHT_LABEL");
 ok(await supply(cmd("weight-label-profile",{prefix:"22"})));
 const label=ok(await http(route+code,{token:cashier}));assert.equal(label.productId,supplyProduct);assert.equal(label.quantity,"250");assert.equal(label.totalMinor,"1500");
 error(await http(route+code12+((digit+1)%10),{token:cashier}),400,"INVALID_WEIGHT_LABEL");
});
test("scale quote uses exact net grams, current server price and leaves stock untouched",async()=>{
 const before=await report(),cat=ok(await http("/v1/catalog",{token:cashier})).find(r=>r.id===supplyProduct);
 const q={productId:supplyProduct,priceVersion:cat.price_version,grossGrams:"350",tareGrams:"100",resolutionGrams:"5",stable:true};
 const quote=(body,token=cashier)=>post("/v1/catalog/weight-quote",body,token);
 const result=ok(await quote(q));assert.deepEqual(result,{productId:supplyProduct,quantity:"250",priceVersion:cat.price_version,priceMinor:cat.price_minor,totalMinor:"1500",basis:"UNVERIFIED_SCALE_READING",reserved:false});
 assert.deepEqual(ok(await quote(q,admin)),result);
 for(const patch of [{stable:false},{grossGrams:"100"},{tareGrams:"355"},{grossGrams:"351"}])error(await quote({...q,...patch}),400,"INVALID_WEIGHT_READING");
 error(await quote({...q,resolutionGrams:"0"}),400,"INVALID_INPUT");
 error(await quote({...q,priceMinor:"1"}),400,"INVALID_INPUT");
 error(await quote({...q,priceVersion:(BigInt(q.priceVersion)+1n).toString()}),409,"STALE_PRICE");
 error(await quote({...q,productId:ids.other_product}),409,"PRICE_UNAVAILABLE");
 const legacy=ok(await quote({...q,productId:ids.product,priceVersion:"1",grossGrams:"1300",tareGrams:"50"}));assert.equal(legacy.quantity,"1250");assert.equal(legacy.totalMinor,"4166");
 const after=await report();assert.equal(after.stockVersion,before.stockVersion);assert.equal(after.quantity,before.quantity);assert.equal(after.valueMinor,before.valueMinor);
});
test("paid supplier return creates recoverable, never cash; credit terms and recorded recovery reconcile",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1000"}]}))).id;
 const terms=cmd("credit-terms",{orderId:oid,dueDate:"2099-12-31",reference:"fixture-credit-terms"});
 ok(await supply(terms));assert.deepEqual(ok(await supply(terms)),{id:oid});
 const receipt=ok(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"1000",batch:"paid-return",expiresOn:null}))).id;
 ok(await reconcile(cmd("supplier-payment",{orderId:oid,amountMinor:"1000",reference:"paid-"+randomUUID()})));
 const q=cmd("supplier-return",{receiptId:receipt,quantity:"500",creditReference:"credit-"+randomUUID(),reason:"Fixture supplier credit",recognizeRecoverable:true});
 const ret=ok(await reconcile(q));assert.equal(ret.recoverableMinor,"500");assert.equal(ret.outstandingMinor,"0");
 const prior=await liability(oid);assert.equal(prior.recoverableMinor,"500");assert.equal(prior.recoveredMinor,"0");assert.equal(prior.dueDate,"2099-12-31");
 const recovery=cmd("supplier-credit-recovery",{returnId:ret.id,amountMinor:"200",reference:"recovery-"+randomUUID()});
 error(await reconcile(recovery,cashier),403,"FORBIDDEN");assert.equal(ok(await reconcile(recovery)).recoverableMinor,"300");assert.deepEqual(ok(await reconcile(recovery)),{id:recovery.requestId,amountMinor:"200",recoverableMinor:"300"});
 error(await reconcile({...recovery,requestId:randomUUID(),reference:"over-"+randomUUID(),amountMinor:"301"}),409,"RECOVERY_EXCEEDS_CREDIT");
 assert.equal((await liability(oid)).recoveredMinor,"200");assert.equal((await liability(oid)).outstandingMinor,"0");
});
test("operating result reconciles recorded operations and does not claim complete accounting",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/finance/operating-result?from="+day+"&to="+day;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const prior=ok(await http(path,{token:admin}));
 const expense=cmd("operating-expense",{incurredOn:day,amountMinor:"123",category:"UTILITIES",reference:"expense-"+randomUUID(),reason:"Fixture external utility cost",outsideCashLedger:true});
 error(await reconcile(expense,cashier),403,"FORBIDDEN");assert.deepEqual(ok(await reconcile(expense)),{id:expense.requestId,amountMinor:"123"});
 assert.deepEqual(ok(await reconcile(expense)),{id:expense.requestId,amountMinor:"123"});
 error(await reconcile({...expense,requestId:randomUUID()}),409,"RESOURCE_CONFLICT");
 const x=ok(await http(path,{token:admin}));assert.equal(x.isCompleteAccounting,false);
 assert.equal(BigInt(x.outsideCashExpenseMinor)-BigInt(prior.outsideCashExpenseMinor??"0"),123n);assert.equal(x.cashExpenseMinor,prior.cashExpenseMinor);
 if(prior.operatingResultMinor!==null)assert.equal(BigInt(x.operatingResultMinor),BigInt(prior.operatingResultMinor)-123n);assert.equal(x.basis,"RECORDED_OPERATIONS_ONLY");
 assert.equal(x.operatingResultMinor,x.grossMarginMinor===null?null:(BigInt(x.grossMarginMinor)-BigInt(x.wasteCostMinor)+BigInt(x.inventoryAdjustmentMinor)-BigInt(x.cashExpenseMinor)-BigInt(x.outsideCashExpenseMinor??"0")+BigInt(x.supplierReturnVarianceMinor??"0")).toString());
 const empty=ok(await http("/v1/finance/operating-result?from=2000-01-01&to=2000-01-01",{token:admin}));assert.equal(empty.operatingResultMinor,"0");
});
test("authorized suspended cart discount preserves reservation on failure and sells exactly once",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const lines=[{product_id:supplyProduct,quantity:"100",price_version:"3"}];
 const held=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines}))).id;
 const before=await report();
 const q=cmd("checkout",{shiftId:sh,cartId:held,receivedMinor:"500",discounts:[{product_id:supplyProduct,discount_minor:"100"}]});
 error(await cart(q),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 assert.deepEqual((await report()).lots,before.lots);
 error(await cart({...q,discounts:[{product_id:ids.product,discount_minor:"1"}]}),400,"INVALID_CART_DISCOUNTS");
 const auth={shiftId:sh,requestId:q.requestId,lines:[{...lines[0],discount_minor:"100"}],reason:"Fixture held cart discount"};
 ok(await post("/v1/sales/discount-authorize",auth,admin));
 error(await cart({...q,receivedMinor:"499"}),400,"INSUFFICIENT_CASH");
 assert.deepEqual((await report()).lots,before.lots);
 const results=await Promise.all([cart(q),cart(q),cart(q)]);results.forEach(ok);
 const r=results[0].body;assert.equal(r.totalMinor,"500");assert.deepEqual(results[1].body,r);
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-100n);
 const receipt=ok(await http("/v1/sales/receipt?saleId="+r.saleId,{token:cashier}));assert.equal(receipt.lines[0].discountMinor,"100");
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10500"},cashier)).difference_minor,"0");
});
test("legacy receipt uses immutable original money and does not invent historic descriptions",async()=>{
 const [old]=await owner.$queryRaw(Prisma.sql`SELECT s.id,s.total_minor::text AS total FROM retail.sale s WHERE s.tenant_id=${ids.tenant}::uuid AND s.store_id=${ids.store}::uuid AND NOT EXISTS(SELECT 1 FROM retail.sale_receipt r WHERE r.tenant_id=s.tenant_id AND r.store_id=s.store_id AND r.sale_id=s.id) ORDER BY s.created_at LIMIT 1`);
 const path="/v1/sales/receipt?saleId="+old.id;
 error(await http(path,{token:"invalid"}),401,"SESSION_INVALID");
 const r=ok(await http(path,{token:admin}));assert.equal(r.provenance,"RECONSTRUCTED_IMMUTABLE_LEDGER");assert.equal(r.totalMinor,old.total);
 assert.equal(r.store,null);assert.equal(r.register,null);assert.ok(r.lines.every(x=>x.name===null&&x.sku===null));
 const pdfPath=url+"/v1/sales/receipt-pdf?saleId="+old.id;
 const a=await pdfFacts(await fetch(pdfPath,{headers:{authorization:"Bearer "+admin}}));
 assert.match(a.content,/registros hist/);assert.deepEqual((await pdfFacts(await fetch(pdfPath,{headers:{authorization:"Bearer "+admin}}))).bytes,a.bytes);
 assert.equal((await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale_receipt WHERE sale_id=${old.id}::uuid`))[0].n,0n);
});
test("expense reversal preserves original journal and revises recorded result exactly once",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const path="/v1/finance/operating-result?from="+day+"&to="+day;
 const prior=ok(await http(path,{token:admin}));
 const q=cmd("operating-expense",{incurredOn:day,amountMinor:"321",category:"OTHER",reference:"expense-reversal-"+randomUUID(),reason:"Incorrect external record",outsideCashLedger:true});
 ok(await reconcile(q));const reverse=cmd("operating-expense-reverse",{expenseId:q.requestId,reason:"Correct duplicate source record"});
 error(await reconcile(reverse,cashier),403,"FORBIDDEN");
 const results=await Promise.all([reconcile(reverse),reconcile(reverse)]);results.forEach(ok);
 assert.deepEqual(results[0].body,results[1].body);
 error(await reconcile({...reverse,requestId:randomUUID()}),409,"EXPENSE_ALREADY_REVERSED");
 const after=ok(await http(path,{token:admin}));assert.deepEqual(after,prior);
 assert.equal((await owner.$queryRaw(Prisma.sql`SELECT amount_minor FROM retail.operating_expense WHERE id=${q.requestId}::uuid`))[0].amount_minor,321n);
});
test("supplier credit offset reconciles two same-supplier orders without cash or duplicate recovery",async()=>{
 const make=async()=>{const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1000"}]}))).id;
 const receipt=ok(await supply(cmd("receive",{orderId:order,productId:supplyProduct,quantity:"1000",batch:"offset-fixture",expiresOn:null}))).id;return {order,receipt};};
 const source=await make(),target=await make();
 ok(await reconcile(cmd("supplier-payment",{orderId:source.order,amountMinor:"1000",reference:"offset-paid-"+randomUUID()})));
 const credit=ok(await reconcile(cmd("supplier-return",{receiptId:source.receipt,quantity:"600",creditReference:"offset-credit-"+randomUUID(),reason:"Vendor credit fixture",recognizeRecoverable:true})));
 const q=cmd("supplier-credit-offset",{returnId:credit.id,targetOrderId:target.order,amountMinor:"400",reference:"offset-"+randomUUID()});
 error(await reconcile(q,cashier),403,"FORBIDDEN");error(await reconcile({...q,targetOrderId:source.order}),400,"INVALID_SUPPLIER_OFFSET");
 const r=await Promise.all([reconcile(q),reconcile(q)]);r.forEach(ok);assert.deepEqual(r[0].body,r[1].body);
 assert.equal(r[0].body.recoverableMinor,"200");assert.equal(r[0].body.outstandingMinor,"600");
 const src=await liability(source.order),dst=await liability(target.order);
 assert.equal(src.offsetAppliedMinor,"400");assert.equal(src.recoveredMinor,"0");assert.equal(dst.offsetReceivedMinor,"400");assert.equal(dst.paidMinor,"0");
 error(await reconcile(cmd("supplier-credit-recovery",{returnId:credit.id,amountMinor:"201",reference:"over-"+randomUUID()})),409,"RECOVERY_EXCEEDS_CREDIT");
 error(await reconcile(cmd("supplier-payment",{orderId:target.order,amountMinor:"601",reference:"over-"+randomUUID()})),409,"PAYMENT_EXCEEDS_LIABILITY");
 const [a,b]=await Promise.all([reconcile(cmd("supplier-credit-recovery",{returnId:credit.id,amountMinor:"200",reference:"race-recover-"+randomUUID()})),reconcile(cmd("supplier-credit-offset",{returnId:credit.id,targetOrderId:target.order,amountMinor:"200",reference:"race-offset-"+randomUUID()}))]);
 assert.equal([a,b].filter(v=>v.status===200).length,1);error([a,b].find(v=>v.status!==200),409,"RECOVERY_EXCEEDS_CREDIT");
 assert.equal((await liability(source.order)).recoverableMinor,"0");
});
test("discounted mixed suspended checkout reconciles independent tender evidence and preserves reservation",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const lines=[{product_id:supplyProduct,quantity:"100",price_version:"3"}];
 const held=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines}))).id;
 const q=cmd("checkout-mixed",{shiftId:sh,cartId:held,receivedMinor:"250",paymentIds:[randomUUID()],discounts:[{product_id:supplyProduct,discount_minor:"100"}]});
 const before=await report();
 error(await cart(q),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 ok(await post("/v1/sales/discount-authorize",{shiftId:sh,requestId:q.requestId,lines:[{...lines[0],discount_minor:"100"}],reason:"Approved mixed fixture discount"},admin));
 error(await cart(q),409,"PAYMENT_NOT_CONFIRMED");
 assert.deepEqual((await report()).lots,before.lots);
 const p=proof(q.requestId,"TRANSFER","300",sh);await record(p);q.paymentIds=[p.id];
 error(await cart({...q,receivedMinor:"199"}),400,"INSUFFICIENT_CASH");
 assert.deepEqual((await report()).lots,before.lots);
 const rr=await Promise.all([cart(q),cart(q),cart(q)]);rr.forEach(ok);
 const r=rr[0].body;assert.deepEqual(rr[1].body,r);assert.equal(r.totalMinor,"500");assert.equal(r.cashMinor,"200");assert.equal(r.noncashMinor,"300");assert.equal(r.changeMinor,"50");
 const receipt=ok(await http("/v1/sales/receipt?saleId="+r.saleId,{token:cashier}));
 assert.equal(receipt.lines[0].discountMinor,"100");assert.equal(receipt.totalMinor,"500");assert.equal(receipt.noncashMinor,"300");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-100n);
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10200"},cashier)).difference_minor,"0");
});
test("supplier credit terms amendment is versioned immutable and does not change balances",async()=>{
 const oid=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:supplyProduct,quantity:"1000",unitCostMinor:"1000"}]}))).id;
 const q=cmd("credit-terms-amend",{orderId:oid,expectedVersion:"1",dueDate:"2099-12-30",reference:"amend-"+randomUUID(),reason:"Fixture agreed extension"});
 error(await supply(q),409,"CREDIT_TERMS_REQUIRED");
 ok(await supply(cmd("credit-terms",{orderId:oid,dueDate:"2099-12-01",reference:"original-terms"})));
 ok(await supply(cmd("receive",{orderId:oid,productId:supplyProduct,quantity:"1000",batch:"amend-fixture",expiresOn:null})));
 const before=await liability(oid);assert.equal(before.creditTermsVersion,"1");
 error(await supply(q,cashier),403,"FORBIDDEN");
 const alternate={...q,requestId:randomUUID(),dueDate:"2099-12-31",reference:"other-"+randomUUID()};
 const rr=await Promise.all([supply(q),supply(alternate)]);assert.equal(rr.filter(x=>x.status===200).length,1);
 error(rr.find(x=>x.status!==200),409,"STALE_CREDIT_TERMS");
 const winner=rr[0].status===200?q:alternate;
 assert.deepEqual(ok(await supply(winner)),{id:oid,version:"2"});
 const after=await liability(oid);assert.equal(after.creditTermsVersion,"2");assert.equal(after.dueDate,winner.dueDate);assert.equal(after.outstandingMinor,before.outstandingMinor);
 const [orig]=await owner.$queryRaw(Prisma.sql`SELECT due_date::text AS due FROM retail.purchase_credit_terms WHERE order_id=${oid}::uuid`);assert.equal(orig.due,"2099-12-01");
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.purchase_credit_terms_amendment WHERE order_id=${oid}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("legacy opening preserves ledger and historical unknown cost without fabricating purchases",async()=>{
 const before=await report(ids.product);assert.equal(before.valuationKnown,false);assert.ok(BigInt(before.quantity)>0n);
 const auditPath="/v1/supply/stock-audit?productId="+ids.product;
 const beforeAudit=ok(await http(auditPath,{token:admin}));assert.equal(beforeAudit.status,"PHYSICAL_ONLY_UNVALUED");assert.equal(beforeAudit.physicalReconciled,true);assert.equal(beforeAudit.valuationReconciled,null);assert.equal(beforeAudit.actualValueMinor,null);
 const q=cmd("legacy-opening",{productId:ids.product,quantity:before.quantity,costMinor:"12345",expectedVersion:before.stockVersion,minimum:"1",maximum:"100000",batch:"Verified opening lot fixture",expiresOn:null,reference:"opening-"+randomUUID(),reason:"Synthetic physical count and independent historical cost evidence"});
 error(await supply(q,cashier),403,"FORBIDDEN");error(await supply({...q,expectedVersion:(BigInt(before.stockVersion)+1n).toString()}),409,"LEGACY_OPENING_CONFLICT");
 const [old]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.purchase_order WHERE tenant_id=${ids.tenant}::uuid`);
 const rr=await Promise.all([supply(q),supply(q)]);rr.forEach(ok);assert.deepEqual(rr[0].body,rr[1].body);
 const after=await report(ids.product);assert.equal(after.quantity,before.quantity);assert.equal(after.stockVersion,before.stockVersion);assert.equal(after.valueMinor,"12345");assert.equal(after.sales.unknownCostLines,before.sales.unknownCostLines);assert.equal(after.sales.grossMarginMinor,null);
 assert.equal(after.lots[0].id,q.requestId);assert.equal((await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.purchase_order WHERE tenant_id=${ids.tenant}::uuid`))[0].n,old.n);
 const reconstructed=ok(await http(auditPath,{token:admin}));assert.equal(reconstructed.status,"RECONCILED");assert.equal(reconstructed.openingCostMinor,"12345");assert.equal(reconstructed.expectedValueMinor,"12345");assert.equal(reconstructed.openingQuantity,before.quantity);
 error(await supply({...q,requestId:randomUUID()}),409,"LEGACY_OPENING_CONFLICT");
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.legacy_stock_opening WHERE id=${q.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("mixed legacy opening is atomic, evidence-backed and preserves historical balances",async()=>{
 const product=ok(await supply(cmd("product",{sku:"MIXED-LEGACY-"+randomUUID(),name:"Mixed legacy fixture",unit:"EACH",categoryId:category}))).id;
 await owner.$queryRaw(Prisma.sql`SELECT (retail.apply_stock_movement(${ids.tenant}::uuid,${ids.store}::uuid,${product}::uuid,${randomUUID()}::uuid,${ids.admin}::uuid,'RECEIVE',12::bigint,'Synthetic historical stock')).request_id::text`);
 const before=await report(product);assert.equal(before.valuationKnown,false);assert.equal(before.quantity,"12");
 const lots=[{lotId:randomUUID(),quantity:"5",costMinor:"125",batch:"Mixed-A",expiresOn:future(30),evidenceReference:"Invoice evidence A"},{lotId:randomUUID(),quantity:"7",costMinor:"280",batch:"Mixed-B",expiresOn:future(10),evidenceReference:"Invoice evidence B"}];
 const q=cmd("legacy-opening-mixed",{productId:product,expectedVersion:before.stockVersion,minimum:"1",maximum:"100",reference:"Physical count evidence",reason:"Synthetic verified mixed opening",lots});
 error(await supply(q,cashier),403,"FORBIDDEN");
 error(await supply({...q,expectedVersion:"0"}),409,"LEGACY_OPENING_CONFLICT");
 error(await supply({...q,lots:[lots[0],{...lots[1],quantity:"6"}]}),409,"LEGACY_OPENING_CONFLICT");
 error(await supply({...q,lots:[lots[0],{...lots[1],lotId:lots[0].lotId}]}),400,"INVALID_SUPPLY_COMMAND");
 const [counts]=await owner.$queryRaw(Prisma.sql`SELECT (SELECT count(*) FROM retail.purchase_order WHERE tenant_id=${ids.tenant}::uuid) AS purchases,(SELECT count(*) FROM retail.stock_movement WHERE product_id=${product}::uuid) AS movements`);
 assert.equal((await report(product)).valuationKnown,false);
 const alternate={...q,requestId:randomUUID(),lots:lots.map(l=>({...l,lotId:randomUUID()}))};
 const rr=await Promise.all([supply(q),supply(alternate)]);assert.equal(rr.filter(x=>x.status===200).length,1);
 error(rr.find(x=>x.status!==200),409,"LEGACY_OPENING_CONFLICT");
 const winner=rr[0].status===200?q:alternate;
 assert.deepEqual(ok(await supply(winner)),{id:winner.requestId,quantity:"12",costMinor:"405"});
 const after=await report(product);assert.equal(after.quantity,"12");assert.equal(after.stockVersion,before.stockVersion);assert.equal(after.valueMinor,"405");assert.equal(after.lots.length,2);
 const records=await owner.$queryRaw(Prisma.sql`SELECT i.quantity,i.cost_minor,i.evidence_reference,i.expires_on::text AS expiry,o.mixed_opening_id FROM retail.legacy_opening_item i JOIN retail.stock_lot_origin o USING(tenant_id,store_id,id,product_id) WHERE i.group_id=${winner.requestId}::uuid ORDER BY i.batch`);
 assert.deepEqual(records.map(r=>[r.quantity,r.cost_minor,r.evidence_reference,r.expiry]),lots.map(l=>[BigInt(l.quantity),BigInt(l.costMinor),l.evidenceReference,l.expiresOn]));
 assert.deepEqual(new Set(records.map(r=>r.mixed_opening_id)),new Set(winner.lots.map(l=>l.lotId)));
 assert.deepEqual((await owner.$queryRaw(Prisma.sql`SELECT (SELECT count(*) FROM retail.purchase_order WHERE tenant_id=${ids.tenant}::uuid) AS purchases,(SELECT count(*) FROM retail.stock_movement WHERE product_id=${product}::uuid) AS movements`))[0],counts);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.legacy_opening_item WHERE group_id=${winner.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.legacy_opening_item`),/permission denied/);
 const waste=ok(await supply(cmd("waste",{productId:product,quantity:"1",reason:"FEFO validation"})));assert.ok(waste.id);
 const final=await report(product);assert.equal(final.quantity,"11");assert.equal(final.lots.find(l=>l.id===winner.lots[1].lotId).remaining,"6");
 const audited=ok(await http("/v1/supply/stock-audit?productId="+product,{token:admin}));assert.equal(audited.status,"RECONCILED");assert.equal(audited.openingCostMinor,"405");assert.equal(audited.lotQuantity,"11");assert.equal(audited.expectedValueMinor,final.valueMinor);
});
test("same-tenant lot transfer conserves exact quantity cost and provenance under concurrent replay",async()=>{
 const product=ok(await supply(cmd("product",{sku:"TRANSFER-FIXTURE",name:"Transfer fixture",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:product,minimum:"1",maximum:"100"})));
 ok(await supply(cmd("price",{productId:product,priceMinor:"100",expectedVersion:"0"})));
 const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:product,quantity:"10",unitCostMinor:"33"}]}))).id;
 const lot=ok(await supply(cmd("receive",{orderId:order,productId:product,quantity:"10",batch:"transfer-lot",expiresOn:future(30)}))).id;
 const target=randomUUID();
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.store VALUES (${ids.tenant}::uuid,${target}::uuid,'Synthetic branch')`);
 const q=cmd("stock-transfer",{targetStoreId:target,lotId:lot,quantity:"4",reference:"handover-"+randomUUID(),confirmedHandover:true});
 error(await supply(q,cashier),403,"FORBIDDEN");error(await supply(q),403,"FORBIDDEN");
 error(await supply({...q,targetStoreId:ids.other_store}),403,"FORBIDDEN");
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES(${ids.tenant}::uuid,${target}::uuid,${ids.admin}::uuid)`);
 error(await supply(q),409,"TRANSFER_TARGET_NOT_TRACKED");
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.stock_balance(tenant_id,store_id,product_id) VALUES(${ids.tenant}::uuid,${target}::uuid,${product}::uuid)`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.stock_value(tenant_id,store_id,product_id,minimum,maximum) VALUES(${ids.tenant}::uuid,${target}::uuid,${product}::uuid,1,100)`);
 const before=await report(product);
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const held=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines:[{product_id:product,quantity:"7",price_version:"1"}]}))).id;
 const reservedAudit=ok(await http("/v1/supply/stock-audit?productId="+product,{token:admin}));
 assert.equal(reservedAudit.reservedQuantity,"7");assert.equal(reservedAudit.lotReserved,"7");assert.equal(reservedAudit.status,"RECONCILED");
 error(await supply(q),409,"TRANSFER_EXCEEDS_AVAILABLE");ok(await cart(cmd("release",{shiftId:sh,cartId:held})));
 ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10000"},cashier));
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const finance=async()=>ok(await http("/v1/finance/period?from="+day+"&to="+day,{token:admin}));
 const prior=await finance();
 const rr=await Promise.all([supply(q),supply(q),supply(q)]);rr.forEach(ok);assert.deepEqual(rr[0].body,rr[1].body);assert.equal(rr[0].body.costMinor,"132");
 const after=await report(product);assert.equal(after.quantity,"6");assert.equal(after.valueMinor,"198");assert.equal(after.lots[0].id,lot);
 const [dst]=await owner.$queryRaw(Prisma.sql`SELECT b.on_hand,v.value_minor,l.batch,l.remaining,l.expires_on::text AS expires,o.transfer_id FROM retail.stock_balance b JOIN retail.stock_value v USING(tenant_id,store_id,product_id) JOIN retail.stock_lot l USING(tenant_id,store_id,product_id) JOIN retail.stock_lot_origin o ON o.tenant_id=l.tenant_id AND o.store_id=l.store_id AND o.id=l.id WHERE b.tenant_id=${ids.tenant}::uuid AND b.store_id=${target}::uuid AND b.product_id=${product}::uuid`);
 assert.equal(dst.on_hand,4n);assert.equal(dst.value_minor,132n);assert.equal(dst.remaining,4n);assert.equal(dst.batch,before.lots[0].batch);assert.equal(dst.expires,before.lots[0].expiresOn);assert.equal(dst.transfer_id,q.requestId);
 assert.equal(BigInt(after.valueMinor)+dst.value_minor,BigInt(before.valueMinor));assert.equal((await finance()).inventoryAdjustmentMinor,prior.inventoryAdjustmentMinor);
 error(await supply({...q,requestId:randomUUID(),reference:"too-much-"+randomUUID(),quantity:"7"}),409,"TRANSFER_EXCEEDS_AVAILABLE");
 const [ledger]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.stock_reconciliation WHERE tenant_id=${ids.tenant}::uuid AND product_id=${product}::uuid AND NOT reconciled`);assert.equal(ledger.n,0n);
 const auditPath="/v1/supply/stock-audit?productId="+product;
 error(await http(auditPath,{token:cashier}),403,"FORBIDDEN");
 error(await http("/v1/supply/stock-audit?productId="+ids.other_product,{token:admin}),400,"SUPPLY_PRODUCT_UNAVAILABLE");
 const audited=ok(await http(auditPath,{token:admin}));assert.equal(audited.status,"RECONCILED");assert.equal(audited.ledgerPhysical,"6");assert.equal(audited.expectedValueMinor,"198");assert.equal(audited.lotReserved,"0");
 // Controlled corruption in disposable fixture only. Audit must expose, never auto-correct.
 await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_value SET value_minor=value_minor+1 WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND product_id=${product}::uuid`);
 try{
  const broken=ok(await http(auditPath,{token:admin}));assert.equal(broken.status,"DIVERGED");assert.equal(broken.physicalReconciled,true);assert.equal(broken.valuationReconciled,false);assert.equal(broken.actualValueMinor,"199");assert.equal(broken.expectedValueMinor,"198");
  assert.equal((await report(product)).valueMinor,"199");
 }finally{await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_value SET value_minor=value_minor-1 WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND product_id=${product}::uuid`);}
 assert.equal(ok(await http(auditPath,{token:admin})).status,"RECONCILED");
 await assert.rejects(runtime.$queryRaw`SELECT * FROM retail.stock_valuation`,/permission denied/);

});
test("commercial chain reconciles purchase, refund, waste, blind cash and recorded finance without double count",async()=>{
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const finance=async()=>ok(await http("/v1/finance/period?from="+day+"&to="+day,{token:admin}));
 const initial=await finance();
 const product=ok(await supply(cmd("product",{sku:"P02-CHAIN-"+randomUUID(),name:"Synthetic complete chain",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:product,minimum:"1",maximum:"100"})));
 ok(await supply(cmd("price",{productId:product,priceMinor:"100",expectedVersion:"0"})));
 const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:product,quantity:"10",unitCostMinor:"33"}]}))).id;
 const first=cmd("receive",{orderId:order,productId:product,quantity:"4",batch:"P02-A",expiresOn:future(5)});
 const lot=ok(await supply(first)).id;assert.deepEqual(ok(await supply(first)),{id:lot,quantity:"4",costMinor:"132",remaining:"6"});
 ok(await supply(cmd("receive",{orderId:order,productId:product,quantity:"6",batch:"P02-B",expiresOn:future(10)})));
 assert.equal((await liability(order)).outstandingMinor,"330");
 const payable=cmd("supplier-payment",{orderId:order,amountMinor:"100",reference:"P02-LAB-"+randomUUID()});
 const paid=ok(await reconcile(payable));assert.deepEqual(ok(await reconcile(payable)),paid);assert.equal((await liability(order)).outstandingMinor,"230");
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"1000"},cashier)).id;
 const checkout=ok(await post("/v1/cash/checkout",{shiftId:sh,requestId:randomUUID(),receivedMinor:"500",lines:[{product_id:product,quantity:"3",price_version:"1"}]},cashier));assert.equal(checkout.total_minor,"300");assert.equal(checkout.change_minor,"200");
 const refund=cmd("refund",{saleId:checkout.id,productId:product,lotId:lot,shiftId:sh,quantity:"1",resellable:true,reason:"Synthetic resellable refund"});
 const returned=ok(await reconcile(refund));assert.equal(returned.refundMinor,"100");assert.equal(returned.costMinor,"33");assert.deepEqual(ok(await reconcile(refund)),returned);
 const waste=cmd("waste",{productId:product,quantity:"1",reason:"Synthetic FEFO waste"});const wasted=ok(await supply(waste));assert.deepEqual(ok(await supply(waste)),wasted);
 ok(await post("/v1/cash/movements",{shiftId:sh,requestId:randomUUID(),kind:"EXPENSE",amountMinor:"20",reason:"Synthetic register expense"},admin));
 const beforeClose=ok(await http("/v1/catalog",{token:cashier}));assert.ok(beforeClose.some(x=>x.id===product));
 const closing=ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"1180"},cashier));
 assert.equal(closing.expected_minor,"1180");assert.equal(closing.difference_minor,"0");
 const audited=ok(await http("/v1/supply/stock-audit?productId="+product,{token:admin}));assert.equal(audited.status,"RECONCILED");assert.equal(audited.physicalQuantity,"7");assert.equal(audited.expectedValueMinor,"231");
 const final=await finance();const delta=(field)=>BigInt(final[field])-BigInt(initial[field]);
 const expected={grossSalesMinor:300n,refundMinor:100n,netSalesMinor:200n,knownCostMinor:66n,wasteCostMinor:33n,cashExpenseMinor:20n,receiptsMinor:330n,recordedSupplierPaymentsMinor:100n};
 for(const [key,value] of Object.entries(expected))assert.equal(delta(key),value,key);
 assert.equal(delta("unknownCostLines"),0n);
 const [allocated]=await owner.$queryRaw(Prisma.sql`SELECT coalesce(sum(la.quantity),0)::bigint AS n FROM retail.lot_allocation la JOIN retail.sale_line sl ON sl.tenant_id=la.tenant_id AND sl.store_id=la.store_id AND sl.stock_request_id=la.request_id WHERE sl.sale_id=${checkout.id}::uuid AND la.lot_id=${lot}::uuid`);assert.equal(allocated.n,3n);
});
test("B03/B07 scoped approved online promotions reconcile exact direct and suspended tenders, replay and offline isolation",async()=>{
 const product=ok(await supply(cmd("product",{sku:"PROMO-"+randomUUID(),name:"Synthetic promotion product",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:product,minimum:"1",maximum:"1000"})));
 ok(await supply(cmd("price",{productId:product,priceMinor:"101",expectedVersion:"0"})));
 const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:product,quantity:"100",unitCostMinor:"33"}]}))).id;
 const lot=ok(await supply(cmd("receive",{orderId:order,productId:product,quantity:"100",batch:"PROMO-FIXTURE",expiresOn:null}))).id;
 const day=new Intl.DateTimeFormat("en-CA",{timeZone:"America/Bogota",year:"numeric",month:"2-digit",day:"2-digit"}).format(new Date());
 const finance=async()=>ok(await http("/v1/finance/period?from="+day+"&to="+day,{token:admin}));
 const initial=await finance(),sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const lines=(qty,version="1")=>[{product_id:product,quantity:String(qty),price_version:version}];
 const quote=(qty,token=cashier,shiftId=sh)=>post("/v1/cash/promotion-quote",{shiftId,lines:lines(qty)},token);
 const create=(q,token=admin)=>post("/v1/catalog/promotions/create",q,token);
 const revoke=(q,token=admin)=>post("/v1/catalog/promotions/revoke",q,token);
 const evidence=(id,token=cashier)=>http("/v1/sales/promotion-evidence?saleId="+id,{token});
 const rule=(priority,discountBps,minimumQuantity="1",extra={})=>({id:randomUUID(),productId:product,priority,discountBps,minimumQuantity,startsAt:new Date(Date.now()-60000).toISOString(),endsAt:new Date(Date.now()+600000).toISOString(),reason:"Synthetic authorized promotion",...extra});
 const offlineRequest=randomUUID();
 const lease=ok(await post("/v1/offline/reserve",{requestId:offlineRequest,shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:lines(3)},cashier));
 assert.equal(lease.totalMinor,"303");
 const low=rule(10,1000),high=rule(20,2500,"2");
 error(await create(low,cashier),403,"FORBIDDEN");
 error(await create({...low,productId:ids.other_product}),409,"PRICE_UNAVAILABLE");
 error(await create({...low,startsAt:low.endsAt}),400,"INVALID_PROMOTION");
 const approved=ok(await create(low));assert.deepEqual(ok(await create(low)),approved);
 error(await create({...low,discountBps:1001}),409,"IDEMPOTENCY_CONFLICT");
 const otherHigh={...high,id:randomUUID()};
 const race=await Promise.all([create(high),create(otherHigh)]);assert.equal(race.filter(x=>x.status===200).length,1);
 error(race.find(x=>x.status!==200),409,"PROMOTION_PRIORITY_CONFLICT");
 const winner=race[0].status===200?high:otherHigh;
 const futureRule=rule(50,9000,"1",{startsAt:new Date(Date.now()+120000).toISOString(),endsAt:new Date(Date.now()+240000).toISOString()});ok(await create(futureRule));
 const path="/v1/catalog/promotions?productId="+product;
 error(await http(path,{token:cashier}),403,"FORBIDDEN");
 const rules=ok(await http(path,{token:admin}));assert.equal(rules.length,3);assert.equal(rules.find(x=>x.id===winner.id).adminId,ids.admin);
 const page=ok(await http(path+"&limit=1",{token:admin}));assert.equal(page.length,1);assert.equal(ok(await http(path+"&after="+page[0].id,{token:admin})).length,2);
 assert.deepEqual(ok(await http("/v1/catalog/promotions?productId="+ids.other_product,{token:admin})),[]);
 const before=await report(product),q=ok(await quote(3));
 assert.equal(q.basis,"ADVISORY_ONLINE");assert.equal(q.reserved,false);assert.equal(q.totalMinor,"227");
 assert.deepEqual(q.lines[0],{productId:product,quantity:"3",priceVersion:"1",grossMinor:"303",discountMinor:"76",totalMinor:"227",promotionId:winner.id});
 assert.equal(ok(await quote(1)).totalMinor,"91");
 assert.deepEqual(await report(product),before);
 error(await post("/v1/cash/promotion-quote",{shiftId:sh,lines:lines(3,"2")},cashier),409,"STALE_PRICE");
 error(await post("/v1/cash/promotion-quote",{shiftId:sh,lines:[{...lines(3)[0],product_id:ids.other_product}]},cashier),409,"PRICE_UNAVAILABLE");
 error(await post("/v1/cash/promotion-quote",{shiftId:sh,lines:[...lines(3),...lines(3)]},cashier),400,"DUPLICATE_CHECKOUT_PRODUCT");
 error(await quote(3,admin),403,"FORBIDDEN");
 // Same tenant, different branch with identical product and price; actual branch session and shift.
 const branch=randomUUID(),reg=randomUUID();
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.store VALUES(${ids.tenant}::uuid,${branch}::uuid,'Promotion isolation fixture')`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.staff_store(tenant_id,store_id,staff_id) VALUES(${ids.tenant}::uuid,${branch}::uuid,${ids.cashier}::uuid)`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.register(tenant_id,store_id,id,name) VALUES(${ids.tenant}::uuid,${branch}::uuid,${reg}::uuid,'Promotion isolation register')`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.product_price(tenant_id,store_id,product_id,version,price_minor) VALUES(${ids.tenant}::uuid,${branch}::uuid,${product}::uuid,1,101)`);
 await owner.$executeRaw(Prisma.sql`INSERT INTO retail.current_price VALUES(${ids.tenant}::uuid,${branch}::uuid,${product}::uuid,1)`);
 const branchToken=ok(await post("/v1/auth/login",{...base,storeId:branch})).accessToken;
 const branchShift=ok(await post("/v1/cash/open",{registerId:reg,requestId:randomUUID(),openingMinor:"0"},branchToken)).id;
 const isolated=ok(await quote(3,branchToken,branchShift));assert.equal(isolated.totalMinor,"303");assert.equal(isolated.lines[0].promotionId,null);assert.notEqual(isolated.quoteHash,q.quoteHash);
 ok(await post("/v1/cash/close",{shiftId:branchShift,requestId:randomUUID(),countedMinor:"0"},branchToken));
 const direct={shiftId:sh,requestId:randomUUID(),receivedMinor:"227",lines:lines(3),promotionQuote:q.quoteHash};
 error(await post("/v1/cash/checkout",{...direct,promotionQuote:isolated.quoteHash},cashier),409,"STALE_PROMOTION_QUOTE");
 error(await post("/v1/cash/checkout",{...direct,receivedMinor:"226"},cashier),400,"INSUFFICIENT_CASH");
 assert.deepEqual(await report(product),before);
 const rr=await Promise.all(Array.from({length:8},()=>post("/v1/cash/checkout",direct,cashier)));rr.forEach(ok);const first=rr[0].body;assert.ok(rr.every(x=>x.body.id===first.id));assert.equal(first.total_minor,"227");
 const ev=ok(await evidence(first.id));assert.equal(ev.mode,"AUTOMATIC");assert.equal(ev.quoteHash,q.quoteHash);assert.deepEqual(ev.lines,q.lines);
 error(await evidence(first.id,branchToken),403,"FORBIDDEN");
 error(await post("/v1/cash/checkout",{...direct,promotionQuote:undefined},cashier),409,"IDEMPOTENCY_CONFLICT");
 const receipt=ok(await http("/v1/sales/receipt?saleId="+first.id,{token:cashier}));assert.equal(receipt.lines[0].grossMinor,"303");assert.equal(receipt.lines[0].discountMinor,"76");assert.equal(receipt.totalMinor,"227");
 const [app]=await owner.$queryRaw(Prisma.sql`SELECT promotion_id,discount_minor FROM retail.online_promotion_application WHERE sale_id=${first.id}::uuid`);assert.equal(app.promotion_id,winner.id);assert.equal(app.discount_minor,76n);
 // Split tenders: independently confirmed payment, exact rollback and no duplicate consumption.
 const q2=ok(await quote(2));assert.equal(q2.totalMinor,"151");
 const directMixed={shiftId:sh,requestId:randomUUID(),receivedMinor:"51",lines:lines(2),promotionQuote:q2.quoteHash,paymentIds:[randomUUID()]};
 const mixBefore=await report(product);
 error(await post("/v1/cash/checkout-mixed",directMixed,cashier),409,"PAYMENT_NOT_CONFIRMED");
 const pay=proof(directMixed.requestId,"TRANSFER","100",sh);await record(pay);directMixed.paymentIds=[pay.id];
 error(await post("/v1/cash/checkout-mixed",{...directMixed,receivedMinor:"50"},cashier),400,"INSUFFICIENT_CASH");assert.deepEqual(await report(product),mixBefore);
 const mixed=ok(await post("/v1/cash/checkout-mixed",directMixed,cashier));assert.equal(mixed.totalMinor,"151");assert.equal(mixed.cashMinor,"51");assert.equal(mixed.noncashMinor,"100");
 assert.deepEqual(ok(await post("/v1/cash/checkout-mixed",directMixed,cashier)),mixed);
 const held=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines:lines(2)}))).id;
 const hc=cmd("checkout",{shiftId:sh,cartId:held,receivedMinor:"151",promotionQuote:q2.quoteHash});
 const heldBefore=await report(product);
 error(await cart({...hc,receivedMinor:"150"}),400,"INSUFFICIENT_CASH");assert.deepEqual(await report(product),heldBefore);
 const hcR=await Promise.all([cart(hc),cart(hc)]);hcR.forEach(ok);const c=hcR[0].body;assert.deepEqual(hcR[1].body,c);assert.equal(c.totalMinor,"151");
 const hmix=ok(await cart(cmd("hold",{shiftId:sh,ttlSeconds:300,lines:lines(3)}))).id;
 const cm=cmd("checkout-mixed",{shiftId:sh,cartId:hmix,receivedMinor:"27",paymentIds:[randomUUID()],promotionQuote:q.quoteHash});
 const beforeMixedCart=await report(product);
 error(await cart(cm),409,"PAYMENT_NOT_CONFIRMED");assert.deepEqual(await report(product),beforeMixedCart);
 const cp=proof(cm.requestId,"CARD","200",sh);await record(cp);cm.paymentIds=[cp.id];
 assert.equal(ok(await cart(cm)).totalMinor,"227");assert.equal(ok(await cart(cm)).cashMinor,"27");
 // Exact manual authorization excludes all automatic offers.
 const manual={shiftId:sh,requestId:randomUUID(),receivedMinor:"192",lines:[{...lines(2)[0],discount_minor:"10"}]};
 error(await post("/v1/cash/checkout",manual,cashier),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 ok(await post("/v1/sales/discount-authorize",{shiftId:sh,requestId:manual.requestId,lines:manual.lines,reason:"Synthetic manual discount"},admin));
 error(await post("/v1/cash/checkout",{...manual,lines:lines(2)},cashier),409,"DISCOUNT_AUTHORIZATION_REQUIRED");
 const man=ok(await post("/v1/cash/checkout",manual,cashier));assert.equal(man.total_minor,"192");assert.equal(ok(await evidence(man.id)).mode,"MANUAL");assert.equal(ok(await evidence(man.id)).lines[0].promotionId,null);
 // Fixed offline quote made before promotion still charges gross; actual terminal SQLite intent.
 const dir=mkdtempSync(join(tmpdir(),"minimarket-promotion-offline-")),queue=OfflineTerminalQueue.open(join(dir,"terminal.sqlite"),{tenantId:lease.tenantId,storeId:lease.storeId,terminalId:lease.terminalId,nowMs:BigInt(lease.issuedAtMs)});
 try{
  for(const a of lease.allocations){
   queue.upsertCatalogPrice({productId:a.productId,priceVersion:BigInt(a.priceVersion),baseUnit:a.baseUnit,priceMinor:BigInt(a.priceMinor),effectiveAtMs:BigInt(lease.issuedAtMs),nowMs:BigInt(lease.issuedAtMs)});
   queue.grantStockAllocation({allocationId:a.allocationId,productId:a.productId,allocatedQty:BigInt(a.quantity),expiresAtMs:BigInt(lease.expiresAtMs),nowMs:BigInt(lease.issuedAtMs)});
  }
  error(await post("/v1/cash/checkout",{shiftId:sh,requestId:offlineRequest,lines:lines(3),receivedMinor:"303",promotionQuote:q.quoteHash},cashier),409,"OFFLINE_LEASE_REQUIRED");
  const intent=queue.enqueueCashCheckout({storeId:lease.storeId,shiftId:sh,cashierId:lease.cashierId,requestId:offlineRequest,receivedMinor:303n,lines:[{productId:product,quantity:3n,priceVersion:1n}],nowMs:BigInt(lease.issuedAtMs)});
  const req={canonicalPayload:intent.canonicalPayload,payloadHash:intent.payloadHash,totalMinor:"303",receivedMinor:"303",changeMinor:"0"};
  const coordinator=new OfflineSyncCoordinator({queue,transport:terminalTransport()});
  const settled=ok(await post("/v1/offline/reconcile",req,cashier));
  assert.equal(settled.totalMinor,"303");assert.equal(ok(await evidence(settled.saleId)).mode,"NO_ONLINE_PRICING_EVIDENCE");assert.deepEqual(ok(await post("/v1/offline/reconcile",req,cashier)),settled);
  assert.equal((await coordinator.syncIntent(intent.requestId)).outcome,"ACKNOWLEDGED");assert.equal(queue.getIntent(intent.requestId).status,"acknowledged");
  const budgetId=randomUUID(),grant=ok(await post("/v1/offline/budget/reserve",{budgetId,shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:lines(2)},cashier));
  queue.importBudgetGrant(grant,BigInt(grant.issuedAtMs));
  const local=queue.enqueueCashCheckout({budgetId,shiftId:sh,cashierId:grant.cashierId,requestId:randomUUID(),receivedMinor:202n,lines:[{productId:product,quantity:2n,priceVersion:1n}],nowMs:BigInt(grant.issuedAtMs)});
  assert.equal(local.totalMinor,202n);
  const req2={budgetId,canonicalPayload:local.canonicalPayload,payloadHash:local.payloadHash,totalMinor:"202",receivedMinor:"202",changeMinor:"0"};
  const s=ok(await post("/v1/offline/budget/reconcile",req2,cashier));assert.equal(s.outcome,"ACKNOWLEDGED");assert.equal(ok(await evidence(s.saleId)).mode,"NO_ONLINE_PRICING_EVIDENCE");
  assert.equal((await coordinator.syncIntent(local.requestId)).outcome,"ACKNOWLEDGED");assert.equal(queue.getIntent(local.requestId).status,"acknowledged");
  ok(await post("/v1/offline/budget/return",{budgetId,reason:"Synthetic verified empty terminal",verifiedQueueEmpty:true},admin));
 }finally{queue.close();rmSync(dir,{recursive:true,force:true});}
 // Revocation invalidates a quote for a NEW checkout, preserves committed amount on replay.
 const rv={id:winner.id,requestId:randomUUID(),reason:"Synthetic administrative revocation"};
 error(await revoke(rv,cashier),403,"FORBIDDEN");const revoked=ok(await revoke(rv));assert.deepEqual(ok(await revoke(rv)),revoked);
 error(await revoke({...rv,reason:"changed"}),409,"IDEMPOTENCY_CONFLICT");
 assert.equal(ok(await quote(3)).totalMinor,"273");
 error(await post("/v1/cash/checkout",{...direct,requestId:randomUUID(),receivedMinor:"303"},cashier),409,"STALE_PROMOTION_QUOTE");
 assert.deepEqual(ok(await post("/v1/cash/checkout",direct,cashier)),first);assert.deepEqual(ok(await evidence(first.id)),ev);
 // Real short validity interval and exact half-up cents; replay survives expiry.
 const exp=rule(90,5000,"1",{endsAt:new Date(Date.now()+3500).toISOString()});ok(await create(exp));
 const e=ok(await quote(1));assert.equal(e.totalMinor,"50");
 const x={shiftId:sh,requestId:randomUUID(),receivedMinor:"50",lines:lines(1),promotionQuote:e.quoteHash};
 const expiredLater=ok(await post("/v1/cash/checkout",x,cashier));
 await new Promise(r=>setTimeout(r,Math.max(0,Date.parse(exp.endsAt)-Date.now())+150));
 assert.equal(ok(await quote(1)).totalMinor,"91");
 assert.deepEqual(ok(await post("/v1/cash/checkout",x,cashier)),expiredLater);
 error(await post("/v1/cash/checkout",{...x,requestId:randomUUID(),receivedMinor:"101"},cashier),409,"STALE_PROMOTION_QUOTE");
 error(await create(rule(100,1000,"1",{startsAt:new Date(Date.now()-60000).toISOString(),endsAt:new Date(Date.now()-1000).toISOString()})),400,"INVALID_PROMOTION");
 // Compatible clients that do not send a quote still receive automatic server pricing.
 const auto=ok(await post("/v1/cash/checkout",{shiftId:sh,requestId:randomUUID(),receivedMinor:"101",lines:lines(1)},cashier));assert.equal(auto.total_minor,"91");assert.equal(auto.change_minor,"10");assert.equal(ok(await evidence(auto.id)).lines[0].promotionId,low.id);
 error(await post("/v1/cash/checkout",{...direct,requestId:randomUUID(),lines:lines(3,"2")},cashier),409,"STALE_PRICE");
 const refund=ok(await reconcile(cmd("refund",{saleId:first.id,productId:product,lotId:lot,shiftId:sh,quantity:"1",resellable:true,reason:"Synthetic promotion refund"})));assert.equal(refund.refundMinor,"76");assert.equal(refund.costMinor,"33");
 assert.deepEqual(ok(await http("/v1/sales/receipt?saleId="+first.id,{token:cashier})),receipt);
 const final=await finance(),delta=k=>BigInt(final[k])-BigInt(initial[k]);
 assert.equal(delta("grossSalesMinor"),1594n);assert.equal(delta("refundMinor"),76n);assert.equal(delta("netSalesMinor"),1518n);assert.equal(delta("knownCostMinor"),594n);
 const closing=ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"11218"},cashier));assert.equal(closing.difference_minor,"0");
 const audited=ok(await http("/v1/supply/stock-audit?productId="+product,{token:admin}));assert.equal(audited.status,"RECONCILED");assert.equal(audited.physicalQuantity,"82");assert.equal(audited.actualValueMinor,"2706");
 assert.equal(ok(await http(path,{token:admin})).find(x=>x.id===winner.id).revokedAt,revoked.revokedAt);
 await assert.rejects(runtime.$queryRaw`SELECT * FROM retail.online_promotion`,/permission denied/);
 await assert.rejects(runtime.$queryRaw`SELECT * FROM retail.online_promotion_application`,/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`UPDATE retail.online_promotion SET discount_bps=1 WHERE id=${winner.id}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.online_sale_pricing WHERE sale_id=${first.id}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 ok(await post("/v1/auth/logout",undefined,branchToken));
});
test("B03/B04/B07 weighted promotion, mixed product eligibility, manual sale exclusion and full discount remain exact",async()=>{
 async function product(unit,price,qty,cost){
  const p=ok(await supply(cmd("product",{sku:"PROMO-EDGE-"+randomUUID(),name:"Synthetic edge promotion",unit,categoryId:category}))).id;
  ok(await supply(cmd("track",{productId:p,minimum:"1",maximum:"100000"})));
  ok(await supply(cmd("price",{productId:p,priceMinor:price,expectedVersion:"0"})));
  const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:p,quantity:qty,unitCostMinor:cost}]}))).id;
  ok(await supply(cmd("receive",{orderId:order,productId:p,quantity:qty,batch:"edge-"+randomUUID(),expiresOn:null})));return p;
 }
 const gram=await product("GRAM","3333","5000","1000"),each=await product("EACH","101","10","33");
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const date=new Date(),start=new Date(date.getTime()-60000).toISOString(),end=new Date(date.getTime()+600000).toISOString();
 const promo=(productId,bps,min,priority)=>({id:randomUUID(),productId,priority,minimumQuantity:min,discountBps:bps,startsAt:start,endsAt:end,reason:"Synthetic precision edge"});
 const gp=promo(gram,1250,"1000",10),ep=promo(each,10000,"1",10);
 for(const p of [gp,ep])ok(await post("/v1/catalog/promotions/create",p,admin));
 const lines=[{product_id:gram,quantity:"1250",price_version:"1"},{product_id:each,quantity:"1",price_version:"1"}];
 const quote=async(l=lines)=>ok(await post("/v1/cash/promotion-quote",{shiftId:sh,lines:l},cashier));
 const q=await quote();assert.equal(q.totalMinor,"3645");
 const g=q.lines.find(x=>x.productId===gram),e=q.lines.find(x=>x.productId===each);
 assert.deepEqual(g,{productId:gram,quantity:"1250",priceVersion:"1",grossMinor:"4166",discountMinor:"521",totalMinor:"3645",promotionId:gp.id});
 assert.equal(e.grossMinor,"101");assert.equal(e.discountMinor,"101");assert.equal(e.totalMinor,"0");assert.equal(e.promotionId,ep.id);
 const low=await quote([{...lines[0],quantity:"999"}]);assert.equal(low.lines[0].promotionId,null);assert.equal(low.totalMinor,"3330");
 const revOrder=await quote([...lines].reverse());assert.equal(q.quoteHash,revOrder.quoteHash);
 const checkout={shiftId:sh,requestId:randomUUID(),receivedMinor:"3645",lines,promotionQuote:q.quoteHash};
 const s=ok(await post("/v1/cash/checkout",checkout,cashier));assert.equal(s.total_minor,"3645");
 const receipt=ok(await http("/v1/sales/receipt?saleId="+s.id,{token:cashier}));assert.equal(receipt.lines.find(x=>x.productId===each).discountMinor,"101");
 // New catalog version invalidates the old quote, original sale stays replayable.
 assert.equal(ok(await supply(cmd("price",{productId:gram,priceMinor:"4000",expectedVersion:"1"}))).version,"2");
 error(await post("/v1/cash/checkout",{...checkout,requestId:randomUUID()},cashier),409,"STALE_PRICE");
 assert.deepEqual(ok(await post("/v1/cash/checkout",checkout,cashier)),s);
 const newLines=[{...lines[0],price_version:"2"},lines[1]];
 const newQuote=await quote(newLines);assert.equal(newQuote.totalMinor,"4375");
 error(await post("/v1/cash/checkout",{...checkout,requestId:randomUUID(),lines:newLines,receivedMinor:"5000"},cashier),409,"STALE_PROMOTION_QUOTE");
 // Manual discount on one line must suppress automatic price reductions even on another product.
 const manual={shiftId:sh,requestId:randomUUID(),receivedMinor:"5001",lines:[{...newLines[0],discount_minor:"100"},newLines[1]]};
 ok(await post("/v1/sales/discount-authorize",{shiftId:sh,requestId:manual.requestId,lines:manual.lines,reason:"Synthetic multi-product manual approval"},admin));
 const ms=ok(await post("/v1/cash/checkout",manual,cashier));assert.equal(ms.total_minor,"5001");
 const ev=ok(await http("/v1/sales/promotion-evidence?saleId="+ms.id,{token:cashier}));assert.equal(ev.mode,"MANUAL");assert.equal(ev.lines.find(x=>x.productId===each).totalMinor,"101");assert.ok(ev.lines.every(x=>x.promotionId===null));
 // Entirely free online sale still commits one stock movement and a zero cash amount.
 const q0=await quote([lines[1]]);const free={shiftId:sh,requestId:randomUUID(),receivedMinor:"0",lines:[lines[1]],promotionQuote:q0.quoteHash};
 const z=ok(await post("/v1/cash/checkout",free,cashier));assert.equal(z.total_minor,"0");assert.equal(z.change_minor,"0");
 assert.deepEqual(ok(await post("/v1/cash/checkout",free,cashier)),z);
 const [cashrow]=await owner.$queryRaw(Prisma.sql`SELECT amount_minor FROM retail.cash_movement WHERE sale_id=${z.id}::uuid`);assert.equal(cashrow.amount_minor,0n);
 assert.equal((await report(gram)).quantity,"2500");assert.equal((await report(each)).quantity,"7");
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"18646"},cashier)).difference_minor,"0");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT retail.checkout_tenders_controlled(${ids.tenant}::uuid,${ids.store}::uuid,${sh}::uuid,${ids.cashier}::uuid,${free.requestId}::uuid,${JSON.stringify(free.lines)}::jsonb,0::bigint,'[]'::jsonb,false,NULL::text)`),/permission denied/);
});
test("operational status is scoped and reports durable delivery failures without recipient data",async()=>{
 const path="/v1/operations/status";error(await http(path,{token:cashier}),403,"FORBIDDEN");
 error(await http(path,{token:"invalid"}),401,"SESSION_INVALID");
 const r=ok(await http(path,{token:admin}));
 const [facts]=await owner.$queryRaw(Prisma.sql`SELECT count(*) FILTER(WHERE status='FAILED') AS failed,count(*) FILTER(WHERE status='UNCERTAIN') AS uncertain FROM retail.document_delivery_job WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid`);
 assert.equal(r.delivery.failed,facts.failed.toString());assert.equal(r.delivery.uncertain,facts.uncertain.toString());
 assert.equal(r.alerts.includes("DELIVERY_FAILED"),facts.failed>0n);assert.equal(r.alerts.includes("DELIVERY_UNCERTAIN"),facts.uncertain>0n);
 assert.ok(facts.failed+facts.uncertain>0n);
 assert.deepEqual(Object.keys(r).sort(),["alerts","asOf","cart","delivery","expiredOffline"]);
 assert.deepEqual(Object.keys(r.delivery).sort(),["failed","overdue","pending","retry","staleClaimed","uncertain"]);
});
test("atomic multi-sale offline batch reserves independently reconciled quotes and rolls back invalid second sale",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const intents=[10,20].map(q=>({requestId:randomUUID(),lines:[{product_id:supplyProduct,quantity:String(q),price_version:"3"}]}));
 const b={batchId:randomUUID(),shiftId:sh,terminalId:ids.register,ttlSeconds:300,intents};
 const reserve=x=>post("/v1/offline/reserve-batch",x,cashier);
 const before=await report();
 error(await reserve({...b,intents:[intents[0],{...intents[1],lines:[{...intents[1].lines[0],price_version:"999"}]}]}),409,"STALE_PRICE");
 assert.equal((await report()).sellable,before.sellable);
 const [none]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.offline_sale_lease WHERE request_id IN(${intents[0].requestId}::uuid,${intents[1].requestId}::uuid)`);assert.equal(none.n,0n);
 error(await reserve({...b,intents:[intents[0],intents[0]]}),400,"INVALID_OFFLINE_INTENT");
 const rr=await Promise.all([reserve(b),reserve(b)]);rr.forEach(ok);const result=rr[0].body;assert.deepEqual(rr[1].body,result);
 assert.equal(result.batchId,b.batchId);assert.deepEqual(result.quotes.map(q=>q.totalMinor),["60","120"]);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-30n);
 error(await reserve({...b,batchId:randomUUID()}),409,"IDEMPOTENCY_CONFLICT");
 const dir=mkdtempSync(join(tmpdir(),"minimarket-batch-offline-")),first=result.quotes[0];
 const queue=OfflineTerminalQueue.open(join(dir,"terminal.sqlite"),{tenantId:first.tenantId,storeId:first.storeId,terminalId:first.terminalId,nowMs:BigInt(first.issuedAtMs)});
 try{
  const imported=queue.importQuoteBatch(result,BigInt(result.quotes.at(-1).issuedAtMs));
  assert.equal(imported.replayed,false);assert.equal(queue.importQuoteBatch(result,BigInt(result.quotes.at(-1).issuedAtMs)).replayed,true);
  for(let i=result.quotes.length-1;i>=0;i--){
   const lease=result.quotes[i];
   const intent=queue.enqueueCashCheckout({storeId:lease.storeId,shiftId:sh,cashierId:lease.cashierId,requestId:lease.requestId,receivedMinor:BigInt(lease.totalMinor),lines:lease.allocations.map(a=>({productId:a.productId,quantity:BigInt(a.quantity),priceVersion:BigInt(a.priceVersion)})),nowMs:BigInt(result.quotes.at(-1).issuedAtMs)});
   const r=ok(await post("/v1/offline/reconcile",{canonicalPayload:intent.canonicalPayload,payloadHash:intent.payloadHash,totalMinor:lease.totalMinor,receivedMinor:lease.totalMinor,changeMinor:"0"},cashier));assert.equal(r.requestId,lease.requestId);assert.deepEqual(intent.allocations.map(a=>a.allocationId),lease.allocations.map(a=>a.allocationId));
  }
 }finally{queue.close();rmSync(dir,{recursive:true,force:true});}
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-30n);
 error(await reserve(b),409,"OFFLINE_LEASE_UNAVAILABLE");
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10180"},cashier)).difference_minor,"0");
});
test("flexible offline budget consumes independent cash sales, retains exceptions, and requires verified return",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const budgetId=randomUUID(),b={budgetId,shiftId:sh,terminalId:ids.register,ttlSeconds:30,lines:[{product_id:supplyProduct,quantity:"40",price_version:"3"}]};
 const before=await report(),reserve=x=>post("/v1/offline/budget/reserve",x,cashier),sync=x=>post("/v1/offline/budget/reconcile",x,cashier);
 error(await reserve({...b,terminalId:randomUUID()}),403,"FORBIDDEN");
 const grant=ok(await reserve(b));assert.deepEqual(ok(await reserve(b)),grant);
 assert.equal(grant.allocations[0].quantity,"40");assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-40n);
 error(await cart(cmd("release",{shiftId:sh,cartId:budgetId})),409,"OFFLINE_LEASE_REQUIRED");
 const make=(qty,req=randomUUID())=>{
  const total=String(qty*6),canonicalPayload=JSON.stringify({tenantId:grant.tenantId,storeId:grant.storeId,terminalId:grant.terminalId,shiftId:sh,cashierId:grant.cashierId,requestId:req,budgetId,tenderMethod:"CASH",receivedMinor:total,lines:[{productId:supplyProduct,quantity:String(qty),priceVersion:"3"}]});
  return {budgetId,canonicalPayload,payloadHash:createHash("sha256").update(canonicalPayload).digest("hex"),totalMinor:total,receivedMinor:total,changeMinor:"0"};
 };
 const dir=mkdtempSync(join(tmpdir(),"minimarket-flexible-offline-")),queue=OfflineTerminalQueue.open(join(dir,"terminal.sqlite"),{tenantId:grant.tenantId,storeId:grant.storeId,terminalId:grant.terminalId,nowMs:BigInt(grant.issuedAtMs)});
 try{
 const nowMs=BigInt(grant.issuedAtMs);
 assert.equal(queue.importBudgetGrant(grant,nowMs).replayed,false);
 assert.equal(queue.importBudgetGrant(grant,nowMs).replayed,true);
 const enqueue=(qty,budget=budgetId)=>queue.enqueueCashCheckout({budgetId:budget,shiftId:sh,cashierId:grant.cashierId,requestId:randomUUID(),receivedMinor:BigInt(qty*6),lines:[{productId:supplyProduct,quantity:BigInt(qty),priceVersion:3n}],nowMs});
 assert.throws(()=>queue.enqueueCashCheckout({shiftId:sh,cashierId:grant.cashierId,requestId:randomUUID(),receivedMinor:6n,lines:[{productId:supplyProduct,quantity:1n,priceVersion:3n}],nowMs}),/Insufficient active preallocated/);
 assert.throws(()=>enqueue(41),/Insufficient active preallocated/);
 const request=intent=>({budgetId:intent.budgetId,canonicalPayload:intent.canonicalPayload,payloadHash:intent.payloadHash,totalMinor:intent.totalMinor.toString(),receivedMinor:intent.receivedMinor.toString(),changeMinor:intent.changeMinor.toString()});
 const localFirst=enqueue(10),localSecond=enqueue(20),first=request(localFirst);
 assert.throws(()=>enqueue(11),/Insufficient active preallocated/);
 const coordinator=new OfflineSyncCoordinator({queue,transport:terminalTransport()});
 error(await sync({...first,payloadHash:"0".repeat(64)}),400,"INVALID_OFFLINE_INTENT");
 error(await post("/v1/offline/budget/reconcile",first,admin),403,"FORBIDDEN");
 const receipts=await Promise.all([sync(first),sync(first)]);receipts.forEach(ok);assert.deepEqual(receipts[0].body,receipts[1].body);assert.equal(receipts[0].body.outcome,"ACKNOWLEDGED");assert.equal((await coordinator.syncIntent(localFirst.requestId)).outcome,"ACKNOWLEDGED");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-10n);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-40n);
 const close=()=>post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10180"},cashier);
 const ret={budgetId,reason:"Fixture verified terminal queue and physical count",verifiedQueueEmpty:true};
 error(await post("/v1/offline/budget/return",ret,admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 const over=make(31),overResult=ok(await sync(over));assert.equal(overResult.outcome,"PENDING_REVIEW");assert.equal(overResult.reason,"BUDGET_EXCEEDED"); const pendingStatus=ok(await post("/v1/offline/budget/status",{budgetId},admin));assert.equal(pendingStatus.pendingCount,"1");assert.equal(pendingStatus.remaining[0].quantity,"30");assert.equal(pendingStatus.intents.find(x=>x.requestId===overResult.requestId).exceptionReason,"BUDGET_EXCEEDED");assert.deepEqual(ok(await sync(over)),overResult);
 error(await sync(make(29,overResult.requestId)),409,"IDEMPOTENCY_CONFLICT");
 error(await post("/v1/cash/checkout",{shiftId:sh,requestId:overResult.requestId,receivedMinor:"186",lines:[{product_id:supplyProduct,quantity:"31",price_version:"3"}]},cashier),409,"OFFLINE_LEASE_REQUIRED");
 const dossier={kind:"BUDGET",requestId:overResult.requestId};
 error(await post("/v1/offline/exception/case",dossier,cashier),403,"FORBIDDEN");
 const observed=ok(await post("/v1/offline/exception/case",dossier,admin));
 assert.equal(observed.payloadHash,over.payloadHash);assert.equal(observed.reportedTotalMinor,"186");
 assert.equal(observed.physicalEvidenceVerified,false);assert.deepEqual(observed.observations.map(x=>x.reason),["BUDGET_EXCEEDED"]);
 error(await post("/v1/offline/exception/case",{kind:"QUOTE",requestId:overResult.requestId},admin),403,"FORBIDDEN");
 error(await post("/v1/offline/exception/historical-price",{...dossier,payloadHash:over.payloadHash,evidenceSha256:createHash("sha256").update("fixture-only evidence").digest("hex"),verifiedNetCashMinor:"186",reason:"Fixture over budget",verifiedPhysicalSale:true},admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 const review={requestId:overResult.requestId,action:"NO_PHYSICAL_SALE",reason:"Fixture confirms test intent never physically sold",verifiedEvidence:true};
 error(await post("/v1/offline/budget/review",review,cashier),403,"FORBIDDEN");
 assert.equal(ok(await post("/v1/offline/budget/review",review,admin)).status,"NO_PHYSICAL_SALE");
 assert.equal(ok(await sync(over)).outcome,"NO_PHYSICAL_SALE");
 const second=request(localSecond);
 await new Promise(resolve=>setTimeout(resolve,Math.max(0,Number(grant.expiresAtMs)-Date.now())+2600));
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-40n);
 const pending=ok(await sync(second));assert.equal(pending.outcome,"PENDING_REVIEW");assert.equal(pending.reason,"BUDGET_EXPIRED");assert.equal((await coordinator.syncIntent(localSecond.requestId)).reason,"BUDGET_EXPIRED");
 error(await close(),409,"SHIFT_HAS_HELD_CARTS");
 error(await post("/v1/offline/budget/return",ret,admin),409,"OFFLINE_LEASE_UNAVAILABLE");
 const approval={requestId:pending.requestId,action:"APPROVE_LATE",reason:"Fixture verified completed cash sale and receipt",verifiedEvidence:true};
 assert.equal(ok(await post("/v1/offline/budget/review",approval,admin)).status,"APPROVE_LATE");
 assert.equal((await coordinator.syncIntent(localSecond.requestId)).outcome,"ACKNOWLEDGED");assert.equal(ok(await sync(second)).outcome,"ACKNOWLEDGED");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-30n);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-40n);
 error(await close(),409,"SHIFT_HAS_HELD_CARTS");
 const returned=ok(await post("/v1/offline/budget/return",ret,admin));assert.equal(returned.status,"RETURNED");const finalStatus=ok(await post("/v1/offline/budget/status",{budgetId},cashier));assert.equal(finalStatus.state,"RETURNED");assert.equal(finalStatus.pendingCount,"0");assert.deepEqual(finalStatus.remaining,[]);assert.deepEqual(ok(await post("/v1/offline/budget/return",ret,admin)),returned);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-30n);
 assert.equal(ok(await close()).difference_minor,"0");
 error(await sync(make(1)),409,"OFFLINE_LEASE_UNAVAILABLE");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_budget_intent`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_budget_resolution WHERE request_id=${pending.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 }finally{queue.close();rmSync(dir,{recursive:true,force:true});}
});
test("revocation blocks fresh reservations and exact quote/budget recovery requires scoped replacement evidence",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const oldSecret=terminalSecret,oldEnrollment=terminalEnrollment,before=await report();
 const base={shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:[{product_id:supplyProduct,quantity:"10",price_version:"3"}]};
 const quote=ok(await post("/v1/offline/reserve",{...base,requestId:randomUUID()},cashier));
 const budget=ok(await post("/v1/offline/budget/reserve",{...base,budgetId:randomUUID()},cashier));
 const make=(q,budgetId)=>{const canonicalPayload=JSON.stringify({tenantId:q.tenantId,storeId:q.storeId,terminalId:q.terminalId,shiftId:q.shiftId,cashierId:q.cashierId,requestId:q.requestId??randomUUID(),...(budgetId?{budgetId}:{}),tenderMethod:"CASH",receivedMinor:"60",lines:[{productId:supplyProduct,quantity:"10",priceVersion:"3"}]});return {...(budgetId?{budgetId}:{}),canonicalPayload,payloadHash:createHash("sha256").update(canonicalPayload).digest("hex"),totalMinor:"60",receivedMinor:"60",changeMinor:"0"};};
 const sq=make(quote),sb=make(budget,budget.budgetId);
 const revoke={enrollmentId:oldEnrollment,reason:"Fixture demonstrates terminal credential loss"};
 error(await post("/v1/offline/terminal/revoke",revoke,cashier),403,"FORBIDDEN");
 const rv=ok(await post("/v1/offline/terminal/revoke",revoke,admin));assert.equal(rv.status,"REVOKED");assert.deepEqual(ok(await post("/v1/offline/terminal/revoke",revoke,admin)),rv);
 assert.equal(ok(await post("/v1/offline/terminal/status",{terminalId:ids.register},admin)).activeEnrollmentId,null);
 error(await post("/v1/offline/reserve",{...base,requestId:randomUUID()},cashier),403,"FORBIDDEN");
 error(await post("/v1/offline/budget/reserve",{...base,budgetId:randomUUID()},cashier),403,"FORBIDDEN");
 const pendingQ=ok(await post("/v1/offline/reconcile",sq,cashier)),pendingB=ok(await post("/v1/offline/budget/reconcile",sb,cashier));
 assert.equal(pendingQ.reason,"TERMINAL_REVOKED");assert.equal(pendingB.reason,"TERMINAL_REVOKED");
 assert.equal((await report()).quantity,before.quantity);assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-20n);
 const approval={requestId:pendingQ.requestId,action:"APPROVE_LATE",reason:"Fixture verified completed receipt",verifiedEvidence:true};
 assert.equal(ok(await post("/v1/offline/quote/review",approval,admin)).status,"APPROVE_LATE");
 assert.equal(ok(await post("/v1/offline/reconcile",sq,cashier)).reason,"TERMINAL_REVOKED");
 terminalSecret=randomBytes(32).toString("base64url");terminalEnrollment=randomUUID();
 const enroll={enrollmentId:terminalEnrollment,terminalId:ids.register,credentialHash:terminalCredentialHash(terminalSecret),reason:"Fixture replacement device verified"};
 assert.equal(ok(await post("/v1/offline/terminal/enroll",enroll,admin)).status,"ACTIVE");
 assert.equal(ok(await post("/v1/offline/reconcile",sq,cashier)).reason,"TERMINAL_REPLACED");
 assert.equal(ok(await post("/v1/offline/budget/reconcile",sb,cashier)).reason,"TERMINAL_REPLACED");
 const recover=(kind,r)=>({kind,requestId:r.requestId,enrollmentId:terminalEnrollment,payloadHash:r.payloadHash,reason:"Fixture verified queue and replacement credential",verifiedEvidence:true});
 for(const [kind,r] of [["QUOTE",pendingQ],["BUDGET",pendingB]]){
  const d=ok(await post("/v1/offline/exception/case",{kind,requestId:r.requestId},admin));
  assert.equal(d.firstReason,"TERMINAL_REVOKED");
  assert.deepEqual(d.observations.map(x=>x.reason),["TERMINAL_REVOKED","TERMINAL_REPLACED"]);
  assert.equal(d.physicalEvidenceVerified,false);
 }
 const qr=recover("QUOTE",pendingQ),br=recover("BUDGET",pendingB);
 error(await post("/v1/offline/terminal/recover",qr,cashier),403,"FORBIDDEN");
 error(await post("/v1/offline/terminal/recover",{...qr,payloadHash:"0".repeat(64)},admin),403,"FORBIDDEN");
 const qAuth=ok(await post("/v1/offline/terminal/recover",qr,admin));assert.deepEqual(ok(await post("/v1/offline/terminal/recover",qr,admin)),qAuth);
 assert.equal(ok(await post("/v1/offline/terminal/recover",br,admin)).status,"AUTHORIZED");
 assert.equal(ok(await post("/v1/offline/reconcile",sq,cashier,oldSecret)).reason,"TERMINAL_REVOKED");
 assert.equal(ok(await post("/v1/offline/budget/reconcile",sb,cashier,oldSecret)).reason,"TERMINAL_REVOKED");
 const qAck=ok(await post("/v1/offline/reconcile",sq,cashier)),bAck=ok(await post("/v1/offline/budget/reconcile",sb,cashier));assert.equal(qAck.outcome,"ACKNOWLEDGED");assert.equal(bAck.outcome,"ACKNOWLEDGED");
 assert.deepEqual(ok(await post("/v1/offline/reconcile",sq,cashier)),qAck);assert.deepEqual(ok(await post("/v1/offline/budget/reconcile",sb,cashier)),bAck);
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-20n);
 assert.equal(ok(await post("/v1/offline/budget/return",{budgetId:budget.budgetId,reason:"Fixture verified empty queue",verifiedQueueEmpty:true},admin)).status,"RETURNED");
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10120"},cashier)).difference_minor,"0");
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_terminal_recovery`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_terminal_recovery WHERE request_id=${qr.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("historical price settlement requires exact independent physical evidence; budget remainder and catalog are preserved",async()=>{
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const before=await report(),base={shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:[{product_id:supplyProduct,quantity:"10",price_version:"3"}]};
 const q=ok(await post("/v1/offline/reserve",{...base,requestId:randomUUID()},cashier));
 const b=ok(await post("/v1/offline/budget/reserve",{...base,budgetId:randomUUID(),lines:[{product_id:supplyProduct,quantity:"20",price_version:"3"}]},cashier));
 const make=(grant,budgetId)=>{const canonicalPayload=JSON.stringify({tenantId:grant.tenantId,storeId:grant.storeId,terminalId:grant.terminalId,shiftId:grant.shiftId,cashierId:grant.cashierId,requestId:grant.requestId??randomUUID(),...(budgetId?{budgetId}:{}),tenderMethod:"CASH",receivedMinor:"60",lines:[{productId:supplyProduct,quantity:"10",priceVersion:"3"}]});return {...(budgetId?{budgetId}:{}),canonicalPayload,payloadHash:createHash("sha256").update(canonicalPayload).digest("hex"),totalMinor:"60",receivedMinor:"60",changeMinor:"0"};};
 const quote=make(q),budget=make(b,b.budgetId),remaining=make(b,b.budgetId);
 assert.equal(ok(await supply(cmd("price",{productId:supplyProduct,priceMinor:"7000",expectedVersion:"3"}))).version,"4");
 const authorize=async(kind,request,path)=>{
  const pending=ok(await post(path,request,cashier));assert.equal(pending.reason,"STALE_PRICE");
  const review={requestId:pending.requestId,action:"APPROVE_LATE",reason:"Fixture attests intent, not changed-price authority",verifiedEvidence:true};
  assert.equal(ok(await post(kind==="QUOTE"?"/v1/offline/quote/review":"/v1/offline/budget/review",review,admin)).status,"APPROVE_LATE");
  assert.equal(ok(await post(path,request,cashier)).reason,"STALE_PRICE");
  const dossier=ok(await post("/v1/offline/exception/case",{kind,requestId:pending.requestId},admin));
  assert.equal(dossier.state,"PENDING_REVIEW");assert.equal(dossier.payloadHash,request.payloadHash);assert.equal(dossier.reportedTotalMinor,"60");
  assert.deepEqual(dossier.observations.map(x=>x.reason),["STALE_PRICE"]);assert.equal(dossier.physicalEvidenceVerified,false);
  const [sale]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE request_id=${pending.requestId}::uuid`);assert.equal(sale.n,0n);
  const approval={kind,requestId:pending.requestId,payloadHash:request.payloadHash,evidenceSha256:createHash("sha256").update("synthetic fixture receipt and count "+pending.requestId).digest("hex"),verifiedNetCashMinor:"60",reason:"Fixture independent administrator verified original receipt and net cash",verifiedPhysicalSale:true};
  const route="/v1/offline/exception/historical-price";
  error(await post(route,approval,cashier),403,"FORBIDDEN");
  error(await post(route,{...approval,payloadHash:"0".repeat(64)},admin),403,"FORBIDDEN");
  error(await post(route,{...approval,verifiedNetCashMinor:"61"},admin),409,"OFFLINE_LEASE_UNAVAILABLE");
  error(await post(route,{...approval,verifiedPhysicalSale:false},admin),400,"INVALID_INPUT");
  const auth=ok(await post(route,approval,admin));assert.equal(auth.status,"AUTHORIZED");assert.deepEqual(ok(await post(route,approval,admin)),auth);
  error(await post(route,{...approval,evidenceSha256:"0".repeat(64)},admin),409,"IDEMPOTENCY_CONFLICT");
  error(await post(kind==="QUOTE"?"/v1/offline/quote/review":"/v1/offline/budget/review",{requestId:pending.requestId,action:"NO_PHYSICAL_SALE",reason:"Contradicts prior completed-sale attestation",verifiedEvidence:true},admin),409,"OFFLINE_LEASE_UNAVAILABLE");
  // The ordinary checkout must not gain authority merely because an approval exists.
  error(await post("/v1/cash/checkout",{shiftId:sh,requestId:pending.requestId,receivedMinor:"60",lines:base.lines},cashier),409,"OFFLINE_LEASE_REQUIRED");
  const results=await Promise.all([post(path,request,cashier),post(path,request,cashier)]);results.forEach(ok);
  assert.equal(results[0].body.outcome,"ACKNOWLEDGED");assert.deepEqual(results[0].body,results[1].body);
  assert.equal(results[0].body.totalMinor,"60");
  const [line]=await owner.$queryRaw(Prisma.sql`SELECT sl.price_version,sl.unit_price_minor,sl.line_total_minor FROM retail.sale_line sl JOIN retail.sale s ON (s.tenant_id,s.store_id,s.id)=(sl.tenant_id,sl.store_id,sl.sale_id) WHERE s.request_id=${pending.requestId}::uuid`);
  assert.deepEqual(line,{price_version:3n,unit_price_minor:6000n,line_total_minor:60n});
  return pending.requestId;
 };
 await authorize("QUOTE",quote,"/v1/offline/reconcile");
 await authorize("BUDGET",budget,"/v1/offline/budget/reconcile");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-20n);
 assert.equal(BigInt((await report()).sellable),BigInt(before.sellable)-30n);
 const status=ok(await post("/v1/offline/budget/status",{budgetId:b.budgetId},admin));assert.equal(status.remaining[0].quantity,"10");
 error(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10120"},cashier),409,"SHIFT_HAS_HELD_CARTS");
 await authorize("BUDGET",remaining,"/v1/offline/budget/reconcile"); // separate approval for each actual sale.
 assert.equal(ok(await post("/v1/offline/budget/status",{budgetId:b.budgetId},admin)).remaining.length,0);
 assert.equal(ok(await post("/v1/offline/budget/return",{budgetId:b.budgetId,reason:"Fixture confirmed exhausted grant",verifiedQueueEmpty:true},admin)).status,"RETURNED");
 assert.equal(BigInt((await report()).quantity),BigInt(before.quantity)-30n);
 assert.equal(ok(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10180"},cashier)).difference_minor,"0");
 const [price]=await owner.$queryRaw(Prisma.sql`SELECT version FROM retail.current_price WHERE product_id=${supplyProduct}::uuid`);assert.equal(price.version,4n);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_historical_price_approval`),/permission denied/);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.offline_exception_observation`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_historical_price_approval WHERE request_id=${q.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.offline_exception_observation WHERE request_id=${q.requestId}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("historical price authority never bypasses expiry of an allocated lot in isolated fault injection",async()=>{
 const product=ok(await supply(cmd("product",{sku:"OFFLINE-EXPIRY-FIXTURE",name:"Expiry fixture",unit:"EACH",categoryId:category}))).id;
 ok(await supply(cmd("track",{productId:product,minimum:"1",maximum:"100"})));
 ok(await supply(cmd("price",{productId:product,priceMinor:"100",expectedVersion:"0"})));
 const order=ok(await supply(cmd("order",{supplierId:supplier,lines:[{productId:product,quantity:"10",unitCostMinor:"33"}]}))).id;
 const lot=ok(await supply(cmd("receive",{orderId:order,productId:product,quantity:"10",batch:"offline-expiry-lot",expiresOn:future(30)}))).id;
 const sh=ok(await post("/v1/cash/open",{registerId:ids.register,requestId:randomUUID(),openingMinor:"10000"},cashier)).id;
 const base={shiftId:sh,terminalId:ids.register,ttlSeconds:300,lines:[{product_id:product,quantity:"1",price_version:"1"}]};
 const q=ok(await post("/v1/offline/reserve",{...base,requestId:randomUUID()},cashier)),b=ok(await post("/v1/offline/budget/reserve",{...base,budgetId:randomUUID()},cashier));
 const make=(g,budgetId)=>{const canonicalPayload=JSON.stringify({tenantId:g.tenantId,storeId:g.storeId,terminalId:g.terminalId,shiftId:sh,cashierId:g.cashierId,requestId:g.requestId??randomUUID(),...(budgetId?{budgetId}:{}),tenderMethod:"CASH",receivedMinor:"100",lines:[{productId:product,quantity:"1",priceVersion:"1"}]});return {...(budgetId?{budgetId}:{}),canonicalPayload,payloadHash:createHash("sha256").update(canonicalPayload).digest("hex"),totalMinor:"100",receivedMinor:"100",changeMinor:"0"};};
 ok(await supply(cmd("price",{productId:product,priceMinor:"200",expectedVersion:"1"})));
 const cases=[["QUOTE",make(q),"/v1/offline/reconcile"],["BUDGET",make(b,b.budgetId),"/v1/offline/budget/reconcile"]];
 const pending=[];
 for(const [kind,body,path] of cases){
  const p=ok(await post(path,body,cashier));assert.equal(p.reason,"STALE_PRICE");
  const auth={kind,requestId:p.requestId,payloadHash:p.payloadHash,evidenceSha256:createHash("sha256").update("synthetic expiry fixture "+p.requestId).digest("hex"),verifiedNetCashMinor:"100",reason:"Laboratory physical receipt attestation fixture",verifiedPhysicalSale:true};
  assert.equal(ok(await post("/v1/offline/exception/historical-price",auth,admin)).status,"AUTHORIZED");pending.push(p);
 }
 // Owner-only isolated database fault injection, not a product API or physical elapsed-time claim.
 assert.equal(await owner.$executeRaw(Prisma.sql`UPDATE retail.stock_lot SET expires_on=(clock_timestamp() AT TIME ZONE 'America/Bogota')::date-1 WHERE tenant_id=${ids.tenant}::uuid AND store_id=${ids.store}::uuid AND id=${lot}::uuid`),1);
 for(let n=0;n<cases.length;n++){
  const [kind,body,path]=cases[n],p=ok(await post(path,body,cashier));assert.equal(p.outcome,"PENDING_REVIEW");assert.equal(p.reason,kind+"_LOT_EXPIRED");
  const d=ok(await post("/v1/offline/exception/case",{kind,requestId:p.requestId},admin));assert.equal(d.state,"PENDING_REVIEW");assert.deepEqual(d.observations.map(x=>x.reason),["STALE_PRICE",kind+"_LOT_EXPIRED"]);
  const [sale]=await owner.$queryRaw(Prisma.sql`SELECT count(*) AS n FROM retail.sale WHERE request_id=${p.requestId}::uuid`);assert.equal(sale.n,0n);
 }
 assert.equal((await report(product)).quantity,"10");
 const [balance]=await owner.$queryRaw(Prisma.sql`SELECT remaining,reserved FROM retail.stock_lot WHERE id=${lot}::uuid`);assert.deepEqual(balance,{remaining:10n,reserved:2n});
 error(await post("/v1/cash/close",{shiftId:sh,requestId:randomUUID(),countedMinor:"10000"},cashier),409,"SHIFT_HAS_HELD_CARTS");
});
test("worker incident journal records exact replay and recovery; raw runtime access denied",async()=>{
 const id=randomUUID(),instance=randomUUID();
 const record=(state,category,req=id)=>runtime.$queryRaw(Prisma.sql`SELECT retail.record_worker_incident(${req}::uuid,${instance}::uuid,'cart_expiry',${state},${category},12) AS ok`);
 const a=await Promise.all([record("FAILED","LOCK_TIMEOUT"),record("FAILED","LOCK_TIMEOUT")]);assert.ok(a.every(x=>x[0].ok));
 await assert.rejects(record("FAILED","OTHER"),/IDEMPOTENCY_CONFLICT/);
 await assert.rejects(record("FAILED","raw-private-message",randomUUID()));
 await record("RECOVERED","RECOVERED",randomUUID());
 const rows=await owner.$queryRaw(Prisma.sql`SELECT state,category FROM retail.worker_incident WHERE instance_id=${instance}::uuid ORDER BY recorded_at`);
 assert.deepEqual(rows,[{state:"FAILED",category:"LOCK_TIMEOUT"},{state:"RECOVERED",category:"RECOVERED"}]);
 await assert.rejects(runtime.$queryRaw(Prisma.sql`SELECT * FROM retail.worker_incident`),/permission denied/);
 await assert.rejects(owner.$executeRaw(Prisma.sql`DELETE FROM retail.worker_incident WHERE id=${id}::uuid`),/IMMUTABLE_COMMERCIAL_LEDGER/);
});
test("real worker lock timeout is classified and persisted after lock release",async()=>{
 const [before]=await owner.$queryRaw(Prisma.sql`SELECT clock_timestamp() AS at`);
 await owner.$transaction(async tx=>{
  await tx.$executeRaw`LOCK TABLE retail.suspended_cart IN ACCESS EXCLUSIVE MODE`;
  await new Promise(r=>setTimeout(r,4500));
 },{timeout:8000});
 let failed=0n,recovered=0n;
 for(let i=0;i<20;i++){
  const [row]=await owner.$queryRaw(Prisma.sql`SELECT count(*) FILTER(WHERE state='FAILED' AND category='LOCK_TIMEOUT') AS failed,count(*) FILTER(WHERE state='RECOVERED') AS recovered FROM retail.worker_incident WHERE worker='cart_expiry' AND recorded_at>=${before.at}`);
  failed=row.failed;recovered=row.recovered;
  if(failed>0n&&recovered>0n)break;
  await new Promise(r=>setTimeout(r,500));
 }
 assert.ok(failed>0n,"worker must record real lock timeout");
 assert.ok(recovered>0n,"worker must record recovery");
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
// Only owner-controlled fault injection in this disposable test database. No production
// time override, reset endpoint or rate-limit relaxation is introduced.
async function expireRateFixture(){
 await owner.$executeRaw`UPDATE retail.auth_rate_bucket SET expires_at=clock_timestamp()-interval '1 second' WHERE slot>0 AND expires_at IS NOT NULL`;
}
const rateRecovery=(username,tenantId=ids.tenant)=>({
 tenantId,storeId:ids.store,username,recoveryCode:randomBytes(32).toString("base64url"),
 password:"Fixture-Strong-Password-2026!",mfaSecretHex:secret.toString("hex"),mfaCode:"000000"
});
async function rateRequest(origin,path,body,forwarded){
 const r=await fetch(origin+path,{method:"POST",headers:{"content-type":"application/json",...(forwarded?{"x-forwarded-for":forwarded}:{})},body:JSON.stringify(body)});
 return {status:r.status,body:await r.json()};
}
test("rate peer canonicalization collapses IPv4-mapped and equivalent IPv6 spellings",()=>{
 assert.equal(canonicalAuthPeer("::ffff:127.0.0.1"),canonicalAuthPeer("127.0.0.1"));
 assert.equal(canonicalAuthPeer("0:0:0:0:0:ffff:7f00:1"),"127.0.0.1");
 assert.equal(canonicalAuthPeer("2001:0db8:0:0:0:0:0:1"),canonicalAuthPeer("2001:db8::1"));
 assert.throws(()=>canonicalAuthPeer("not-an-ip"));
});
test("distributed account throttle across separate API instances, recovery, store and process recreation",async()=>{
 await expireRateFixture();
 const username="fixture-limit";
 const b={...base,username,password:"incorrect-password"};
 let separate=await createApi();
 try{
  await separate.listen(0,"127.0.0.1");
  let endpoint=await separate.getUrl();
  for(let i=0;i<4;i++){
   const results=await Promise.all([
     rateRequest(url,"/v1/auth/login",{...b,storeId:i%2?ids.other_store:ids.store}),
     rateRequest(endpoint,"/v1/auth/recovery/complete",rateRecovery(username))
   ]);
   for(const r of results)error(r,401,"AUTH_DENIED");
  }
  error(await rateRequest(endpoint,"/v1/auth/login",b,"203.0.113.100"),429,"LOGIN_RATE_LIMIT");
  await separate.close();
  separate=await createApi();await separate.listen(0,"127.0.0.1");endpoint=await separate.getUrl();
  error(await rateRequest(endpoint,"/v1/auth/recovery/complete",rateRecovery(username)),429,"LOGIN_RATE_LIMIT");
  const activePeers=await owner.$queryRaw`SELECT attempts FROM retail.auth_rate_bucket WHERE kind='IP' AND expires_at>clock_timestamp()`;
  assert.deepEqual(activePeers,[{attempts:10}]);
  error(await rateRequest(endpoint,"/v1/auth/login",{...b,tenantId:ids.other_tenant}),401,"AUTH_DENIED");
  error(await rateRequest(endpoint,"/v1/auth/login",{...b,username:"fixture-other-limit"}),401,"AUTH_DENIED");
  await expireRateFixture();
  error(await rateRequest(endpoint,"/v1/auth/login",b),401,"AUTH_DENIED");
 }finally{await separate.close();}
});
test("distributed IP budget includes denied accounts and ignores forged forwarding headers",async()=>{
 await expireRateFixture();
 const other=await createApi();await other.listen(0,"127.0.0.1");
 try{
  const endpoint=await other.getUrl();
  // Distinct accounts, actual HTTP to two instances with the same socket peer.
  for(let i=0;i<30;i++)error(await rateRequest(i%2?endpoint:url,"/v1/auth/recovery/complete",rateRecovery("fixture-ip-"+i),"203.0.113."+i),401,"AUTH_DENIED");
  error(await rateRequest(endpoint,"/v1/auth/recovery/complete",rateRecovery("fixture-ip-new"),"198.51.100.47"),429,"LOGIN_RATE_LIMIT");
  error(await rateRequest(url,"/v1/auth/login",{...base,username:"fixture-ip-new"},"198.51.100.48"),429,"LOGIN_RATE_LIMIT");
 }finally{await other.close();}
});
test("rate guard fails closed during database contention and a mismatched replica key",async()=>{
 await expireRateFixture();
 const b={...base,username:"fixture-guard",password:"incorrect-password"};
 await owner.$transaction(async tx=>{
  await tx.$queryRaw`SELECT slot FROM retail.auth_rate_bucket WHERE slot=0 FOR UPDATE`;
  const start=performance.now();
  error(await rateRequest(url,"/v1/auth/login",b),503,"DATABASE_UNAVAILABLE");
  assert.ok(performance.now()-start<3500);
 },{timeout:5000});
 error(await rateRequest(url,"/v1/auth/login",b),401,"AUTH_DENIED");
 const old=process.env.MFA_ENCRYPTION_KEY;
 let replica;
 try{
  process.env.MFA_ENCRYPTION_KEY=randomBytes(32).toString("hex");
  replica=await createApi();
 }finally{process.env.MFA_ENCRYPTION_KEY=old;}
 try{
  await replica.listen(0,"127.0.0.1");
  error(await rateRequest(await replica.getUrl(),"/v1/auth/login",b),503,"DATABASE_UNAVAILABLE");
 }finally{await replica.close();}
 error(await rateRequest(url,"/v1/auth/login",b),401,"AUTH_DENIED");
 await assert.rejects(runtime.$queryRaw`SELECT digest FROM retail.auth_rate_bucket`,/permission denied/);
 await assert.rejects(runtime.$executeRaw`UPDATE retail.auth_rate_bucket SET attempts=0 WHERE slot>0`,/permission denied/);
 await assert.rejects(runtime.$queryRaw`SELECT retail.auth_rate_take('IP',repeat('a',64),clock_timestamp())`,/permission denied/);
});

test("B01 every protected declared operation rejects missing credentials at actual HTTP boundary",async()=>{
 for(const op of declaredOperations()){
  if(!op.authenticated)continue;
  const response=await http(op.path,{method:op.method,...(op.method==="POST"?{body:{}}:{})});
  error(response,401,"SESSION_INVALID");
 }
});
test("B01 actual commercial outbox events match versioned payload and aggregate contracts",async()=>{
 const rows=await owner.$queryRaw`SELECT event_type,aggregate_id,payload FROM retail.outbox ORDER BY event_type,aggregate_id`;
 assert.deepEqual([...new Set(rows.map(r=>r.event_type))].sort(),Object.keys(outboxSchemas).sort());
 for(const row of rows)validateOutboxEvent(row);
 const sample=rows[0];assert.ok(sample);
 assert.throws(()=>validateOutboxEvent({...sample,event_type:"unknown.v9"}),/UNDECLARED_OUTBOX_EVENT/);
 assert.throws(()=>validateOutboxEvent({...sample,aggregate_id:randomUUID()}),/OUTBOX_AGGREGATE_MISMATCH/);
 assert.throws(()=>validateOutboxEvent({...sample,payload:{...sample.payload,unexpected:true}}));
 console.log("PASS versioned actual outbox events",JSON.stringify(Object.fromEntries(Object.keys(outboxSchemas).map(t=>[t,rows.filter(r=>r.event_type===t).length]))));
});
test("B01 observed HTTP coverage for every versioned API operation",()=>{
 sealCoverage(process.env.B01_HTTP_COVERAGE_PATH);
});
