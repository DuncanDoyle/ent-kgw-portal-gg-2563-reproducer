#!/bin/sh

source ./env.sh

pushd ..

#----------------------------------------- Portal -----------------------------------------

# The ReferenceGrant must exist before the Portal, otherwise the first reconcile rejects the
# cross-namespace apiProductRefs.
printf "\nDeploy Reference Grant (Portal -> ApiProduct) ...\n"
kubectl apply -f referencegrants/portal-to-apiproduct-rg.yaml

printf "\nDeploy PortalParameters and Portal ...\n"
kubectl apply -f portal/portal-parameters.yaml
kubectl apply -f portal/portal.yaml

popd

printf "\nPortal status:\n"
kubectl -n $PORTAL_NAMESPACE get portal.portal.solo.io portal -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}) {.message}{"\n"}{end}'
