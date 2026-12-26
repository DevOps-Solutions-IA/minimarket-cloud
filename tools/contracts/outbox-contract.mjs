// Versioned contract of the two SQL-produced commercial outbox events.
// No runtime consumer or provider delivery is claimed by this schema.
import {z} from "zod";
import {readFileSync,writeFileSync} from "node:fs";
import {fileURLToPath} from "node:url";
import {resolve} from "node:path";

const uuid=z.uuid(), unsigned=z.string().regex(/^(0|[1-9][0-9]*)$/), signed=z.string().regex(/^(0|-?[1-9][0-9]*)$/);
export const outboxSchemas=Object.freeze({
 "cash.shift.closed.v1":z.strictObject({
  shift_id:uuid,expected_minor:signed,counted_minor:unsigned,difference_minor:signed,
  closed_at:z.iso.datetime({offset:true})
 }),
 "cash.day.report.captured.v1":z.strictObject({
  reportKind:z.literal("DAY"),closureId:uuid,day:z.iso.date()
 })
});
export function validateOutboxEvent(row){
 if(!Object.hasOwn(outboxSchemas,row.event_type))throw new Error("UNDECLARED_OUTBOX_EVENT");
 const payload=outboxSchemas[row.event_type].parse(row.payload);
 const aggregate=uuid.parse(row.aggregate_id);
 if((row.event_type==="cash.shift.closed.v1"?payload.shift_id:payload.closureId)!==aggregate)throw new Error("OUTBOX_AGGREGATE_MISMATCH");
 return payload;
}
const target=new URL("../../docs/api/outbox.v1.json",import.meta.url);
const document=()=>JSON.stringify({version:1,scope:"Versioned SQL commercial outbox payloads; provider dispatch is a separate gate.",events:Object.fromEntries(Object.entries(outboxSchemas).map(([name,schema])=>[name,z.toJSONSchema(schema,{target:"draft-2020-12"})]))},null,2)+"\n";
if(process.argv[1]&&resolve(process.argv[1])===fileURLToPath(import.meta.url)){
 const expected=document();
 if(process.argv.includes("--write"))writeFileSync(target,expected);
 else if(readFileSync(target,"utf8")!==expected){console.error("Versioned outbox contract drift");process.exitCode=1;}
 else console.log("PASS versioned outbox contract snapshot");
}
