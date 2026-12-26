#!/usr/bin/env bash
# Generate an application-scope CycloneDX inventory from the exact local image.
set -euo pipefail
umask 077
test "$#" -eq 2 || { echo "usage: capture-image.sh IMAGE NEW_OUTPUT_DIR" >&2; exit 2; }
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
image="$(docker image inspect "$1" --format '{{.Id}}')"
[[ "$image" =~ ^sha256:[a-f0-9]{64}$ ]]
out="$2"
mkdir "$out"
out="$(realpath "$out")"
export SBOM_SOURCE_SHA="$(git rev-parse HEAD)"
export SBOM_LOCK_SHA="$(sha256sum pnpm-lock.yaml | cut -d' ' -f1)"
test -z "$(git status --porcelain --untracked-files=normal)"
capture(){
 docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --pids-limit 64 --memory 256m --cpus 1 \
  --entrypoint node -v "$root/tools/supply-chain/sbom.mjs:/tmp/minimarket-sbom.mjs:ro" \
  -e SBOM_SOURCE_SHA -e SBOM_LOCK_SHA "$image" /tmp/minimarket-sbom.mjs /app
}
capture >"$out/application.cdx.json"
capture >"$out/application-repeat.cdx.json"
cmp "$out/application.cdx.json" "$out/application-repeat.cdx.json"
docker image inspect "$image" --format '{{json .RootFS.Layers}}' >"$out/layers.json"
python3 - "$out" "$image" "$SBOM_SOURCE_SHA" "$SBOM_LOCK_SHA" <<'PY'
import hashlib,json,sys
from pathlib import Path
out=Path(sys.argv[1]);image,commit,lock=sys.argv[2:]
bom=json.loads((out/'application.cdx.json').read_text())
refs={c['bom-ref'] for c in bom['components']}|{'application'}
assert refs=={d['ref'] for d in bom['dependencies']}
assert all(set(d['dependsOn'])<=refs for d in bom['dependencies'])
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
m={'image_config_id':image,'source_commit':commit,'lock_sha256':lock,'application_components':len(bom['components']),'edges':sum(len(d['dependsOn']) for d in bom['dependencies']),'application_sbom_sha256':sha(out/'application.cdx.json'),'layer_list_sha256':sha(out/'layers.json'),'deterministic_inventory':True,'scope':'Actual local image reachable Node production packages; not OS/native-binary SBOM, signature, registry digest or reproducible image proof.'}
(out/'provenance.json').write_text(json.dumps(m,indent=2)+'\n')
print(json.dumps(m))
PY
(cd "$out" && sha256sum application.cdx.json application-repeat.cdx.json layers.json provenance.json > SHA256SUMS && sha256sum -c SHA256SUMS)
