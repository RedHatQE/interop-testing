# Container Images for ote--interop

## Dockerfile.ci

Production container image for the ote--interop binary.

### Build

```bash
# From repository root
docker build -f image/container/Dockerfile.ci -t ote-interop:latest src/OTE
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
  ote-interop:latest run-suite preset//acm//opp
```

### Image Contents

- **Binary:** `/home/ote/bin/ote--interop`
- **Test-suites:** `/home/ote/test-suites/`
- **Environment:** `OTE__TS__DIR=/home/ote/test-suites`

### For CI

The image is built in openshift/release via ci-operator:

```yaml
images:
- context_dir: src/OTE
  dockerfile_path: ../../image/container/Dockerfile.ci
  to: ote-interop
```

The binary is extracted and used in test steps:

```bash
oc image extract "${OTE_INTEROP_IMAGE}" \
  --path /home/ote/bin/ote--interop:/usr/local/bin/ \
  --confirm
```
