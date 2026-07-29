#!/bin/sh

source ./env.sh

if [ -z "$ENT_KGATEWAY_LICENSE_KEY" ]
then
   echo "Solo Enterprise for Kgateway License Key not specified. Please configure the environment variable 'ENT_KGATEWAY_LICENSE_KEY' with your Solo Enterprise for Kgateway License Key."
   exit 1
fi

export PORTAL_CRDS_URL="oci://us-docker.pkg.dev/solo-public/enterprise-kgateway/charts/portal-crds"
export PORTAL_URL="oci://us-docker.pkg.dev/solo-public/enterprise-kgateway/charts/portal"

#----------------------------------------- Install Enterprise Kgateway Portal -----------------------------------------

# The portal-crds chart is what brings in the ApiProduct and ApiDoc CRDs, and the portal
# chart runs the ApiProduct controller that writes the stitched ApiDoc this reproducer
# inspects. Both are required even though the reproducer never opens the portal UI.

printf "\nInstall Solo Enterprise for Kgateway Portal CRDs ....\n"
helm upgrade --install portal-crds $PORTAL_CRDS_URL \
    --version $PORTAL_VERSION \
    --namespace $PORTAL_NAMESPACE \
    --create-namespace

printf "\nInstall Solo Enterprise for Kgateway Portal ...\n"
helm upgrade --install portal $PORTAL_URL \
    --version $PORTAL_VERSION \
    --namespace $PORTAL_NAMESPACE \
    --create-namespace \
    --set-string licensing.licenseKey=$ENT_KGATEWAY_LICENSE_KEY

printf "\nWait for the portal controller ...\n"
# The chart is released as "portal" but the deployment is named "portal-controller".
kubectl -n $PORTAL_NAMESPACE rollout status deploy/portal-controller --timeout=180s
