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
