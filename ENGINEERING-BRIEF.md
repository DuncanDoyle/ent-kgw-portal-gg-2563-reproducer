# Portal ApiDoc stitching: prefix composition is implemented twice, and the second one is wrong

**Internal (Solo Enterprise for kgateway).** Measured on SEFK **2.2.4**, live cluster.

## Summary

kgateway's data-plane translation already composes an HTTPRoute delegation chain into a single
public prefix, correctly. The ApiProduct controller does not consume that result — it re-walks the
HTTPRoute graph itself to project OpenAPI paths, and its walk is wrong in two independent ways.
The consequence a customer sees is a stitched ApiDoc with `"paths": {}` (portal renders no
Swagger) while the ApiProduct status reports `Ready=True (Accepted) "Successfully processed all
versions"`.

Six route configurations that are **provably equivalent** — identical Envoy config, identical
observable HTTP behaviour — produce three different stitched documents: four empty, one correct,
one with a path eight segments long. Two further experiments (G, H) pin down the data-plane
rewrite-precedence rules the fix depends on — see §2 and §7.

Ask: treat the two defects in §5 as bugs, and decide whether the projector should keep its own
graph walk at all (§6).

## 1. The evidence: six equivalent configurations

A four-level delegation chain, `delegation.kgateway.dev/inherit-parent-matcher: "true"` on every
non-root route:

```
A / C / D / E / F   root(/) -> tenant(/api/v1) -> product-v1(/api, rw->/) -> product(/) -> Svc
B                   root(/) -> tenant(/api/v1) -> product-v1(/api, rw->/) -> Svc

D adds  replacePrefixMatch: /  on product      E adds it on root too      F adds it on tenant too
```

The ApiProduct targets `product-v1` in every case. Cases differ only in where the Service
`backendRef` sits, where the rewrites sit, and (case C) whether the ApiDoc declares backend or
public paths.

**Identical in the data plane.** Per case host `case-{a..f}.example.com`:

| public path | HTTP | path the backend received |
|---|---|---|
| `/api/v1/api/api` | 200 | `/api` |
| `/api/v1/api` | 200 | `/` |
| `/api` | 404 | — |

**Identical in the generated Envoy config.** Each host gets one virtual host with one route:

```
match:   path_separated_prefix: /api/v1/api
rewrite: ^/api/v1/api\/*  ->  /
cluster: kube_portal-repro_echo-{a..f}_80
```

Diffing the six virtual hosts with case identifiers masked leaves two non-behavioural
differences: the cluster name (one Service per case, by design) and the route's generated `name`
string. Reproduce from the attached config dump with:

```
jq --arg h case-a.example.com '.configs[]|select(.dynamic_route_configs)
   |.dynamic_route_configs[].route_config.virtual_hosts[]|select(.domains[0]==$h)' envoy-config-dump.json
```

Note what the translator did in case F: **four separate `replacePrefixMatch: /` filters on four
routes collapsed into one net prefix and one substitution**, with no duplication.

## 2. What the portal controller produced instead

| Case | ApiDoc declares (backend side) | Correct stitched paths | Measured |
|---|---|---|---|
| A | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** |
| B | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | ✔ correct |
| C | `/`, `/{path}` | `/api/v1/api` (+`/{path}`) | **`{}`** |
| D | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** |
| E | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** |
| F | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | `/api/v1/api/api/v1/api/api/api` (+`/{path}`) |
| G | `/api`, `/api/{path}` | `/api/v1/api/api` (+`/{path}`) | **`{}`** — distinct rewrites, deepest wins (§7) |
| H | `/rw-root/from-root` + 3 decoys | `/api/v1/api/from-root` | **`{}`** on 2.2.4, when the doc declared `/api`, `/api/{path}` (§7); `/api/v1/api/from-root` after #2634 |

`components.schemas` merges correctly in all eight, including the empty ones — the ApiDoc is
matched and merged; only path projection collapses. All eight report `Ready=True (Accepted)`.

Cases G and H are data-plane experiments (distinct per-level rewrites; `inherited-policy-priority`
override) rather than new projector outcomes — both empty like A. They establish the
winner-selection rule the §6 fix must reproduce; details in §7.

Case B is correct only incidentally: it is the one case whose *direct* delegation parent has no
URL rewrite, which is the branch of `inheritedChildPrefix` that returns a usable public prefix.

## 3. How the projector gets its paths

