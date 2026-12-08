# Image

`Dockerfile.ci` builds the extension image. The build context is `interop/test/ote`, the directory that contains `go.mod`.

```
podman build -f images/Dockerfile.ci -t acm-virt-tests .
```

The image contains `/usr/bin/openshift-tests-extension.gz`. `openshift-tests --extension-local-binaries` scans that path and unpacks it. The pytest checkout and `oc` stay in the test step image, not in this image.
