#!/usr/bin/env bash
# Verify upstream identity of the exact pinned runtime base; never sign or publish.
set -euo pipefail
umask 077
test "$#" -eq 1
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
base='gcr.io/distroless/nodejs22-debian13@sha256:c9dc1b97b3c2bf6cc2186429f2f074e6f3e47d44aca76a96bee6850e1beaf684'
cosign='ghcr.io/sigstore/cosign/cosign@sha256:3db384ac964445d8fc521d9284d7a59e2c54796870b9eaa69ea4cff7d06a4ff2'
config='sha256:0de63954009d9b983894f632c1e41da47e215c812df9a04ee74a66961c9bc498'
test "$(grep -Fxc "FROM $base AS runtime" infra/api/Dockerfile)" = 1
mkdir "$1"; out="$(realpath "$1")"
docker pull --platform linux/amd64 "$cosign" > "$out/pull.log" 2>&1
test "$(docker image inspect "$cosign" --format '{{.Id}}')" = "$config"
docker run --rm --pull=never --read-only --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 -e HOME=/tmp -e TUF_ROOT=/tmp/tuf "$cosign" verify --certificate-oidc-issuer https://accounts.google.com --certificate-identity keyless@distroless.iam.gserviceaccount.com "$base" > "$out/verification.json" 2> "$out/verification.log"
python3 - "$out" "$base" "$cosign" "$config" <<'PY'
import hashlib,json,sys
from pathlib import Path
p=Path(sys.argv[1]);base,tool,config=sys.argv[2:]
s=json.loads((p/"verification.json").read_text())
assert s and all(v["critical"]["image"]["docker-manifest-digest"]==base.split("@")[1] and v["critical"]["identity"]["docker-reference"]==base.split("@")[0] for v in s)
r={"base":base,"verifier":tool,"verifier_config":config,"certificate_identity":"keyless@distroless.iam.gserviceaccount.com","certificate_oidc_issuer":"https://accounts.google.com","signatures_verified":len(s),"verification_sha256":hashlib.sha256((p/"verification.json").read_bytes()).hexdigest(),"decision":"PASS","scope":"Upstream runtime base only; not application image signature."}
(p/"summary.json").write_text(json.dumps(r,indent=2)+"\n");print(json.dumps(r))
PY
