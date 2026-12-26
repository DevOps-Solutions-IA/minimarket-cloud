// Test-only observational coverage, never intercepts responses or fabricates status.
// Exact declared routes only; does not log query, payload, raw URLs or credentials.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
const document=JSON.parse(readFileSync(new URL("../../docs/api/openapi.v1.json",import.meta.url),"utf8"));
const mapping=JSON.parse(readFileSync(new URL("../../docs/api/operation-contracts.v1.json",import.meta.url),"utf8")).operations;
const operations=new Map();
for(const [path,methods] of Object.entries(document.paths)){
 for(const [method,operation] of Object.entries(methods)){
  if(!["get","post","put","patch","delete","head","options"].includes(method))continue;
  operations.set(method.toUpperCase()+" "+path,{method:method.toUpperCase(),path,operationId:operation.operationId,contract:mapping[operation.operationId],authenticated:(operation.security??[]).length>0,statuses:{}});
 }
}
assert.deepEqual([...new Set([...operations.values()].map(r=>r.operationId))].sort(),Object.keys(mapping).sort(),"Operation inventory drift");
assert.ok([...operations.values()].every(r=>/^B(?:0[1-9]|1[0-9]|2[0-3])$/.test(r.contract)),"Invalid contract mapping");
let installed=false;
export function observeDeclaredHttp(){
 if(installed)throw new Error("coverage already installed");
 installed=true;
 const original=globalThis.fetch;
 globalThis.fetch=async(input,init)=>{
  const response=await original(input,init);
  const url=new URL(input instanceof Request?input.url:input);
  const method=(init?.method??(input instanceof Request?input.method:"GET")).toUpperCase();
  if(["127.0.0.1","localhost","[::1]"].includes(url.hostname)){
   const row=operations.get(method+" "+url.pathname);
   if(row)row.statuses[response.status]=(row.statuses[response.status]??0)+1;
  }
  return response;
 };
 return ()=>{globalThis.fetch=original;};
}
export function declaredOperations(){return [...operations.values()].map(({method,path,operationId,authenticated})=>({method,path,operationId,authenticated}));}
export function sealCoverage(output){
 const rows=[...operations.values()];
 const missingPositive=rows.filter(r=>!Object.keys(r.statuses).some(s=>Number(s)>=200&&Number(s)<300)).map(r=>r.operationId);
 const missingAuthentication=rows.filter(r=>r.authenticated&&!r.statuses[401]).map(r=>r.operationId);
 const report={schema_version:1,scope:"Observed real HTTP responses in disposable API tests; no business acceptance inferred from coverage alone.",operations:rows,summary:{declared:rows.length,observed:rows.filter(r=>Object.keys(r.statuses).length>0).length,positive:rows.length-missingPositive.length,authenticated:rows.filter(r=>r.authenticated).length,authenticatedDenied:rows.filter(r=>r.authenticated&&r.statuses[401]).length,missingPositive,missingAuthentication}};
 if(output)writeFileSync(output,JSON.stringify(report,null,2)+"\n",{mode:0o600,flag:"wx"});
 assert.deepEqual(missingPositive,[],"Missing real successful declared API operations");
 assert.deepEqual(missingAuthentication,[],"Missing real unauthenticated denial on protected operations");
 console.log("PASS covered declared API operations",JSON.stringify(report.summary));
 return report;
}
