# Vendored JUnit post-processing helper

The `ote.sh` scenario scripts post-process their JUnit XML through the
`ExitTrap--PostProcessPrep` helper from
[RedHatQE/OpenShift-LP-QE--Tools](https://github.com/RedHatQE/OpenShift-LP-QE--Tools).
The helper runs in a shell that holds cluster credentials, so the scripts load
this vendored, reviewed copy instead of downloading unreviewed code from a
moving branch at runtime.

| File | Upstream path | Pinned commit |
|------|---------------|---------------|
| `ExitTrap--PostProcessPrep.sh` | `libs/bash/ci-operator/interop/common/ExitTrap--PostProcessPrep.sh` | `2420b542141e9009f29ce02551244ebc43ed7060` |

A `# shellcheck disable=` directive may be prepended to a vendored file to
keep local shellcheck runs clean; that is the only other permitted change.

`EnsureReqs.sh` is deliberately not vendored: the library is maintained in
one place.  The vendored helper loads it from the library repository at the
pinned commit `f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac`, following the
library's documented usage, and runs it verbatim (no local modifications).
The fetch is guarded (a failure returns from the helper with a warning
instead of continuing without the required tools), and the pin keeps the
credential-holding shell off the library's moving `main` branch.  Moving the
pin is a reviewed change like any other edit to this directory.

`EnsureReqs.sh` installs missing tools from upstream release pages when they
are not on `PATH`.  The scenario scripts only ever request `yq`, and the
container image (`image/container/Dockerfile.ci`) ships a pinned `yq` copy
with checksum verification and `jq` from the distribution repositories (plus
`python3` from the distribution repositories), so no download happens for
the tools this repository uses.  The other tools `EnsureReqs.sh` knows about
(`uv`, `bw`, `chisel`) would download unpinned if requested, which these
scripts never do.

The vendored `ExitTrap--PostProcessPrep.sh` carries these local
modifications, and no others:

- It loads `EnsureReqs.sh` from the library repository at the pinned commit
  named above (guarded) instead of downloading it unguarded from the
  upstream `main` branch.
- It carries a sourcing note in its header (the usage example describes the
  vendored disk-sourcing pattern, not the upstream remote-fetch eval), its
  original-XML archive step is best effort so a tar failure cannot block the
  merged report's copy into `SHARED_DIR`, and it warns and skips the merge
  when `ARTIFACT_DIR` is unset instead of aborting on an unbound variable.
- It accepts optional explicit JUnit input paths after the merged filename;
  when given, it uses exactly those files and skips the `ARTIFACT_DIR` scan,
  and it validates that each explicit input exists and is readable, warning
  and returning failure otherwise, and the merge writes to a temporary file
  in `ARTIFACT_DIR` and moves it to the destination only after success,
  rejecting an explicit input whose canonical path equals the destination.

To update a vendored file: fetch it from a reviewed upstream commit, re-apply
the local modifications above, and update the pin table (and the
`EnsureReqs.sh` pin inside the vendored helper) together.
