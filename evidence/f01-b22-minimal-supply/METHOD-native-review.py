import collections,hashlib,json,pathlib,posixpath,re,subprocess,sys,tarfile,tempfile
out=pathlib.Path(sys.argv[1]);image=sys.argv[2]
def norm(p):return posixpath.normpath('/'+p.lstrip('/'))
files={};links={};hard={};elf={};cache={};md5records={}
with tempfile.TemporaryDirectory(dir=out) as tmp:
 with tarfile.open(fileobj=sys.stdin.buffer,mode='r|*') as t:
  for m in t:
   name=norm(m.name.removeprefix('./'))
   if m.issym():links[name]=m.linkname;continue
   if m.islnk():hard[name]=norm(m.linkname.removeprefix('./'));continue
   if not m.isfile():continue
   if name in files:raise ValueError('duplicate regular file '+name)
   f=t.extractfile(m);first=f.read(4);h=hashlib.sha256(first);mh=hashlib.md5(first,usedforsecurity=False);native=first==b'\x7fELF'
   fp=pathlib.Path(tmp)/'elf';ofile=fp.open('wb') if native else None
   if ofile:ofile.write(first)
   pkgmd5=name.startswith('/var/lib/dpkg/status.d/') and name.endswith('.md5sums')
   raw=bytearray(first) if pkgmd5 else None
   while b:=f.read(1024*1024):
    h.update(b);mh.update(b)
    if ofile:ofile.write(b)
    if raw is not None:raw.extend(b)
   sha=h.hexdigest();files[name]={'size':m.size,'sha256':sha,'md5':mh.hexdigest()}
   if raw is not None:md5records[name]=raw.decode('utf-8')
   if ofile:
    ofile.close()
    if sha not in cache:
     rr=subprocess.run(['readelf','-W','-h','-l','-d',str(fp)],check=True,capture_output=True,text=True,timeout=20).stdout
     machine=re.search(r'^\s*Machine:\s*(.*)$',rr,re.M)
     if not machine:raise ValueError('ELF machine missing')
     interp=re.search(r'Requesting program interpreter: ([^\]]+)\]',rr)
     rpaths=re.findall(r'\((?:RPATH|RUNPATH)\).*?\[(.*?)\]',rr)
     needed=re.findall(r'\(NEEDED\).*?\[(.*?)\]',rr)
     soname=re.search(r'\(SONAME\).*?\[(.*?)\]',rr)
     cache[sha]={'machine':machine.group(1),'interpreter':interp.group(1) if interp else None,'needed':needed,'rpaths':rpaths,'soname':soname.group(1) if soname else None}
    elf[name]={'sha256':sha,**cache[sha]};fp.unlink()
def resolve(p):
 p=norm(p)
 for i in range(64):
  parts=p.strip('/').split('/');changed=False
  for n in range(1,len(parts)+1):
   k='/'+('/'.join(parts[:n]))
   if k in links or k in hard:
    val=hard[k] if k in hard else links[k]
    prefix=val if val.startswith('/') else posixpath.join(posixpath.dirname(k),val)
    p=norm(posixpath.join(prefix,*parts[n:]));changed=True;break
  if not changed:return p if p in files else None
 raise ValueError('link cycle '+p)
for path in hard:
 dest=resolve(path)
 if dest in elf:elf[path]=elf[dest].copy()
defaults=['/lib/x86_64-linux-gnu','/usr/lib/x86_64-linux-gnu','/lib64','/usr/lib64','/lib','/usr/lib','/usr/local/lib']
edges=[];missing=[];machines=collections.Counter()
for path,e in sorted(elf.items()):
 machines[e['machine']]+=1
 if 'X86-64' not in e['machine']:continue
 origin=posixpath.dirname(path);dirs=[]
 for rp in e['rpaths']:
  for item in rp.split(':'):
   item=item.replace('${ORIGIN}',origin).replace('$ORIGIN',origin)
   if item.startswith('/') and '$' not in item:dirs.append(norm(item))
   else:missing.append({'file':path,'kind':'nonstandard_rpath','target':item})
 if e['interpreter']:
  d=resolve(e['interpreter']);record={'file':path,'kind':'interpreter','target':e['interpreter'],'resolved':d}
  if d not in elf:missing.append(record)
  else:edges.append(record)
 for need in e['needed']:
  choices=[need] if need.startswith('/') else [posixpath.join(d,need) for d in dirs+defaults]
  dest=None
  for choice in choices:
   d=resolve(choice)
   if d in elf:dest=d;break
  record={'file':path,'kind':'needed','target':need,'resolved':dest}
  if dest is None:missing.append(record)
  else:edges.append(record)
package_matches=0;package_absent=0;package_mismatch=[];package_covered=set()
for name,raw in md5records.items():
 for line in raw.splitlines():
  if not line.strip():continue
  m=re.fullmatch(r'([0-9a-f]{32})\s+(.+)',line)
  if not m:raise ValueError('invalid md5 metadata file '+name)
  path=norm(m.group(2));dest=resolve(path)
  if dest is None:package_absent+=1;continue
  if files[dest]['md5']==m.group(1):package_matches+=1;package_covered.add(dest)
  else:package_mismatch.append({'metadata':name,'path':path})
full={'image_config':image,'files':{k:{'sha256':v['sha256'],'size':v['size']} for k,v in sorted(files.items())},'symlinks':dict(sorted(links.items())),'hardlinks':dict(sorted(hard.items()))}
raw=json.dumps(full,sort_keys=True,separators=(',',':')).encode()
(out/'filesystem.sha256.json').write_bytes(raw+b'\n')
details={'image_config':image,'elf':elf,'edges':edges,'unresolved':missing,'package_md5_mismatches':package_mismatch}
(out/'native-dependencies.json').write_text(json.dumps(details,sort_keys=True,indent=2)+'\n')
s={'image_config':image,'regular_files':len(files),'non_elf_regular_files':sum(name not in elf for name in files),'symlinks':len(links),'hardlinks':len(hard),'elf_paths':len(elf),'unique_elf_hashes':len(cache),'machines':dict(machines),'resolved_static_edges':len(edges),'unresolved_static_edges':len(missing),'package_md5_records':len(md5records),'package_md5_matches':package_matches,'package_md5_absent_from_curated_image':package_absent,'package_md5_mismatches':len(package_mismatch),'package_covered_present_regular_files':len(package_covered),'app_regular_files':sum(p.startswith('/app/') for p in files),'filesystem_manifest_sha256':hashlib.sha256((out/'filesystem.sha256.json').read_bytes()).hexdigest(),'dependency_manifest_sha256':hashlib.sha256((out/'native-dependencies.json').read_bytes()).hexdigest(),'scope':'Static ELF DT_NEEDED/PT_INTERP and ordinary RPATH resolution only, not all dlopen/runtime lookup or complete package provenance. Package MD5 is consistency metadata, not independent cryptographic provenance. Non-ELF and all regular files hashed from exact exported image.'}
(out/'summary.json').write_text(json.dumps(s,indent=2)+'\n');print(json.dumps(s))
