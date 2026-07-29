#!/bin/sh

source ./env.sh

pushd ..

# Gateway
kubectl create namespace ingress-gw --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f gateways/gw-parameters.yaml
kubectl apply -f gateways/gw.yaml

# Reproducer namespace. The Gateway only accepts routes from namespaces carrying this
# label (see the allowedRoutes selector in gateways/gw.yaml).
kubectl create namespace portal-repro --dry-run=client -o yaml | kubectl apply -f -
printf "\nLabel portal-repro namespace ...\n"
kubectl label namespace portal-repro --overwrite shared-gateway-access="true"

# Echo backend: 1 Deployment, one Service per case
printf "\nDeploy echo backend ...\n"
kubectl apply -f apis/echo.yaml

# Route chains:
#   A: delegated              B: direct               C: delegated + backend-relative doc
#   D: A + rewrite on leaf    E: D + rewrite on root  F: rewrite on every level
#   G: distinct rewrite per level, deepest is / (data-plane winner-selection experiment)
#   H: G + inherited-policy-priority PreferParent on root (override flips winner to the root)
printf "\nDeploy HTTPRoutes ...\n"
kubectl apply -f routes/case-a-delegated.yaml
kubectl apply -f routes/case-b-direct.yaml
kubectl apply -f routes/case-c-delegated-backend-relative.yaml
kubectl apply -f routes/case-d-rewrite-on-leaf.yaml
kubectl apply -f routes/case-e-rewrite-on-leaf-and-root.yaml
kubectl apply -f routes/case-f-rewrite-on-every-level.yaml
kubectl apply -f routes/case-g-distinct-rewrites.yaml
kubectl apply -f routes/case-h-prefer-parent.yaml

# ApiDocs before ApiProducts, so the first ApiProduct reconcile already sees them.
printf "\nDeploy ApiDocs ...\n"
kubectl apply -f apidocs/apidocs.yaml
kubectl apply -f apidocs/apidocs-rewrite-variants.yaml

printf "\nDeploy ApiProducts ...\n"
kubectl apply -f apiproducts/apiproducts.yaml
kubectl apply -f apiproducts/apiproducts-rewrite-variants.yaml

printf "\nWait for echo backend ...\n"
kubectl -n portal-repro rollout status deployment/echo --timeout=90s

popd
