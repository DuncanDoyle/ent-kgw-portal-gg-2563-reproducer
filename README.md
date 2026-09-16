# ApiProduct: stitched ApiDoc has empty `paths` when the targeted HTTPRoute delegates

When an ApiProduct version targets an HTTPRoute that **delegates** to a child route (and the
child is where the Service `backendRef` lives), the generated stitched ApiDoc comes out with
`"paths": {}` and the portal UI shows no Swagger. Pointing the targeted route directly at the
Service makes the Swagger appear.

Reported against SEFK **2.2.0**, still reproducing on **2.2.4**. `install/env.sh` defaults to
2.2.4; a commented block switches it to 2.3.1.

## What the reported output looked like

The generated ApiDoc contained the merged `components.schemas` from the source ApiDoc but an
empty `paths` object, and the ApiProduct status was nonetheless `Ready=True (Accepted)
"Successfully processed all versions"` — a green status does not mean the stitch worked.

## Route topology under test

Taken from the reporter's actual cluster dump, which has one more delegation level than the
ticket excerpt showed — the `/api/v1` tenant route:

```
CASE A (reproduces)   root -> tenant -> product-v1 -> product -> Service
                        /     /api/v1     /api          /
                                          rewrite -> /
                                     ^ ApiProduct targets this
                                                    ^ Service lives here

CASE B (control)      root -> tenant -> product-v1 -> Service
                        /     /api/v1     /api, rewrite -> /
                                     ^ ApiProduct targets this, Service on the same rule

CASE C (control)      same chain as A, but the ApiDoc declares backend-relative paths
                      ("/", "/{path}") instead of public ones ("/api", "/api/{path}")

CASE D (control)      same chain as A, plus replacePrefixMatch: / on the LEAF (case-d-product)
CASE E (control)      same as D, plus replacePrefixMatch: / on the ROOT
CASE F (control)      same as E, plus replacePrefixMatch: / on the TENANT — i.e. every level
                      rewrites, which exposes how many passes the projector really runs
CASE G (experiment)   every level rewrites to a DISTINCT value (/rw-root, /rw-tenant, /rw-pv1)
                      with the leaf rewriting to "/" — a DATA-PLANE probe: identifies which
                      chain rewrite the translator keeps (measured: the deepest one)
CASE H (experiment)   case G + kgateway.dev/inherited-policy-priority: ShallowMergePreferParent on
                      the ROOT — flips the data-plane winner to the root (measured: /rw-root wins),
                      while the projector ignores the annotation and stays empty
```

Every route sets `delegation.kgateway.dev/inherit-parent-matcher: "true"`, so each child's
path match is **relative** to its parent's delegation point. Note the resulting inconsistency,
copied verbatim from the reported config: the tenant route delegates at `/api/v1` while
`product-v1` matches `/api`, so the prefixes compose to `/api/v1/api` — whereas the reporter's
own ApiProduct description states the intent is a public `/api/v1` rewritten to `/`.

Cases A and B differ **only** in the delegation hop. Cases A and C differ **only** in the paths
the ApiDoc declares. Each case has its own Service so that no backend has two candidate
ApiDocs (which would produce an ambiguity error and mask the behaviour).

## What gets installed

The portal is not part of the SEFK install — it is two separate Helm charts plus a store, and
all three are required before an ApiProduct will ever be stitched:

| Component | Installed by | Why it is needed |
|-----------|--------------|------------------|
| SEFK + Gateway API CRDs | `install-ent-kgateway-with-helm.sh` | the gateway, and the HTTPRoute CRD the chains are built from |
| Postgres (`emptyDir`) | `install-portal-postgres.sh` | the portal will not start without a store; throwaway, no PV |
| `portal-crds` chart | `install-portal-with-helm.sh` | supplies the **ApiProduct** and **ApiDoc** CRDs |
| `portal` chart | `install-portal-with-helm.sh` | runs the **ApiProduct controller** — the thing that writes the stitched ApiDoc under test |
| `Portal` + `PortalParameters` + ReferenceGrant | `setup-portal.sh` | optional; only needed to view the symptom in the portal UI |

Everything lands in `kgateway-system` except the reproducer's own resources, which go in
`portal-repro`.

### Deliberately NOT installed

**Keycloak and the portal frontend.** Neither is needed: the stitched document is a field on a
CR (`spec.source.stitched.content` of the generated `<product>-v1` ApiDoc), so `kubectl` reads
exactly what the UI would render, and an empty `paths` is what the UI shows as "no Swagger".
The ApiProduct controller's own unit tests stitch with a fixture of just a Gateway, an HTTPRoute
and an ApiDoc — no Portal, no frontend, no IDP.

Keycloak's absence also cannot skew the result. `resolveRuleAuth` excludes a rule when auth is
present but *invalid*, which would drop rules and could be mistaken for this bug — but none of
the three cases attach an auth policy, so auth is nil rather than invalid and no rule is
skipped.