`projection.Project` (`internal/portal/openapi/projection/projection.go:145`) applies the
rule's own matches, then one pass per delegation-chain entry, innermost → outermost:

```go
applyRouteMatches(model, opts.Matches)
for i, parentMatches := range opts.DelegationChain {
    applyRouteMatches(model, parentMatches)
}
```

Each pass rebuilds `model.Paths.PathItems` from scratch, so it is a pipeline: any pass that
matches nothing empties the document, unconditionally (`projection.go:221`). Per pass, the
operation is the inverse of the data plane — strip the rewrite target (backend side), prepend the
match prefix (public side) — so a level with no rewrite filters, and a level with
`replacePrefixMatch: /` prepends and can never reject.

## 4. Where the two implementations diverge

For the four-level chain the projector receives **six** chain entries, and applies six passes,
where the translator produced one route:

```
[product-v1, product-v1, tenant, product-v1, tenant, root]
```

## 5. The two defects

**(1) `inheritedChildPrefix` cannot produce the child's absolute public prefix**
(`internal/portal/apiproduct/extractor.go:28`).

```go
parentMatch := delegationChain[0][0]        // only ever the DIRECT parent
if parentMatch.URLRewrite == nil {
    return parentMatch.Path.Value           // public prefix
}
if parentMatch.URLRewrite.Type == PrefixMatchHTTPPathModifier {
    return parentMatch.URLRewrite.ReplacePrefixMatch   // backend-side value
}
```

This function's answer is **locally correct**: the anchor expresses the child's relative match in
the coordinate space of requests *arriving at that child*, so it rightly returns the parent's
public prefix when the parent forwards unchanged, and the rewrite target when the parent rewrites.
On a two-level chain both branches produce the right result.

The defect is one level up: **each `DelegationChain` entry carries that ancestor's raw match, which
under `inherit-parent-matcher` is itself relative to its own parent.** `product-v1`'s `/api` really
means `/api/v1/api`. `extractDelegationParentMatches` composes nothing; only the projected rule's
own match is ever composed. So chain[0] anchors the paths with a *relative* prefix and chain[1]
judges them against an *absolute* one — in case A the tenant pass tests `/api/api/api` against
`/api/v1`, `strings.CutPrefix` fails, and every path is dropped.

Not specific to a `/` rewrite target: with `replacePrefixMatch: /internal` the anchor becomes
`/internal` and the paths fail on the rule's *own* pass instead.

**(2) `resolveDelegationParent` duplicates the accumulated chain at every hop**
(`internal/portal/apiproduct/resolver.go:359`).

```go
parentCfg := cfg.clone()                                                 // chain = C
parentCfg.DelegationChain = append(parentCfg.DelegationChain, matches)    // chain = C + [P]
parentConfigs := r.resolveRouteConfig(parent.route, ..., parentCfg, v)    // returns C + [P] + ancestors
for _, pc := range parentConfigs {
    merged := cfg.clone()                  // chain = C again
    merged.mergeFromDelegationParent(pc)   // mergeBase: chain = C + pc.DelegationChain
}
```

`pc.DelegationChain` already starts with `C`, so every hop re-appends everything accumulated so
far: **h ancestors produce h(h+1)/2 passes.**

