FROM registry.access.redhat.com/ubi9:latest

# Image for the interop-opp-deploy-{quay,odf,compliance} steps on the
# ocp-5.x lpMainline lp-interop--opp lanes (openshift/release). The step
# command scripts in the release step registry are thin bootstraps that exec
# the scripts baked here, so the multi-stage test command configmap stays
# under the Kubernetes 1MiB limit.
ARG OC_CLI_VERSION=latest
RUN curl -L https://mirror.openshift.com/pub/openshift-v4/amd64/clients/ocp/${OC_CLI_VERSION}/openshift-client-linux.tar.gz | tar -C /usr/bin -zxvf - oc
RUN dnf install -y --nodocs --setopt=install_weak_deps=False python3 jq && dnf clean all

COPY opp-deploy-quay-main.sh opp-deploy-odf-main.sh opp-deploy-compliance-main.sh /usr/bin/
RUN chmod 0755 /usr/bin/opp-deploy-quay-main.sh /usr/bin/opp-deploy-odf-main.sh /usr/bin/opp-deploy-compliance-main.sh \
    && bash -n /usr/bin/opp-deploy-quay-main.sh \
    && bash -n /usr/bin/opp-deploy-odf-main.sh \
    && bash -n /usr/bin/opp-deploy-compliance-main.sh
USER 1001
