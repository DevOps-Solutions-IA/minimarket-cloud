import test from "node:test";
import assert from "node:assert/strict";
import {mkdtempSync,mkdirSync,writeFileSync,rmSync,symlinkSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {buildBom} from "./sbom.mjs";
const evidence={sourceSha:"a".repeat(40),lockSha:"b".repeat(64)};
function fixture(fn){
 const root=mkdtempSync(join(tmpdir(),"minimarket-bom-"));
 function pkg(p,data){mkdirSync(join(root,p),{recursive:true});writeFileSync(join(root,p,"package.json"),JSON.stringify(data));}
 try{
  pkg(".",{name:"test-app",version:"1.0.0",dependencies:{a:"1"},devDependencies:{dev:"1"}});
  pkg("node_modules/a",{name:"a",version:"1.0.0",dependencies:{b:"1"},optionalDependencies:{missing:"1"}});
  pkg("node_modules/b",{name:"b",version:"1.0.0",dependencies:{a:"1"}});
  pkg("node_modules/dev",{name:"dev",version:"1.0.0"});
  fn(root,pkg);
 }finally{rmSync(root,{recursive:true,force:true});}
}
test("deterministic complete reachable graph with cycle and no dev-only dependency",()=>fixture(root=>{
 const b=buildBom(root,evidence);assert.deepEqual(b,buildBom(root,evidence));assert.equal(b.components.length,2);
 assert.deepEqual(b.components.map(c=>c.name),["a","b"]);assert.equal(b.dependencies.length,3);
 assert.match(b.metadata.properties[0].value,/missing/);
 const refs=new Set(b.dependencies.map(x=>x.ref));assert.ok(b.dependencies.every(x=>x.dependsOn.every(r=>refs.has(r))));
}));
test("required missing dependency fails closed",()=>fixture((root,pkg)=>{
 pkg("node_modules/b",{name:"b",version:"1.0.0",dependencies:{absent:"1"}});
 assert.throws(()=>buildBom(root,evidence),/Required dependency not installed/);
}));
test("requires exact provenance inputs",()=>fixture(root=>assert.throws(()=>buildBom(root,{sourceSha:"abc",lockSha:"def"}),/digests required/)));
test("rejects external package symlink",()=>fixture((root,pkg)=>{
 pkg("node_modules/b",{name:"b",version:"1.0.0",dependencies:{outside:"1"}});
 mkdirSync(join(root,"external"));writeFileSync(join(root,"external/package.json"),'{"name":"outside","version":"1.0.0"}');
 symlinkSync(join(root,"external"),join(root,"node_modules/outside"),"dir");
 assert.throws(()=>buildBom(root,evidence),/outside project/);
}));
