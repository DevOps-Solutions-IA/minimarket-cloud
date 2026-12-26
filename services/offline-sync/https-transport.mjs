import {request} from "node:https";
import {randomBytes,randomUUID} from "node:crypto";
import {terminalProofHeader} from "../offline-terminal/terminal-credential.mjs";

const UUID=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TOKEN=/^[A-Za-z0-9_-]{43}$/;
const MAX_BODY=256*1024;
const MAX_RECEIPT=256*1024;
const fail=code=>new Error(code);
const id=bytes=>{let v;do{v=randomBytes(bytes).toString("hex");}while(/^0+$/.test(v));return v;};

/**
 * Fixed authenticated HTTPS origin; no redirects, proxy selection, credentials in URLs,
 * caller-selected paths or insecure TLS options. Credentials are read for each request.
 * An optional private CA supports authorized installations/laboratories.
 */
export function createOfflineHttpsTransport({origin,terminalId,enrollmentId,credentialPath,getAccessToken,ca,observeTrace}={}){
  let endpoint;
  try{endpoint=new URL(origin);}catch{throw fail("OFFLINE_ORIGIN_INVALID");}
  if(typeof origin!=="string"||endpoint.protocol!=="https:"||endpoint.username||endpoint.password||
     endpoint.pathname!=="/"||endpoint.search||endpoint.hash||origin!==endpoint.origin&&origin!==endpoint.origin+"/")
    throw fail("OFFLINE_ORIGIN_INVALID");
  if(!UUID.test(terminalId)||!UUID.test(enrollmentId)||typeof credentialPath!=="string"||
     typeof getAccessToken!=="function"||(observeTrace!==undefined&&typeof observeTrace!=="function")||(ca!==undefined&&typeof ca!=="string"&&!Buffer.isBuffer(ca)))
    throw fail("OFFLINE_TRANSPORT_CONFIG_INVALID");
  const trust=ca===undefined?undefined:Buffer.from(ca);
  return async function send(payload,{signal}={}){
    if(!payload||payload.terminalId!==terminalId||(payload.budgetId!==undefined&&!UUID.test(payload.budgetId))||
       typeof payload.canonicalPayload!=="string"||typeof payload.payloadHash!=="string"||
       typeof payload.totalMinor!=="string"||typeof payload.receivedMinor!=="string"||typeof payload.changeMinor!=="string")
      throw fail("OFFLINE_TRANSPORT_SCOPE_INVALID");
    if(!(signal instanceof AbortSignal)||signal.aborted)throw fail("OFFLINE_TRANSPORT_ABORTED");
    const token=await getAccessToken();
    if(typeof token!=="string"||!TOKEN.test(token))throw fail("OFFLINE_SESSION_UNAVAILABLE");
    const proof=terminalProofHeader(credentialPath,{terminalId,enrollmentId});
    if(signal.aborted)throw fail("OFFLINE_TRANSPORT_ABORTED");
    const body=JSON.stringify({...(payload.budgetId?{budgetId:payload.budgetId}:{}),canonicalPayload:payload.canonicalPayload,
      payloadHash:payload.payloadHash,totalMinor:payload.totalMinor,receivedMinor:payload.receivedMinor,changeMinor:payload.changeMinor});
    if(Buffer.byteLength(body)>MAX_BODY)throw fail("OFFLINE_TRANSPORT_REQUEST_LIMIT");
    const path=payload.budgetId?"/v1/offline/budget/reconcile":"/v1/offline/reconcile";
    const traceId=id(16),spanId=id(8),traceEventId=randomUUID(),started=performance.now();
    return new Promise((resolve,reject)=>{
      let settled=false;
      const finish=(err,value)=>{if(settled)return;settled=true;
        if(observeTrace)try{observeTrace({event:"offline_transport",id:traceEventId,traceId,spanId,parentSpanId:null,outcome:err??"HTTP_ACCEPTED",durationMs:Math.round(Math.max(0,performance.now()-started))});}catch{console.error(JSON.stringify({event:"offline_trace_observer_failed"}));}
        if(err)reject(fail(err));else resolve(value);};
      const req=request(new URL(path,endpoint),{method:"POST",agent:false,signal,minVersion:"TLSv1.2",
        rejectUnauthorized:true,...(trust?{ca:trust}:{}),headers:{"authorization":"Bearer "+token,...proof,
          "content-type":"application/json","accept":"application/json","content-length":Buffer.byteLength(body),traceparent:"00-"+traceId+"-"+spanId+"-01"}},res=>{
        res.on("error",()=>finish("OFFLINE_TRANSPORT_RESPONSE_FAILED"));
        res.on("aborted",()=>finish("OFFLINE_TRANSPORT_RESPONSE_FAILED"));
        if(res.statusCode!==200||!/^application\/json(?:\s*;|$)/i.test(res.headers["content-type"]??"")){
          finish("OFFLINE_TRANSPORT_HTTP_REJECTED");res.destroy();return;
        }
        let size=0;const chunks=[];
        res.on("data",chunk=>{
          size+=chunk.length;
          if(size>MAX_RECEIPT){finish("OFFLINE_TRANSPORT_RECEIPT_LIMIT");res.destroy();return;}
          chunks.push(chunk);
        });
        res.on("end",()=>{
          if(!res.complete){finish("OFFLINE_TRANSPORT_RESPONSE_FAILED");return;}
          try{finish(null,JSON.parse(Buffer.concat(chunks).toString("utf8")));}
          catch{finish("OFFLINE_TRANSPORT_RECEIPT_INVALID");}
        });
      });
      req.on("error",()=>finish("OFFLINE_TRANSPORT_REQUEST_FAILED"));
      req.end(body);
    });
  };
}