This contradicts the field's documented contract in both places it is declared —
`resolver.go:57` ("from each delegation parent's rule, ordered from innermost to outermost …
delegation parents are only looked up once") and `projection.go:99` ("Each element is the set of
matches from one delegation parent's rule"). The observed
`[product-v1, product-v1, tenant, product-v1, tenant, root]` is neither one-per-parent nor
innermost → outermost: `product-v1` reappears after `tenant`. Nor does multi-parent support
require it — a route with several delegation parents yields one `resolvedRouteConfig` per walk
path, so within one config the chain is a single ancestry.

It is also sufficient on its own to corrupt an otherwise-correct projection: remove the three
duplicate passes from case F and the same input yields `/api/v1/api/api`, the right answer.

Why it survived: duplication starts at the **second** hop (with one hop the child's accumulated
chain is empty, so nothing is re-appended), and beyond that it needs a *rewriting* ancestor above
the direct parent to be observable, since duplicated filter passes are idempotent. Single-hop
parent → child delegation is unaffected.

Case F is the measurement that proves it — eight path segments cannot come from a chain of three
ancestors. The chain contents are inferred from the code path plus that output fingerprint, not
read from a debug dump, and the fix below has not been compiled or tested.

**(3) Minor, but it is what the customer actually complained about.** A zero-path stitch is
reported as success. `applyRouteMatches` assigns the empty map with no signal, and the ApiProduct
condition stays `Ready=True (Accepted) "Successfully processed all versions"`. Nothing told them
anything was wrong.

## 6. Suggested direction

Smallest correct fixes, in the order I would do them:

1. **De-duplicate the chain.** `merged` should start from `pc`, or `cfg` should not be re-cloned
   as the base, so the chain has exactly one entry per ancestor. Self-contained, and worth doing
   first: with the duplication present, any composition fix still emits doubled segments.
2. **Surface the failure.** Have `applyRouteMatches` signal "this pass matched nothing" and let
   the ApiProduct controller warn instead of reporting success over an unusable document.
3. **Change the shape of the chain loop.** Simulated against cases A–F:

   | candidate | A | B | C | D | E | F |
   |---|---|---|---|---|---|---|
   | de-duplicate + make every ancestor match absolute | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ `/api/v1/api/v1/api/api` |
   | one composition: absolute public prefix + net rewrite, ancestors filter only | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |

   The first is the obvious reading of defect (1) and it is **not sufficient** — once each
   ancestor's prefix is absolute, applying them in sequence double-counts, because `product-v1`'s
   absolute prefix already contains the tenant's. N nested prefixes cannot be N independent
   operations. The projector needs to compose the absolute public prefix and the net backend prefix
   **once**, then strip and prepend once.

The larger question behind (3): **should the projector walk the HTTPRoute graph at all?** The
one-composition shape is precisely what the translator already emits — one match, one rewrite. The
translator has already computed the composed prefix and the net rewrite for exactly this chain,
per route, and it collapses duplicates. Two independent implementations of prefix composition will
keep diverging. Options worth discussing: consume the translated route/IR, or factor the
composition into shared code both paths call.

## 7. Open questions — delegation rewrite semantics

These are not blockers for the defects above; they are what I want to pin down before proposing
(3), because the projector needs a *specification* of the composed prefix, and I could not find
one. Each is an experiment in the reproducer.

- **How does the translator compose multiple rewrites along a chain?** ANSWERED (case G,
  measured): with distinct targets per level (`/rw-root`, `/rw-tenant`, `/rw-pv1`) and `/` on the
  leaf, the backend receives `/foo` and Envoy emits `^/api/v1/api\/* -> /` — the **deepest
  rewrite wins, all ancestor rewrites are dropped**. This confirms the winner-selection rule the
  fix in §6 depends on. Still code-traced only: the `inherited-policy-priority` prefer-parent
  override (a case H would confirm the flip).
- **Why `regex_rewrite` rather than `prefix_rewrite`?** The emitted pattern is `^<prefix>\/*` —
  presumably to get `ReplacePrefixMatch`'s trailing-slash semantics right. Confirm, because the
  projector's `applyPrefixMatchRewrite` models it as plain concatenation.
- **What exactly does `inherit-parent-matcher` compose?** Prefix + prefix is clear. What about
  `Exact` or `RegularExpression` child matches, header/method matchers, or a child prefix that
  does not extend the parent's?
- **Non-root `replacePrefixMatch` mid-chain** — does composition still collapse to one route, and
  what is the resulting public prefix?
- **Conflicting rewrites** — leaf vs ancestor, which wins? ANSWERED (cases G + H, measured): by
  default the **deepest** rewrite wins; `kgateway.dev/inherited-policy-priority:
  ShallowMergePreferParent` on an ancestor flips the winner to that ancestor. The projector models
  none of this — case H flips the data path (backend `/rw-root/foo`) while the stitched doc is
  unchanged from G (`{}`), which is exactly the "no policy-priority model" divergence.
- **Is there a written spec for delegation + rewrite semantics?** Gateway API does not define
  chained delegation, so this is kgateway-specific behaviour. If the answer is "whatever the
  translator does", then (3) reduces to "call the translator's code".

## 8. Reproducer

Eight cases, install scripts (SEFK + portal charts + Postgres), `test.sh` for the stitched output,
curl scripts for the data path, the Envoy config dump, and a standalone simulation of
`projection.Project` that reproduces all eight measured outcomes from the route config alone.

Repository: `<reproducer repo URL>`

Full per-pass traces and source references: `WHY-CASE-A-VS-B.md`. Conceptual background on why
projection is the inverse of the data plane: `ENVOY-VS-PROJECTION.md`.
