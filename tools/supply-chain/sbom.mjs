// CycloneDX application dependency inventory from actual installed production packages.
// Does not inventory the OS, native binaries, global tools or prove artifact reproducibility.
import {createHash} from "node:crypto";
import {readFileSync,realpathSync,existsSync} from "node:fs";
import {resolve,dirname,relative,sep,basename,join} from "node:path";
import {pathToFileURL} from "node:url";
const sha=x=>createHash("sha256").update(x).digest("hex");
const cmp=(a,b)=>a<b?-1:a>b?1:0;
function manifest(path){
 const raw=readFileSync(join(path,"package.json"));
 const data=JSON.parse(raw.toString("utf8"));
 if(typeof data.name!=="string"||!/^(@[a-zA-Z0-9._-]+\/)?[a-zA-Z0-9._-]+$/.test(data.name)||typeof data.version!=="string"||!/^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][a-zA-Z0-9.+-]+)?$/.test(data.version))throw Error("Invalid package identity");
 return {data,digest:sha(raw)};
}
export function buildBom(root,{sourceSha,lockSha}){
 if(!/^[a-f0-9]{40}$/.test(sourceSha??"")||!/^[a-f0-9]{64}$/.test(lockSha??""))throw Error("Exact source and lockfile digests required");
 root=realpathSync(root);
 const modules=realpathSync(join(root,"node_modules"));
 const components=new Map(),edges=new Map(),seen=new Map(),missing=new Set();
 function locate(dir,name){
  if(!/^(@[a-zA-Z0-9._-]+\/)?[a-zA-Z0-9._-]+$/.test(name)||name.split("/").some(x=>x==="."||x===".."))throw Error("Invalid dependency name");
  for(let p=dir;;p=dirname(p)){
   if(basename(p)!=="node_modules"){
    const candidate=join(p,"node_modules",name);
    if(existsSync(join(candidate,"package.json"))){
     const r=realpathSync(candidate);
     if(!r.startsWith(modules+sep))throw Error("Package outside project node_modules");
     return r;
    }
   }
   if(p===root||dirname(p)===p)break;
  }
  return null;
 }
 function walk(dir,isRoot=false){
  if(seen.has(dir))return seen.get(dir);
  const {data,digest}=manifest(dir);
  const ref=isRoot?"application":("npm:"+data.name+"@"+data.version+"#"+sha(relative(root,dir)).slice(0,24));
  seen.set(dir,ref);
  const item={type:isRoot?"application":"library","bom-ref":ref,name:data.name,version:data.version,purl:"pkg:npm/"+data.name.split("/").map(encodeURIComponent).join("/")+"@"+encodeURIComponent(data.version),properties:[{name:"minimarket:packageJsonSha256",value:digest}]};
  if(!isRoot)components.set(ref,item);
  edges.set(ref,new Set());
  const optional={...data.optionalDependencies};
  const dependencies={...data.dependencies,...optional};
  if(!isRoot)for(const name of Object.keys(data.peerDependencies??{}))if(!(name in dependencies))dependencies[name]=data.peerDependencies[name];
  for(const name of Object.keys(dependencies).sort(cmp)){
   const resolved=locate(dir,name);
   if(!resolved){
    if(Object.hasOwn(optional,name)||(!isRoot&&data.peerDependenciesMeta?.[name]?.optional===true)){missing.add(data.name+"@"+data.version+":"+name);continue;}
    throw Error("Required dependency not installed: "+data.name+" -> "+name);
   }
   edges.get(ref).add(walk(resolved));
  }
  return ref;
 }
 walk(root,true);
 const {data,digest}=manifest(root);
 return {bomFormat:"CycloneDX",specVersion:"1.6",version:1,metadata:{component:{type:"application","bom-ref":"application",name:data.name,version:data.version,properties:[{name:"minimarket:sourceCommit",value:sourceSha},{name:"minimarket:pnpmLockSha256",value:lockSha},{name:"minimarket:packageJsonSha256",value:digest},{name:"minimarket:scope",value:"Installed reachable Node production package instances only; excludes OS, global tools, native binary inventory and signatures"}]},properties:[{name:"minimarket:missingOptionalDependencies",value:JSON.stringify([...missing].sort(cmp))}]},components:[...components.values()].sort((a,b)=>cmp(a["bom-ref"],b["bom-ref"])),dependencies:[...edges].sort((a,b)=>cmp(a[0],b[0])).map(([ref,refs])=>({ref,dependsOn:[...refs].sort(cmp)}))};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
 const result=buildBom(process.argv[2]??".",{sourceSha:process.env.SBOM_SOURCE_SHA,lockSha:process.env.SBOM_LOCK_SHA});
 console.log(JSON.stringify(result,null,2));
}
