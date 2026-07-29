#!/usr/bin/env bash
# Shows, per case, whether the generated ("stitched") ApiDoc has any paths.
# An empty `paths` object is what the portal UI renders as "no Swagger".
#
# Usage: ./test.sh
set -uo pipefail

NS=portal-repro

# Give the ApiProduct controller a moment to write the generated ApiDocs.
printf 'Waiting for generated ApiDocs ...\n'
for _ in $(seq 1 30); do
  count=$(kubectl -n "$NS" get apidocs -o name 2>/dev/null | grep -c -- '-product-v1$')
  [ "$count" -ge 8 ] && break
  sleep 2
done

for case in a b c d e f g h; do
  product="case-${case}-product"
  generated="${product}-v1"

  printf '\n══════════════════════════════════════════════════════════════\n'
  printf 'CASE %s — ApiProduct %s\n' "$(echo "$case" | tr 'a-z' 'A-Z')" "$product"
  printf '══════════════════════════════════════════════════════════════\n'

  # ApiProduct status: note that in the reported case this said Accepted/Ready=True even
  # though the stitched doc was empty, so a green status does NOT mean it worked.
  printf 'ApiProduct status:  '
  kubectl -n "$NS" get apiproduct "$product" \
    -o jsonpath='{range .status.conditions[*]}{.type}={.status} ({.reason}) {.message}{"\n"}{end}' 2>/dev/null
  printf '\n'

  doc=$(kubectl -n "$NS" get apidoc "$generated" -o jsonpath='{.spec.source.stitched.content}' 2>/dev/null)
  if [ -z "$doc" ]; then
    printf 'RESULT: generated ApiDoc %s does not exist or has no stitched content\n' "$generated"
    continue
  fi

  paths=$(printf '%s' "$doc" | jq -r '.paths // {} | keys[]' 2>/dev/null)
  comps=$(printf '%s' "$doc" | jq -r '.components.schemas // {} | keys | join(", ")' 2>/dev/null)

  if [ -z "$paths" ]; then
    printf 'paths:      {}   <-- EMPTY (no Swagger in the UI)\n'
  else
    printf 'paths:\n'
    printf '%s\n' "$paths" | sed 's/^/  - /'
  fi
  # Components surviving while paths are empty is the signature: the ApiDoc WAS matched
  # and merged, and only path projection dropped everything.
  printf 'components: %s\n' "${comps:-<none>}"
done

printf '\n══════════════════════════════════════════════════════════════\n'
printf 'Measured outcome on SEFK 2.2.4 (see WHY-CASE-A-VS-B.md)\n'
printf '══════════════════════════════════════════════════════════════\n'
cat <<'EOF'
  All seven configurations publish the SAME API at the SAME public URLs (verified: GET
  /api/v1/api/api -> 200, backend receives /api, identical for a..g). The stitched document
  describes nothing but that mapping, so all seven SHOULD be byte-identical.

  A  delegated, public /api paths       : {}                              <-- the reported bug
  B  direct backendRef, same ApiDoc     : /api/v1/api/api  (+/{path})     <-- the CORRECT output
  C  delegated, backend-relative paths  : {}       (correct would be /api/v1/api)
  D  A + rewrite -> / on the leaf       : {}   (identical to A)
  E  D + rewrite -> / on the root       : {}   (identical to D)
  F  E + rewrite -> / on the tenant     : /api/v1/api/api/v1/api/api/api  (+/{path})
  G  distinct rewrite per level, deepest / : {}   (stitched, same empty bug as A)
  H  G + PreferParent on the root          : {}   (stitched UNCHANGED from G; data path flips)

  Case G is the DATA-PLANE winner-selection experiment. Its levels rewrite to DISTINCT values
  (/rw-root, /rw-tenant, /rw-pv1) with the leaf rewriting to "/". MEASURED: GET /api/v1/api/foo
  -> backend /foo, Envoy regex_rewrite ^/api/v1/api\/* -> / (sub "/", not any /rw-* value), so
  the DEEPEST rewrite wins and all ancestor rewrites are dropped — confirming the kgateway code
  trace. Its stitched ApiDoc is still {} (dies at the duplicated product-v1 pass). See
  routes/case-g-distinct-rewrites.yaml and delegation-prefix-rewrite-analysis.md.

  Case H is the OVERRIDE experiment: same chain as G, plus
  kgateway.dev/inherited-policy-priority: ShallowMergePreferParent on the root. MEASURED: the
  data path flips — GET /api/v1/api/foo -> backend /rw-root/foo, Envoy prefix_rewrite: /rw-root
  (the root's rewrite now wins). But the stitched ApiDoc is UNCHANGED from G ({}), because the
  Portal projector does not model inherited-policy-priority at all. See case H in
  projector-vs-dataplane-alignment.md (misalignment: no policy-priority model).

  A and C are both empty, so the trigger is NOT the ApiDoc describing public instead of
  backend paths — it is the delegation hop. The empty result comes from applyRouteMatches()
  in internal/portal/openapi/projection/projection.go assigning a freshly built (empty) map
  to model.Paths.PathItems when a pass matches nothing.

  D and E show that ReplacePrefixMatch: / on a route whose match is "/" is a no-op for
  projection (the prefix trims to "", so the pass prepends nothing).

  F's eight path segments come from a chain of only three ancestors: resolveDelegationParent
  duplicates the accumulated chain at every hop, so the projector applies 6 passes instead
  of 3. Run ./simulate-projection.py to see every pass.
EOF

printf '\nData path check (independent of the portal):\n'
printf '  the echo backend is reachable in every case (x = a..h) at the composed prefix\n'
printf '  /api/v1/api, e.g.:\n'
printf '  curl -vik http://case-a.example.com/api/v1/api/api\n'
printf '  (resolve the host to the gateway address, e.g. curl --resolve case-a.example.com:80:<gw-ip> ...)\n'
