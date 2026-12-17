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
const verifier=new PrismaClient({datasources:{db:{url:process.env.FIXTURE_VERIFIER_URL}}});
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
after(async()=>{await app?.close();await runtime.$disconnect();await verifier.$disconnect();await owner.$disconnect();});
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
 assert.equal(Object.keys(doc.paths).length,20);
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
