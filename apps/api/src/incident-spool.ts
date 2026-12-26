import {createHash,randomUUID,type Hash} from "node:crypto";
import {closeSync,constants,fsyncSync,lstatSync,openSync,writeSync,linkSync,unlinkSync} from "node:fs";
import {isAbsolute,join,basename} from "node:path";
import type {Incident} from "./worker-incidents.js";

const DEFAULT_LIMIT=4*1024*1024;
function writeAll(fd:number,buffer:Buffer){
 let n=0;while(n<buffer.length){const count=writeSync(fd,buffer,n,buffer.length-n);if(count<1)throw Error("INCIDENT_SPOOL_WRITE_FAILED");n+=count;}
}
// Optional dedicated private volume. Closed segments get a hash seal; no deletion,
// no re-opening old segments, and no seal on an uncertain write or abrupt death.
export class IncidentSpool {
 private fd:number|undefined;
 private currentPath="";
 private bytes=0;
 private events=0;
 private hash:Hash=createHash("sha256");
 get path(){return this.currentPath;}
 constructor(private readonly directory:string,private readonly maxBytes=DEFAULT_LIMIT){
  if(!Number.isInteger(maxBytes)||maxBytes<1024||maxBytes>64*1024*1024)throw Error("INCIDENT_SPOOL_LIMIT_INVALID");
  this.openNext();
 }
 private openDirectory(){
  if(!isAbsolute(this.directory))throw Error("INCIDENT_SPOOL_DIRECTORY_INVALID");
  const st=lstatSync(this.directory),uid=process.getuid?.();
  if(!st.isDirectory()||st.isSymbolicLink()||(st.mode&0o077)!==0||uid===undefined||st.uid!==uid)throw Error("INCIDENT_SPOOL_DIRECTORY_INVALID");
  return openSync(this.directory,constants.O_RDONLY|constants.O_DIRECTORY|constants.O_NOFOLLOW);
 }
 private openNext(){
  const dir=this.openDirectory();
  this.currentPath=join(this.directory,"worker-"+randomUUID()+".jsonl");
  this.bytes=0;this.events=0;this.hash=createHash("sha256");
  try{
   this.fd=openSync(this.path,constants.O_WRONLY|constants.O_APPEND|constants.O_CREAT|constants.O_EXCL|constants.O_NOFOLLOW,0o600);
   fsyncSync(this.fd);fsyncSync(dir);
  }catch(e){this.abort();throw e;}finally{closeSync(dir);}
 }
 append(e:Incident){
  if(this.fd===undefined)throw Error("INCIDENT_SPOOL_UNAVAILABLE");
  const {id,instanceId,worker,state,category,durationMs}=e;
  const line=Buffer.from(JSON.stringify({event:"worker_incident",id,instanceId,worker,state,category,durationMs})+"\n");
  if(line.length>this.maxBytes)throw Error("INCIDENT_SPOOL_EVENT_LIMIT");
  try{
   if(this.bytes+line.length>this.maxBytes){this.close();this.openNext();}
   if(this.fd===undefined)throw Error("INCIDENT_SPOOL_UNAVAILABLE");
   writeAll(this.fd,line);fsyncSync(this.fd);
   this.hash.update(line);this.bytes+=line.length;this.events++;
  }catch(e){this.abort();throw e;}
 }
 private abort(){if(this.fd!==undefined){const fd=this.fd;this.fd=undefined;closeSync(fd);}}
 close(){
  if(this.fd===undefined)return;
  const fd=this.fd;this.fd=undefined;
  try{fsyncSync(fd);}finally{closeSync(fd);}
  const seal=Buffer.from(JSON.stringify({version:1,segment:basename(this.currentPath),bytes:this.bytes,events:this.events,sha256:this.hash.digest("hex")})+"\n");
  const dir=this.openDirectory(),temp=this.currentPath+".seal-"+randomUUID()+".tmp",target=this.currentPath+".seal.json";
  try{
   const marker=openSync(temp,constants.O_WRONLY|constants.O_CREAT|constants.O_EXCL|constants.O_NOFOLLOW,0o600);
   try{writeAll(marker,seal);fsyncSync(marker);}finally{closeSync(marker);}
   linkSync(temp,target); // never overwrite an existing marker
   fsyncSync(dir);
   unlinkSync(temp);fsyncSync(dir);
  }finally{closeSync(dir);}
 }
}