The `Portal` CR is included anyway because it is cheap: it is possible the real controller's
watch wiring only reconciles ApiProducts reachable from a Portal (the unit-test evidence uses a
fake client, so this is unverified). **If `test.sh` reports the generated ApiDocs missing
entirely, rather than present with empty paths, run `setup-portal.sh` first.**

## Reproduce

Set your SEFK license key and pick the version in `install/env.sh` (defaults to **2.2.4**, the
version the reporter confirmed the failure on; uncomment the 2.3.1 block to compare):

```
export ENT_KGATEWAY_LICENSE_KEY=<your-key>
```

Then, from `install/` — the Gateway API version is paired with the SEFK version in `env.sh`, so
run these in order:

```
cd install
./install-ent-kgateway-with-helm.sh   # SEFK + Gateway API CRDs
./install-portal-postgres.sh          # portal store (emptyDir, throwaway)
./install-portal-with-helm.sh         # portal-crds + portal charts (ApiProduct/ApiDoc CRDs
                                      # and the controller that does the stitching)
./setup.sh                            # gateway, echo backend, routes, ApiDocs, ApiProducts
./setup-portal.sh                     # ReferenceGrant, PortalParameters, Portal
```

Then:

```
cd ..
./test.sh
```

`test.sh` prints, per case, the `paths` and `components` keys of the generated
`case-<x>-product-v1` ApiDoc plus the ApiProduct status.

**SEFK 2.1.x cannot run this reproducer** — it has no ApiProduct CRD. The template's install
script hardcoded 2.1.2; it now sources `env.sh` instead.

## Check the data path

Separately from the stitched document, the echo backend is reachable through the gateway in every
case (`x` = `a`…`h`) at the composed public prefix `/api/v1/api`:

```
curl -vik http://case-{x}.example.com/api/v1/api/api
```

The echo backend returns the request as JSON, so the `path` field in the response body is **the
path the backend actually received** after the URLRewrite — which is what exposes how the
delegation chain composed. Resolve the hostname to the gateway address with `--resolve` (or an
`/etc/hosts` entry); with minikube, `minikube tunnel` must be running:

```
GW=$(kubectl -n ingress-gw get gateway gw -o jsonpath='{.status.addresses[0].value}')
curl -vik --resolve case-a.example.com:80:$GW http://case-a.example.com/api/v1/api/api
```

**Measured result: cases A–G behave identically on the data path.** (Case G uses distinct rewrite
values but the deepest — `/` — wins, so the effective mapping is the same as A–F. Case H is the
deliberate exception: `PreferParent` on its root makes the root's `/rw-root` win, so its backend
receives `/rw-root/…` — see the results table above.)

| public path | HTTP | path the echo backend received (A–G) |
|---|---|---|
| `/api/v1/api/api` | 200 | `/api` |
| `/api/v1/api` | 200 | `/` |
| `/api` | 404 | — |

