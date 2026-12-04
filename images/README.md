# Container Images for ote--interop

## Dockerfile.ci

Production container image for the ote--interop binary.

### Build

```bash
# From repository root (the build context is the repository root, so the
# Dockerfile can copy src/OTE and stay under images)
docker build -f images/Dockerfile.ci -t ote-interop:latest .
```

### Run

The image has no ENTRYPOINT, so CI shells can drive it directly; every
invocation names the `ote--interop` binary explicitly (it is on PATH at
`/home/ote/bin/ote--interop`):

```bash
# List components
docker run --rm ote-interop:latest ote--interop list components

# List tests
docker run --rm ote-interop:latest ote--interop list tests --output names

# Run with kubeconfig (mount volume).  The image runs as UID 1001, and a
# kubeconfig owned by the invoking user with mode 0600 is not readable by
# that UID, so run with the file owner's UID (keeping the mount read-only).
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -v ~/.kube/config:/tmp/kubeconfig:ro \
  -e KUBECONFIG=/tmp/kubeconfig \
  ote-interop:latest ote--interop run-suite preset//acm//opp
```

### Image Contents

- **Binary:** `/home/ote/bin/ote--interop`
- **Test-suites:** `/home/ote/test-suites/`
- **Environment:** `OTE__TS__DIR=/home/ote/test-suites`

### For CI

The image is built in openshift/release via ci-operator.  The build context
is the repository root: ci-operator stages `context_dir` and resolves
`dockerfile_path` within it, so a `../../images/...` path outside
the staged tree cannot build.

```yaml
images:
- context_dir: .
  dockerfile_path: images/Dockerfile.ci
  to: ote-interop
```

The binary is extracted and used in test steps:

```bash
mkdir -p /usr/local/share/ote/test-suites
oc image extract "${OTE_INTEROP_IMAGE}" \
  --path /home/ote/bin/ote--interop:/usr/local/bin/ \
  --path /home/ote/test-suites/:/usr/local/share/ote/test-suites/ \
  --confirm
export OTE__TS__DIR=/usr/local/share/ote/test-suites
```

The test-suite assets must be extracted alongside the binary: without
`OTE__TS__DIR` the adapter falls back to `test-suites` beside the executable,
and the scenario commands reference `${OTE__TS__DIR}/utils/...` scripts.
