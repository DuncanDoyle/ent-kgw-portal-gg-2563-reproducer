#!/bin/bash

# Version pairs. The reported failure is on SEFK 2.2.4; 2.3.1 is the current line and is
# worth running as a comparison. Keep the Gateway API version paired with the SEFK version:
# a SEFK minor is built on the kgateway OSS minor one above it, and each OSS line pins a
# specific Gateway API minor.
#
#   SEFK 2.2.x  ->  Gateway API v1.5.1
#   SEFK 2.3.x  ->  Gateway API v1.6.1
#
# NOTE: SEFK 2.1.x has no ApiProduct CRD at all, so this reproducer cannot run on it.

export ENT_KGATEWAY_VERSION="2.2.4"
export K8S_GW_API_VERSION="v1.5.1"

# export ENT_KGATEWAY_VERSION="2.3.1"
# export K8S_GW_API_VERSION="v1.6.1"

# The portal chart is versioned in lockstep with SEFK.
export PORTAL_VERSION="$ENT_KGATEWAY_VERSION"

export ENT_KGATEWAY_HELM_VALUES_FILE="ent-kgateway-helm-values.yaml"
export ENT_KGATEWAY_SYSTEM_NAMESPACE="kgateway-system"
export PORTAL_NAMESPACE="kgateway-system"

# Namespace holding the reproducer's routes, ApiDocs, ApiProducts and backend.
export REPRO_NAMESPACE="portal-repro"
