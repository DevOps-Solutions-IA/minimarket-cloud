import {randomUUID} from "node:crypto";
import {closeSync,constants,fsyncSync,lstatSync,openSync,writeSync} from "node:fs";
import {isAbsolute,join} from "node:path";
import type {Incident} from "./worker-incidents.js";
// Optional dedicated private volume. One append-only file per process; never re-open or truncate.
export class IncidentSpool {
 readonly path:string;
 private fd:number|undefined;
 constructor(directory:string){
  if(!isAbsolute(directory))throw Error("INCIDENT_SPOOL_DIRECTORY_INVALID");
  const st=lstatSync(directory),uid=process.getuid?.();
  if(!st.isDirectory()||st.isSymbolicLink()||(st.mode&0o077)!==0||uid===undefined||st.uid!==uid)throw Error("INCIDENT_SPOOL_DIRECTORY_INVALID");
  this.path=join(directory,"worker-"+randomUUID()+".jsonl");
  const dir=openSync(directory,constants.O_RDONLY|constants.O_DIRECTORY|constants.O_NOFOLLOW);
  try{
   this.fd=openSync(this.path,constants.O_WRONLY|constants.O_APPEND|constants.O_CREAT|constants.O_EXCL|constants.O_NOFOLLOW,0o600);
   fsyncSync(this.fd);fsyncSync(dir);
  }catch(e){this.close();throw e;}finally{closeSync(dir);}
 }
 append(e:Incident){
  if(this.fd===undefined)throw Error("INCIDENT_SPOOL_UNAVAILABLE");
  const {id,instanceId,worker,state,category,durationMs}=e;
  const line=Buffer.from(JSON.stringify({event:"worker_incident",id,instanceId,worker,state,category,durationMs})+"\n");
  try{
   let n=0;while(n<line.length){const count=writeSync(this.fd,line,n,line.length-n);if(count<1)throw Error("INCIDENT_SPOOL_WRITE_FAILED");n+=count;}
   fsyncSync(this.fd);
  }catch(e){this.close();throw e;} // never append after uncertain partial write
 }
 close(){if(this.fd!==undefined){const fd=this.fd;this.fd=undefined;closeSync(fd);}}
}
