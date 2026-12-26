import {createHash} from "node:crypto";
import type {DocumentDispatch,DocumentTransport} from "./document-dispatch.js";

// Structural contract of the owner-selected Baileys 7.0.0-rc13 socket.
// The provisioner owns authentication, connection state, QR and private session data.
type Key={id?:string|null;remoteJid?:string|null;fromMe?:boolean|null};
type Update={key:Key;update:{status?:number|null}};
type Message={key:Key;status?:number|null};
export interface BaileysDocumentSocket {
 ev:{
  on(event:"messages.update",listener:(updates:Update[])=>void):void;
  off(event:"messages.update",listener:(updates:Update[])=>void):void;
 };
 sendMessage(jid:string,content:{document:Buffer;mimetype:"application/pdf";fileName:string},options:{messageId:string;mediaUploadTimeoutMs:number}):Promise<Message|undefined>;
}
export interface BaileysProvisioner {
 current():{socket:BaileysDocumentSocket;connected:boolean;generateMessageId:()=>string}|null;
}
type Result={outcome:"DELIVERED";reference:string}|{outcome:"NOT_SENT"}|{outcome:"UNKNOWN"};
// Exact provider acknowledgement only: SERVER_ACK=2 is not delivery.
const delivered=(status:unknown)=>status===3||status===4||status===5;
const allowedJid=/^(?:[0-9]{1,25}@(s\.whatsapp\.net|lid)|[0-9]{1,25}(?:-[0-9]{1,25})?@g\.us)$/;
const validId=/^[A-Za-z0-9_-]{8,80}$/;
const pdfName=/^cierre-[a-f0-9-]{36}\.pdf$/;

export function createBaileysDocumentTransport(provisioner:BaileysProvisioner,receiptTimeoutMs=4000):DocumentTransport {
 if(!Number.isInteger(receiptTimeoutMs)||receiptTimeoutMs<10||receiptTimeoutMs>15000)throw new Error("Invalid receipt timeout");
 return async (req:DocumentDispatch):Promise<Result>=>{
  // Everything before sendMessage is a definite non-send. Never infer that from a throw after invocation.
  if(req.signal.aborted||!allowedJid.test(req.target)||!pdfName.test(req.filename)||req.pdf.length<5||req.pdf.length>16*1024*1024)return {outcome:"NOT_SENT"};
  const pdf=Buffer.from(req.pdf);
  if(pdf.subarray(0,5).toString()!=="%PDF-"||createHash("sha256").update(pdf).digest("hex")!==req.sha256)return {outcome:"NOT_SENT"};
  let active:ReturnType<BaileysProvisioner["current"]>,messageId:string;
  try{
   active=provisioner.current();
   if(!active?.connected)return {outcome:"NOT_SENT"};
   messageId=active.generateMessageId();
   if(!validId.test(messageId))return {outcome:"NOT_SENT"};
  }catch{return {outcome:"NOT_SENT"};}
  const sock=active.socket;
  const matches=(key:Key)=>key.fromMe===true&&key.id===messageId&&key.remoteJid===req.target;
  let observed=false,signalReceipt:()=>void=()=>{};
  const receipt=new Promise<void>(resolve=>{signalReceipt=resolve;});
  const listener=(updates:Update[])=>{
   if(!Array.isArray(updates))return;
   for(const item of updates){
    if(item?.key&&item?.update&&matches(item.key)&&delivered(item.update.status)){observed=true;signalReceipt();}
   }
  };
  try{sock.ev.on("messages.update",listener);}catch{return {outcome:"NOT_SENT"};}
  try{
   if(req.signal.aborted)return {outcome:"NOT_SENT"};
   let sent:Message|undefined;
   try{
    sent=await sock.sendMessage(req.target,{document:pdf,mimetype:"application/pdf",fileName:req.filename},{messageId,mediaUploadTimeoutMs:8000});
   }catch{return {outcome:"UNKNOWN"};}
   if(req.signal.aborted||!sent?.key||!matches(sent.key))return {outcome:"UNKNOWN"};
   if(delivered(sent.status)||observed)return {outcome:"DELIVERED",reference:messageId};
   let timer:ReturnType<typeof setTimeout>|undefined;
   let abort:()=>void=()=>{};
   try{
    const stop=new Promise<void>(resolve=>{
     abort=resolve;req.signal.addEventListener("abort",abort,{once:true});
     timer=setTimeout(resolve,receiptTimeoutMs);
     if(req.signal.aborted)resolve();
    });
    await Promise.race([receipt,stop]);
    return observed&&!req.signal.aborted?{outcome:"DELIVERED",reference:messageId}:{outcome:"UNKNOWN"};
   }finally{
    if(timer)clearTimeout(timer);
    req.signal.removeEventListener("abort",abort);
   }
  }finally{
   sock.ev.off("messages.update",listener);
  }
 };
}
