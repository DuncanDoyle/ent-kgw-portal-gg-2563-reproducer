#!/bin/sh

source ./env.sh

pushd ..

#----------------------------------------- Portal-Postgres -----------------------------------------

# The portal needs a store before it will come up. This reproducer is throwaway, so the
# Postgres pod uses emptyDir rather than a PV/PVC — no storage class assumptions, and
# nothing to clean up afterwards. Data does not survive a pod restart, which is fine here.

kubectl apply -f portal/portal-postgres-secret.yaml
kubectl apply -f portal/portal-postgres.yaml

printf "\nWait for Postgres ...\n"
kubectl -n $PORTAL_NAMESPACE rollout status deploy portal-postgres --timeout=180s

# The portal looks this secret up by this exact name.
kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: portal-postgres-secret
  namespace: $PORTAL_NAMESPACE
type: Opaque
stringData:
  host: "portal-postgres.$PORTAL_NAMESPACE.svc.cluster.local"   # required
  port: "5432"                                                  # optional, defaults to 5432
  username: "user"                                              # required
  password: "pass"                                              # required
  database: "db"                                                # required
  sslmode: "disable"                                            # optional, defaults to "require"
EOF

popd
