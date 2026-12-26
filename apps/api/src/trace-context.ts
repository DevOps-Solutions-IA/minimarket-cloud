import {randomBytes} from "node:crypto";
const V00=/^00-([0-9a-f]{32})-([0-9a-f]{16})-[0-9a-f]{2}$/;
const nonzero=(s:string)=>!/^0+$/.test(s);
function identifier(bytes:number):string{
 let v:string; do {v=randomBytes(bytes).toString("hex");}while(!nonzero(v));return v;
}
// Incoming trace context is untrusted correlation metadata, never authentication.
export function traceContext(header:unknown){
 const match=typeof header==="string"&&header.length===55?V00.exec(header):null;
 const trace=match?.[1],parent=match?.[2];
 if(trace&&parent&&nonzero(trace)&&nonzero(parent))return {traceId:trace,spanId:identifier(8),parentSpanId:parent};
 return {traceId:identifier(16),spanId:identifier(8),parentSpanId:null};
}
