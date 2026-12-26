import {readFileSync,writeFileSync} from "node:fs";
import {openApi} from "../dist/api/contracts.js";
const target=new URL("../docs/api/openapi.v1.json",import.meta.url);
const expected=JSON.stringify(openApi(),null,2)+"\n";
if(process.argv.includes("--write"))writeFileSync(target,expected);
else if(readFileSync(target,"utf8")!==expected){console.error("OpenAPI drift: regenerate and review contract");process.exitCode=1;}
else console.log("PASS OpenAPI snapshot equals current runtime contract");
