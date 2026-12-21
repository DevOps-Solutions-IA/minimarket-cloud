import {createHash,randomBytes,randomUUID} from "node:crypto";
import {constants,openSync,closeSync,fstatSync,fsyncSync,writeFileSync,readFileSync,lstatSync,realpathSync} from "node:fs";
import {dirname,isAbsolute,resolve} from "node:path";

const UUID=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TOKEN=/^[A-Za-z0-9_-]{43}$/;
const digest=proof=>createHash("sha256").update("minimarket-terminal-v1:"+proof,"ascii").digest("hex");
function privateParent(path){
  if(process.platform!=="linux"||!isAbsolute(path)||resolve(path)!==path||typeof process.getuid!=="function")throw new Error("TERMINAL_PRIVATE_STORAGE_UNSUPPORTED");
  const parent=dirname(resolve(path)),st=lstatSync(parent);
  if(!st.isDirectory()||st.uid!==process.getuid()||(st.mode&0o077)!==0||realpathSync(parent)!==parent)throw new Error("TERMINAL_PRIVATE_DIRECTORY_REQUIRED");
  return parent;
}
function privateFile(fd){
  const st=fstatSync(fd);
  if(!st.isFile()||st.uid!==process.getuid()||(st.mode&0o077)!==0||st.nlink!==1||st.size>4096)throw new Error("TERMINAL_PRIVATE_FILE_REQUIRED");
}
/** Creates a new private credential file. The returned enrollment contains only public metadata and the hash. */
export function createTerminalEnrollment(path,terminalId){
  if(!UUID.test(terminalId))throw new Error("TERMINAL_SCOPE_INVALID");
  const parent=privateParent(path),enrollmentId=randomUUID(),proof=randomBytes(32).toString("base64url");
  const fd=openSync(path,constants.O_CREAT|constants.O_EXCL|constants.O_WRONLY|constants.O_NOFOLLOW,0o600);
  try{privateFile(fd);writeFileSync(fd,JSON.stringify({version:1,terminalId,enrollmentId,proof}),"utf8");fsyncSync(fd);}finally{closeSync(fd);}
  const dir=openSync(parent,constants.O_RDONLY|constants.O_DIRECTORY|constants.O_NOFOLLOW);
  try{fsyncSync(dir);}finally{closeSync(dir);}
  return {terminalId,enrollmentId,credentialHash:digest(proof)};
}
/** Use only over an authenticated TLS transport to the configured API origin. Never log the returned header. */
export function terminalProofHeader(path,{terminalId,enrollmentId}){
  if(!UUID.test(terminalId)||!UUID.test(enrollmentId))throw new Error("TERMINAL_SCOPE_INVALID");
  privateParent(path);
  const fd=openSync(path,constants.O_RDONLY|constants.O_NOFOLLOW);
  try{
    privateFile(fd);
    const v=JSON.parse(readFileSync(fd,"utf8"));
    if(v.version!==1||v.terminalId!==terminalId||v.enrollmentId!==enrollmentId||typeof v.proof!=="string"||!TOKEN.test(v.proof)||Object.keys(v).length!==4)throw new Error("TERMINAL_SCOPE_INVALID");
    return {"x-terminal-proof":v.proof};
  }finally{closeSync(fd);}
}
