import test from "node:test";
import assert from "node:assert/strict";
import {EventEmitter} from "node:events";
import {createHash,randomUUID} from "node:crypto";
import {createBaileysDocumentTransport} from "../../../dist/api/baileys-document-transport.js";

const target="123456789012345@g.us",messageId="3EB0AABBCCDDEEFF0011";
const pdf=Buffer.from("%PDF-1.7\nfixture only");
function request(overrides={}){
 const jobId=randomUUID();
 return {jobId,target,pdf,sha256:createHash("sha256").update(pdf).digest("hex"),filename:"cierre-"+jobId+".pdf",signal:new AbortController().signal,...overrides};
}
function fixture({connected=true,send}={}){
 const ev=new EventEmitter(),calls=[];
 const key={id:messageId,remoteJid:target,fromMe:true};
 const socket={ev,async sendMessage(jid,content,options){
  calls.push({jid,content,options});
  return send?send({ev,key}):{key,status:2};
 }};
 const transport=createBaileysDocumentTransport({current:()=>({socket,connected,generateMessageId:()=>messageId})},30);
 return {ev,calls,key,transport};
}

test("disconnected, unauthorized recipient format and invalid document are never sent",async()=>{
 const down=fixture({connected:false});
 assert.deepEqual(await down.transport(request()),{outcome:"NOT_SENT"});
 assert.equal(down.calls.length,0);
 const f=fixture();
 for(const changes of [{target:"status@broadcast"},{target:"invalid"},{sha256:"0".repeat(64)},{filename:"../bad.pdf"}]){
  assert.deepEqual(await f.transport(request(changes)),{outcome:"NOT_SENT"});
 }
 const abort=new AbortController();abort.abort();
 assert.deepEqual(await f.transport(request({signal:abort.signal})),{outcome:"NOT_SENT"});
 assert.equal(f.calls.length,0);
});
test("PDF payload and generated message ID match Baileys contract; exact delivered ACK accepted",async()=>{
 const f=fixture({send:async({ev,key})=>{
  ev.emit("messages.update",[{key,update:{status:3}}]);
  return {key,status:2};
 }});
 const q=request();
 assert.deepEqual(await f.transport(q),{outcome:"DELIVERED",reference:messageId});
 assert.equal(f.calls.length,1);
 assert.equal(f.calls[0].jid,target);
 assert.deepEqual(f.calls[0].content,{document:pdf,mimetype:"application/pdf",fileName:q.filename});
 assert.deepEqual(f.calls[0].options,{messageId,mediaUploadTimeoutMs:8000});
 assert.equal(f.ev.listenerCount("messages.update"),0);
});
test("server ACK, unrelated receipt and wrong-direction receipt are uncertain",async()=>{
 const f=fixture({send:async({ev,key})=>{
  ev.emit("messages.update",[
   {key:{...key,id:"different"},update:{status:3}},
   {key:{...key,remoteJid:"123@s.whatsapp.net"},update:{status:3}},
   {key:{...key,fromMe:false},update:{status:4}},
   {key,update:{status:2}}
  ]);
  return {key,status:2};
 }});
 assert.deepEqual(await f.transport(request()),{outcome:"UNKNOWN"});
 assert.equal(f.ev.listenerCount("messages.update"),0);
});
test("delivery update after send resolves is accepted; no receipt is fabricated",async()=>{
 const f=fixture({send:async({ev,key})=>{
  setTimeout(()=>ev.emit("messages.update",[{key,update:{status:4}}]),5);
  return {key,status:2};
 }});
 assert.deepEqual(await f.transport(request()),{outcome:"DELIVERED",reference:messageId});
 const missing=fixture({send:async()=>undefined});
 assert.deepEqual(await missing.transport(request()),{outcome:"UNKNOWN"});
});
test("post-invocation exception and wrong returned key stay uncertain",async()=>{
 const f=fixture({send:async()=>{throw new Error("synthetic opaque transport failure");}});
 assert.deepEqual(await f.transport(request()),{outcome:"UNKNOWN"});
 assert.equal(f.calls.length,1);
 const wrong=fixture({send:async({key})=>({key:{...key,id:"wrong"},status:3})});
 assert.deepEqual(await wrong.transport(request()),{outcome:"UNKNOWN"});
});
test("abort while waiting for receipt quarantines outcome and removes listener",async()=>{
 const f=fixture();
 const c=new AbortController();
 const run=f.transport(request({signal:c.signal}));
 setTimeout(()=>c.abort(),5);
 assert.deepEqual(await run,{outcome:"UNKNOWN"});
 assert.equal(f.calls.length,1);
 assert.equal(f.ev.listenerCount("messages.update"),0);
});