That is the load-bearing observation in this reproducer. Across A–G the rewrites sit at different
levels but compose to the same public-to-backend mapping, so **all seven must produce the same
stitched document** — the document exists only to describe that mapping. Six of the seven don't
(only case B does). (Case H is excluded from this argument on purpose: it changes the public
interface, then shows the projector's output does *not* follow.)

It also fixes what "correct" means. The ApiDoc declares the backend serves `/api`; the backend
does serve `/api`; its public URL is `/api/v1/api/api`. So `/api/v1/api/api` — case B's measured
output — is the right answer, and B's portal Try-It would work. For case C, whose ApiDoc declares
`/` and `/{path}`, the right answer is `/api/v1/api`.

## Teardown

```
kubectl delete namespace portal-repro ingress-gw
helm -n kgateway-system uninstall portal portal-crds enterprise-kgateway enterprise-kgateway-crds
kubectl delete namespace kgateway-system
```

The Gateway API CRDs are left in place — they are cluster-scoped and shared. Remove them with
the same `experimental-install.yaml` URL and `kubectl delete -f` if you want a clean slate.

## Measured results (SEFK 2.2.4, live cluster)

All seven route configurations publish the **same API at the same public URLs** — verified through
the gateway, see [Check the data path](#check-the-data-path). The stitched document describes
nothing but that mapping, so all should be identical. They are not:

| Case | Topology | ApiDoc paths | Correct stitched `paths` | Measured |
|------|----------|--------------|--------------------------|----------|
| A | delegating parent | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** — the reported bug |
| B | direct backendRef | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | ✔ correct |
| C | delegating parent | `/`, `/{path}` | `/api/v1/api` (+`/{path}`) | **`{}`** |
| D | A + rewrite `/` on the leaf | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** — identical to A |
| E | D + rewrite `/` on the root | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** — identical to D |
| F | E + rewrite `/` on the tenant | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | `/api/v1/api/api/v1/api/api/api` (+`/{path}`) |
| G | distinct rewrite per level, deepest `/` | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** — identical to A |
| H | G + `PreferParent` on the root | `/rw-root/from-root` + 3 decoys [^h] | `/api/v1/api/from-root` | **`{}`** — identical to G |

[^h]: Measured on 2.2.4 with the doc declaring `/api`, `/api/{path}`. The doc now declares
    `/rw-root/from-root` plus decoys under `/rw-pv1`, `/` and `/api`, so the post-#2634 winner
    selection is visible. See [`projector-vs-dataplane-alignment.md`](projector-vs-dataplane-alignment.md) §3.

`components.schemas.EchoResponse` survives in all eight, including the empty ones. Case B is the
only one that gets it right — and only because its direct parent happens not to rewrite.

Cases G and H are primarily **data-plane** experiments; both leave the stitched doc empty like A,
so they are not new *projector* outcomes — they pin down the data-plane rule the fix relies on and
expose what the projector ignores. Measured (see
[`delegation-prefix-rewrite-analysis.md`](delegation-prefix-rewrite-analysis.md)):

- **G** — distinct rewrite values per level make the translator's winner observable: the **deepest**
  rewrite (`/`) wins, all ancestors dropped.
- **H** — `kgateway.dev/inherited-policy-priority: ShallowMergePreferParent` on the root **flips**
  the winner to the root (`prefix_rewrite: /rw-root`, backend `/rw-root/foo`). The stitched doc is
  unchanged from G, because the projector models no policy priority — a direct demonstration that
  the data path and the projection can advertise provably different things.

**Case C was meant to be the discriminator, and it settled the question: A and C are both
empty.** The trigger is therefore the delegation hop, not the ApiDoc describing public rather
than backend paths. (Backend-relative paths only change the intermediate values inside the
projection pipeline; they still fail the same ancestor's prefix test.)

Cases D and E show that `ReplacePrefixMatch: /` on a route whose match is `/` is a **no-op for
projection**: the prefix trims to `""`, so the pass prepends nothing.

Case F is the interesting one. Every level rewrites, so no level filters, so nothing is dropped
— and the output carries **eight** path segments from a chain of only **three** ancestors. That
is direct evidence of a second defect: `resolveDelegationParent` re-appends the accumulated
delegation chain at every hop, so the projector runs h(h+1)/2 passes for h ancestors.

Full per-pass traces, the source references, and both root causes are in
[WHY-CASE-A-VS-B.md](WHY-CASE-A-VS-B.md). `./simulate-projection.py` reproduces all eight measured
outcomes from the route configuration alone, one pass at a time.

For the underlying concept on its own — why the projector is the *inverse* of Envoy's request
rewriting, and what that means for how an ApiDoc should be written — see
[ENVOY-VS-PROJECTION.md](ENVOY-VS-PROJECTION.md).

## Notes from reading the source (2.2.4)

- Delegation expansion in the ApiProduct resolver (`expandTargetRouteKeys`) is present and
  byte-identical across 2.2.0, 2.2.4, 2.3.0 and 2.3.1, so "delegation is not supported by
  ApiProducts" is not the explanation, and upgrading within these lines will not change it.
- `extractRuleBackendRefs` (`internal/portal/apiproduct/types_helpers.go`) normalizes a backend
  ref to name/namespace/kind/group with **no port**, and skips refs of `kind: HTTPRoute`. So the
  `servedBy.port: 8080` vs Service `port: 80` mismatch in the reported config is a red herring.
- `applyRouteMatches` (`internal/portal/openapi/projection/projection.go`) builds a fresh
  `result` map and assigns it to `model.Paths.PathItems` unconditionally. A rule that ends up
  with no matches therefore yields `paths: {}` while `mergeComponents` still merges the
  components — exactly the reported signature.
- For a delegated child, the parent's `URLRewrite` filter lives on the **parent** rule while the
  match being projected comes from the **child** rule (composed with the parent prefix via
  `mergeInheritedParentPrefix` when `delegation.kgateway.dev/inherit-parent-matcher` is set).
- **Confirmed root cause 1** — `inheritedChildPrefix` (`internal/portal/apiproduct/extractor.go`)
  reads only `delegationChain[0][0]`, a **single** ancestor match, so it can never compose
  `/api/v1` + `/api`; and when that ancestor has a prefix rewrite it returns the rewrite's
  `ReplacePrefixMatch` (backend-side) rather than the ancestor's public path value. For this
  config that yields `/`, and `mergeInheritedParentPrefix` short-circuits on `""` and `"/"`,
  leaving the child's match uncomposed and anchored one level too low.
- **Confirmed root cause 2** — `resolveDelegationParent` (`resolver.go`) appends the parent's
  matches to a clone of the child's config and then merges the result back onto *another* clone
  of the child's config, so the accumulated chain is re-appended at every hop: h ancestors
  produce h(h+1)/2 passes. Invisible while ancestors filter idempotently; case F makes it
  measurable.

## Status

Measured on a live cluster running SEFK **2.2.4** — see the results table above. Both defects
were confirmed against the 2.2.4 sources and reproduced end to end.

Still open: run the same eight cases on **2.3.0/2.3.1** to establish whether an upgrade changes
anything (`expandTargetRouteKeys` is byte-identical across those lines, so the expectation is
no), and file the status bug — a zero-path stitch reports `Ready=True (Accepted) "Successfully
processed all versions"`.
