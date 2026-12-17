import test from "node:test";
import assert from "node:assert/strict";
import {OperationalMetrics} from "../../../dist/api/observability.js";
test("bounded route labels, histogram and no user-provided values",()=>{
 const m=new OperationalMetrics(["/v1/catalog","/v1/cash/checkout"]);
 m.observeHttp("/v1/catalog","GET",200,10);m.observeHttp("/v1/catalog","GET",200,30);
 for(let i=0;i<1000;i++)m.observeHttp("/private/"+i,"token-"+i,500,3000);
 m.observeHttp("/v1/catalog","GET",200,NaN);
 const x=m.snapshot();assert.equal(x.http.length,2);
 const row=x.http.find(x=>x.key==="/v1/catalog GET 2xx");
 assert.equal(row.count,2);assert.equal(row.histogram.reduce((a,b)=>a+b),2);assert.equal(row.histogram[0],1);assert.equal(row.histogram[2],1);
 assert.doesNotMatch(JSON.stringify(x),/\/private\/|token-/);
});
test("worker alert opens on third failure, deduplicates, and resolves on success",()=>{
 const events=[],m=new OperationalMetrics([],x=>events.push(x));
 for(let i=0;i<5;i++)m.observeWorker("cart_expiry",false,1);
 assert.equal(events.length,1);assert.equal(events[0].state,"OPEN");
 m.observeWorker("cart_expiry",true,1);m.observeWorker("cart_expiry",true,1);
 assert.equal(events.length,2);assert.equal(events[1].state,"RESOLVED");
 m.flush();assert.equal(events.at(-1).workers.cart_expiry.failed,5);assert.equal(events.at(-1).workers.cart_expiry.consecutiveFailures,0);
});
