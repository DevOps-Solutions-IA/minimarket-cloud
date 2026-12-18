#!/usr/bin/env bash
# No runtime execution, host mounts, registry publication or scanner credentials.
set -euo pipefail
umask 077
test "$#" -eq 2 || { echo "usage: capture-os-native.sh IMAGE NEW_OUTPUT_DIR" >&2; exit 2; }
root="$(cd "$(dirname "$0")/../.." && pwd)"
image="$(docker image inspect "$1" --format '{{.Id}}')"
[[ "$image" =~ ^sha256:[a-f0-9]{64}$ ]]
mkdir "$2"; out="$(realpath "$2")"
cid="$(docker create --network none --label project=minimarket-cloud "$image")"
trap 'docker rm "$cid" >/dev/null' EXIT
capture(){ docker export "$cid" | python3 "$root/tools/supply-chain/os-native.py" "$image"; }
capture >"$out/os-native.cdx.json"
capture >"$out/os-native-repeat.cdx.json"
cmp "$out/os-native.cdx.json" "$out/os-native-repeat.cdx.json"
python3 - "$out" <<'PY'
import json,sys,hashlib
from pathlib import Path
p=Path(sys.argv[1]);f=p/'os-native.cdx.json';d=json.loads(f.read_text());c=d['components']
m={'image_config_id':d['metadata']['component']['version'],'os_packages':sum(x['type']=='library' for x in c),'native_elf_paths':sum(x['type']=='file' for x in c),'sha256':hashlib.sha256(f.read_bytes()).hexdigest(),'deterministic_inventory':True,'scope':d['metadata']['properties'][0]['value']}
(p/'summary.json').write_text(json.dumps(m,indent=2)+'\n');print(json.dumps(m))
PY
(cd "$out" && sha256sum os-native.cdx.json os-native-repeat.cdx.json summary.json > SHA256SUMS && sha256sum -c SHA256SUMS)
