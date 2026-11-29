# Container Images for ote--interop

## Dockerfile.ci

Production container image for the ote--interop binary.

### Build

The build context is the OTE directory itself (`src/OTE`), matching the
openshift/release ci-operator `context_dir`:

```bash
# From repository root
docker build -f src/OTE/images/Dockerfile.ci -t ote-interop:latest src/OTE

# Or from the OTE directory
cd src/OTE
docker build -f images/Dockerfile.ci -t ote-interop:latest .
```

### Run

```bash
# List components
docker run --rm ote-interop:latest list components

# List tests
docker run --rm ote-interop:latest list tests --output names

# Run with kubeconfig (mount volume)
docker run --rm \
  -v ~/.kube/config:/tmp/kubeconfig:ro \
  -e KUBECONFIG=/tmp/kubeconfig \
  ote-interop:latest run-suite acm/opp
```

### Image Contents

- **Binary:** `/home/ote/bin/ote--interop`
- **Test-suites:** `/home/ote/test-suites/`
- **Environment:** `OTE__TS__DIR=/home/ote/test-suites`

### For CI

The image is built in openshift/release via ci-operator (repository PR adds the
source; the release config follows):

```yaml
images:
- context_dir: src/OTE
  dockerfile_path: images/Dockerfile.ci
  to: ote-interop
```

The binary is extracted and used in test steps. Script-backed scenarios also
need the `test-suites` assets and the env var pointing at them, and the
consuming test-step pod provides cluster tooling (`oc`, `skopeo`):

```bash
# Destination directories must exist before extraction, and the extracted
# binary needs its executable bit restored (oc image extract writes 0640).
extract_dir="$(mktemp -d)"
mkdir -p "${extract_dir}/bin" "${extract_dir}/test-suites"
oc image extract "${OTE_INTEROP_IMAGE}" \
  --path "/home/ote/bin/ote--interop:${extract_dir}/bin/" \
  --path "/home/ote/test-suites/:${extract_dir}/test-suites/" \
  --confirm
chmod +x "${extract_dir}/bin/ote--interop"
export PATH="${extract_dir}/bin:${PATH}"
export OTE__TS__DIR="${extract_dir}/test-suites"
```
