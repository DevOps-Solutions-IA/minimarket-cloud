# B22 application supply-chain evidence

Run the locked API image build from a clean commit and then:
```sh
docker build --pull=false -t minimarket-cloud:lab-runtime-001 -f infra/api/Dockerfile .
bash tools/supply-chain/capture-image.sh minimarket-cloud:lab-runtime-001 /absolute/new/private/directory
```

Capture resolves the image to an immutable local image config ID, inventories actual reachable installed Node production package instances inside a network-none, read-only container, records dependency edges, immutable package-manifest SHA-256s and lockfile/commit, repeats the inventory byte-for-byte, and validates graph references and manifests. Optional absent dependencies are disclosed. It fails on missing required dependencies and package paths escaping the project. The caller must build the image from the declared clean source commit; the script alone does not authenticate source-to-image provenance. CI runs immediately after its exact checkout/build and retains the report as an artifact.

Scope is application packages, not the OS, native binaries, global tools or complete OCI image SBOM. The local image config ID and RootFS layer list are not a signed registry manifest digest. No image publication, signing or reproducible binary/image proof is claimed. Those remain separate B22 acceptance gates, as do scanner and independent review.

## OS and native file inventory
`bash tools/supply-chain/capture-os-native.sh IMAGE NEW_OUTPUT_DIRECTORY` exports the final root filesystem of an isolated never-started container twice. It uses no mounted host paths, runs no code from the image, parses installed Debian dpkg status and hashes ELF files and hard-linked aliases without extraction. The deterministic CycloneDX inventory complements the application dependency graph; it does not establish native dependency edges, vulnerability status, complete non-ELF package provenance, image reproducibility or signatures. CI retains it alongside the application SBOM. Use the exact immutable image ID.

## Reproducible OCI release candidate (local)
Use a dedicated docker-container BuildKit builder pinned to the verified digest rather than the default Docker exporter (which retained varying parent directory mtimes). Build twice using the candidate commit timestamp as `SOURCE_DATE_EPOCH`, `--no-cache --pull=false --platform linux/amd64 --provenance=false --sbom=false --output type=oci,dest=<new-private-archive>,rewrite-timestamp=true`. Compare manifest, config, all layer blob SHA-256s and archive hash, with no registry publication. The false provenance/SBOM flags are solely to compare deterministic content; actual release attestations and SBOM are mandatory at admission. See evidence/f01-image-admission/repro-8d32277.json. The official CI separately checks the PR merge tree and retains actual image SBOM. Exact OCI runtime acceptance and signing remain open.

## Exact local OCI runtime admission

```sh
python3 tools/supply-chain/test_oci_admission.py
python3 tools/supply-chain/oci_admission.py admit /private/image.oci.tar --manifest sha256:<expected-manifest> --output /private/new-admission.json
```

The verifier accepts one uncompressed OCI tar for linux/amd64 and gzip layers. It rejects duplicate, linked, unexpected, unreferenced or altered archive members, checks every descriptor and compressed digest, and independently decompresses each layer to verify its config diff ID. An ephemeral read-only loopback HTTP registry serves only the verified manifest and blobs by digest. Docker pulls by exact digest; the tool checks the runtime config ID, platform, digest reference and ordered RootFS diff IDs. No daemon configuration change, tar extraction, tag substitution, external publishing or signing. Local HTTP is restricted to loopback and is not an approved registry transport for production. The CI integration now inventories and tests the admitted OCI itself; runner output is separately bound to its own exact digest and checkout. No claim of external registry identity or independent attestation.
