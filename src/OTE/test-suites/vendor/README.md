# Vendored JUnit post-processing helpers

The `ote.sh` scenario scripts post-process their JUnit XML through the
`ExitTrap--PostProcessPrep` helper from
[RedHatQE/OpenShift-LP-QE--Tools](https://github.com/RedHatQE/OpenShift-LP-QE--Tools).
The helper runs in a shell that holds cluster credentials, so the scripts load
this vendored, reviewed copy instead of downloading unreviewed code from a
moving branch at runtime.

| File | Upstream path | Pinned commit |
|------|---------------|---------------|
| `ExitTrap--PostProcessPrep.sh` | `libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh` | `2420b542141e9009f29ce02551244ebc43ed7060` |
| `EnsureReqs.sh` | `libs/bash/common/EnsureReqs.sh` | `f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac` |

A `# shellcheck disable=` directive may be prepended to a vendored file to
keep local shellcheck runs clean; that is the only other permitted change.

The vendored files carry these local modifications, and no others:

- `ExitTrap--PostProcessPrep.sh` sources the sibling vendored `EnsureReqs.sh`
  instead of downloading it from the upstream `main` branch.
- `EnsureReqs.sh` downloads the pinned `yq` release (`v4.44.3`) instead of
  whatever `latest` points at, and validates the flavor and major version of
  an existing `yq` (mikefarah v4 syntax is required by the JUnit merge).
- `EnsureReqs.sh` verifies the sha256 checksum of the pinned `yq` binary for linux x86_64 and aarch64 before use.
- `ExitTrap--PostProcessPrep.sh` carries a sourcing note in its header (the
  usage example describes the vendored disk-sourcing pattern, not the
  upstream remote-fetch eval), its original-XML archive step is best effort
  so a tar failure cannot block the merged report's copy into `SHARED_DIR`,
  and it warns and skips the merge when `ARTIFACT_DIR` is unset instead of
  aborting on an unbound variable.
- `EnsureReqs.sh` reports an unsupported tool name on stderr and returns
  failure instead of silently succeeding.
- `ExitTrap--PostProcessPrep.sh` accepts optional explicit JUnit input paths
  after the merged filename; when given, it uses exactly those files and
  skips the `ARTIFACT_DIR` scan, and it validates that each explicit input
  exists and is readable, warning and returning failure otherwise, and the merge writes to a temporary file in `ARTIFACT_DIR` and moves it to the destination only after success, rejecting an explicit input whose canonical path equals the destination.

`EnsureReqs.sh` installs missing tools from upstream release pages when they
are not on `PATH`.  The scenario scripts only ever request `yq`, and the
container image (`image/container/Dockerfile.ci`) ships a pinned `yq` copy with checksum verification and `jq` from the distribution repositories (plus `python3` from the distribution repositories), so no unpinned
download happens for the tools this repository uses.  The other tools
`EnsureReqs.sh` knows about (`uv`, `bw`, `chisel`) would download unpinned if
requested, which these scripts never do.

To update a vendored file: fetch it from a reviewed upstream commit, re-apply
the local modifications above, and update the pin table.
