# Why some cases stitch nothing, and why the ones that do stitch produce absurd paths

Traced against SEFK **2.2.4** and confirmed against a live cluster. Every path in this
document is **measured**, not predicted.

| Case | Topology | ApiDoc declares | Measured stitched `paths` |
|------|----------|-----------------|---------------------------|
| A | root → tenant → product-v1 → **product** → Svc | `/api`, `/api/{path}` | `{}` |
| B | root → tenant → **product-v1** → Svc | `/api`, `/api/{path}` | `/api/v1/api/api`, `/api/v1/api/api/{path}` |
| C | as A | `/`, `/{path}` | `{}` |
| D | as A + rewrite `/` on the leaf | `/api`, `/api/{path}` | `{}` |
| E | as D + rewrite `/` on the root | `/api`, `/api/{path}` | `{}` |
| F | as E + rewrite `/` on the tenant | `/api`, `/api/{path}` | `/api/v1/api/api/v1/api/api/api` (+ `/{path}`) |

`components.schemas.EchoResponse` is present in **all eight**, including the empty ones — the
ApiDoc was always matched and merged; only path projection collapsed.

Bold = the rule that carries the Service `backendRef`, which is the rule that gets projected:
`extractRuleBackendRefs` skips refs of `kind: HTTPRoute`, so only a rule with a real backend
can have an ApiDoc attached.

## 1. The configuration

Every non-root route sets `delegation.kgateway.dev/inherit-parent-matcher: "true"`, so each
child's path match is **relative** to its parent's delegation point.

```
A / C / D / E / F   root(/) -> tenant(/api/v1) -> product-v1(/api, rw->/) -> product(/) -> Svc
B                   root(/) -> tenant(/api/v1) -> product-v1(/api, rw->/) -> Svc

D adds  rw->/  on product      E adds it on root as well      F adds it on tenant as well
```

The ApiProduct always targets `product-v1`, never the rule that names the Service.

## 2. What one projection pass does: the rewrite, run backwards

This is the piece worth understanding first — everything else is this operation repeated. For the
same material without the case analysis, see [ENVOY-VS-PROJECTION.md](ENVOY-VS-PROJECTION.md).

An OpenAPI spec describes the paths **the backend process serves**. A portal has to advertise
the paths **a client calls**. Those differ by exactly the rewrite, so producing a portal
document means *undoing* the rewrite. The projector is the inverse of the data plane.

Three inputs, which in code are literally `projectPathForPrefixMatch(backendPath, gatewayPrefix, rewrite)`:

| Code parameter | Comes from | Which side |
|---|---|---|
| `backendPath` | a key in the OpenAPI `paths` map, e.g. `/get` | backend |
| `gatewayPrefix` | the HTTPRoute rule's **`PathPrefix` match value**, e.g. `/httpbin/v1` | public — what a client types |
| `rewrite.ReplacePrefixMatch` | the rule's **URLRewrite target**, e.g. `/` | backend — what the backend receives |

The same two strings, with their roles swapped:

```
Envoy, per request        (public -> backend)
    GET /httpbin/v1/get   --strip the MATCH  /httpbin/v1--  --prepend the REWRITE /--   ->  /get

Projector, per spec path  (backend -> public)
        /get              --strip the REWRITE /--  --prepend the MATCH /httpbin/v1-->  /httpbin/v1/get
```

(That example is verbatim from the doc comment on `applyPrefixMatchRewrite`.)

So **every pass strips a backend-side prefix and prepends a public-side prefix.** The strip is
also the pass/fail test: a spec path that does not start with the backend-side prefix is not
served by this route, so it is dropped. "Filtering" is just a failed strip.

| Rewrite on the level | Strips (backend side) | Prepends (public side) | Net effect |
|---|---|---|---|
| none | the match prefix itself | the match prefix | **filter** — unchanged, or dropped |
| `ReplacePrefixMatch: /x` | `/x` | the match prefix | swap `/x` for the match prefix |
| `ReplacePrefixMatch: /` | `""` | the match prefix | **prepend** — nothing can ever be dropped |
| `ReplaceFullPath: /f` | exact `/f` only | the match prefix | keep one path, rename it |

The two rows that matter here are the degenerate ones:

- **No rewrite** → strips and prepends the *same* string, so a surviving path comes out
  unchanged and the only observable effect is the pass/fail test.
- **`ReplacePrefixMatch: /`** → the backend-side prefix trims to `""`, and every string starts
  with `""`, so the strip can never fail. Nothing is dropped; every path just gains the match
  prefix.

Two consequences to keep in hand:

1. **A rewriting level never rejects anything. A non-rewriting level with a real prefix is the
   only thing that can.** That asymmetry decides every outcome in this document.
2. **`ReplacePrefixMatch: /` on a rule whose match is `/` is a no-op**, because
   `applyPrefixMatch` does `prefix := trimTrailingSlash(match.Path.Value)`, turning `/` into
   `""` — so it prepends nothing. That is cases D and E, below.

### 2a. Public paths vs backend paths in the ApiDoc

The projector **always** reads a spec key as a backend path. Write public paths and you get a
public URL one prefix longer than you expected:

```
composed match prefix   /api/v1/api
ApiDoc key                     + /api
                        = /api/v1/api/api        <-- measured (case B)
```

In this reproducer that is not an error, just an expectation mismatch. The echo backend answers
on any path, so it really does serve `/api`, and `/api/v1/api/api` really is that path's public
URL — both measured (§8). The reporter, though, *meant* `/api` as the public path, so the
projected result is one `/api` longer than they were looking for.

Case C is the same API described from the backend's side (`/`, `/{path}`), whose correct public
paths are `/api/v1/api` and `/api/v1/api/{path}` — and it is **still empty**. So the
public-vs-backend question and the delegation defect are independent; writing the ApiDoc the
projector's way fixes nothing on its own.

## 3. The pipeline: one pass per ancestor

`projection.Project` (`internal/portal/openapi/projection/projection.go:145`):

```go
applyRouteMatches(model, opts.Matches)                  // the rule's OWN matches
for i, parentMatches := range opts.DelegationChain {     // then EVERY chain entry, innermost -> outermost
    applyRouteMatches(model, parentMatches)
}
```

1. **It is a sequential pipeline.** `applyRouteMatches` builds a fresh `result` map and assigns
   it to `model.Paths.PathItems` at the end, so each pass re-filters the *output of the previous
   pass*, not the original document.
2. **A pass that matches nothing empties the document.** There is no "no matches, keep what we
   had" branch — the empty `result` is assigned unconditionally (`projection.go:221`). That is
   the mechanism behind `paths: {}` with `components` intact.

### 3a. The delegation chain is duplicated — quadratically

`resolveDelegationParent` (`resolver.go:359`) appends the parent's matches to a **clone** of the
child's config, recurses, and then merges the returned config back onto **another clone of the
child's config**:

```go
parentCfg := cfg.clone()                                        // chain = C
parentCfg.DelegationChain = append(parentCfg.DelegationChain, matches)   // chain = C + [P]
parentConfigs := r.resolveRouteConfig(parent.route, ..., parentCfg, v)   // returns C + [P] + (ancestors…)
for _, pc := range parentConfigs {
    merged := cfg.clone()                  // chain = C  again
    merged.mergeFromDelegationParent(pc)   // mergeBase: chain = C + pc.DelegationChain
}
```

`pc.DelegationChain` already *starts with* `C`, so every hop re-appends everything accumulated
so far. With `h` delegation hops the projector receives **h(h+1)/2 entries instead of h**:

| hops | real ancestors | chain the projector sees |
|------|----------------|--------------------------|
| 2 (case B) | tenant, root | `[tenant, tenant, root]` |
| 3 (cases A/C/D/E/F) | product-v1, tenant, root | `[product-v1, product-v1, tenant, product-v1, tenant, root]` |

Duplicated **filter** passes are idempotent — filtering twice on `/api/v1` is the same as once —
so this stays invisible in ordinary configs. Duplicated **prepend** passes are not: each one
prepends again. Case F is what made it visible.

#### Is the duplication a bug?

Yes, on three independent grounds.

**It violates the documented contract of the field.** Both declarations say one entry per
ancestor:

```go
// resolver.go:57
// DelegationChain contains path match/rewrite from each delegation parent's rule,
// ordered from innermost (direct parent) to outermost (root). Collected during the
// hierarchy walk so that delegation parents are only looked up once.

// projection.go:99
// Each element is the set of matches from one delegation parent's rule,
// ordered from innermost (direct parent) to outermost (root).
```

`[product-v1, product-v1, tenant, product-v1, tenant, root]` breaks both clauses: it is not one
element per parent, and it is not ordered innermost → outermost — `product-v1` reappears *after*
`tenant`. Any consumer that trusts either property is being handed something else.

**It is sufficient on its own to produce a wrong document.** Case F's configuration is otherwise
handled correctly: remove the three duplicate passes and the same input yields
`/api/v1/api/api` — the right answer (§8). The duplication alone turns a correct projection into
an eight-segment one, so it is not merely redundant work.

**The multi-parent design does not call for it.** A route with several delegation parents produces
one `resolvedRouteConfig` *per walk path* (`resolveRouteConfig` collects per parent, then
`deduplicateConfigs`). Within a single config the chain represents a single path's ancestry, so
appending another copy of it serves no case in the design.

**Why it went unnoticed.** Duplication starts at the *second* hop: with `h=1` the child's
accumulated chain is empty, so `merged := cfg.clone()` contributes nothing and the result is
correct. Single-hop parent → child delegation — the common case, and what the unit tests cover —
is unaffected. Beyond that it needs a **rewriting** ancestor above the direct parent to become
observable at all, since duplicated filters are idempotent.

**Confidence.** The chain contents are inferred from the code path and confirmed by case F's
output fingerprint — eight segments in one specific order, which the non-duplicated chain cannot
produce — rather than observed directly in a debug dump. The suggested fix (§10) has not been
compiled or tested; `equals`/`deduplicateConfigs` compare chains with `DeepEqual`, so anything
depending on chain length or ordering would need checking.

### 3b. Before the pipeline: inherit composition

The prefix a projection actually sees comes from **two separate mechanisms**, and the asymmetry
between them is the whole bug:

| | Applies to | Prefix used | Composed? |
|---|---|---|---|
| Inherit composition (this section) | the **projected rule only** — the leaf that carries the Service `backendRef` and the ApiDoc | its match, lifted into its **direct** parent's space | yes, once |
| Pipeline passes (§3) | **every delegation ancestor** | that ancestor's **raw** `Path.Value` | no |

So the leaf's anchor is computed correctly against its direct parent, and then every ancestor
above that parent is fed to the pipeline as a raw relative match with no composition at all. The
composition that makes the leaf's anchor right is exactly what the ancestors never get. It fires
once, for the leaf; it is not re-applied per hop.

`buildRuleApiDocsForConfig` (`route_rule_apidoc.go:300`) lifts the child's relative match into
its parent's prefix space:

```go
if routeIr.DelegationInheritParentMatcher && len(delegChain) > 0 {
    if prefix := inheritedChildPrefix(delegChain); prefix != "" {
        matches = mergeInheritedParentPrefix(matches, prefix)
    }
}
```

`inheritedChildPrefix` (`extractor.go:28`) reads **only `delegationChain[0]`** — the direct
parent — and switches on whether that parent rewrites:

```go
parentMatch := delegationChain[0][0]
if parentMatch.URLRewrite == nil {
    return parentMatch.Path.Value                        // the parent's PUBLIC prefix
}
if parentMatch.URLRewrite.Type == PrefixMatchHTTPPathModifier {
    return parentMatch.URLRewrite.ReplacePrefixMatch     // the REWRITE TARGET (backend-side)
}
```

and `mergeInheritedParentPrefix` treats a `/` prefix as nothing to compose:

```go
if prefix == "" || prefix == "/" { return childMatches }
merged.Path.Value = path.Join(prefix, m.Path.Value)      // note: Go's path.Join, so
                                                         // path.Join("/api/v1", "/api") == "/api/v1/api"
```

## 4. Case A — dies at the tenant

Projected rule `product`: own match `PathPrefix /`, no filters ⇒ own `URLRewrite` is `nil`.

Inherit composition: `delegationChain[0]` is `product-v1`, which **has** a prefix rewrite, so
`inheritedChildPrefix` returns its `ReplacePrefixMatch` = `/`, and `mergeInheritedParentPrefix`
short-circuits. **The child's match stays anchored at `/`.**

| Pass | Level | Prefix seen | Rewrite | Action | Paths after the pass |
|------|-------|-------------|---------|--------|----------------------|
| own | `product` | `/` | none | identity | `/api`, `/api/{path}` |
| chain[0] | `product-v1` | `/api` | → `/` | prepend `/api` | `/api/api`, … |
| chain[1] | `product-v1` (dup) | `/api` | → `/` | prepend `/api` | `/api/api/api`, … |
| chain[2] | `tenant` | `/api/v1` | none | **filter** | **`{}`** |
| chain[3..5] | — | — | — | — | `{}` |

The tenant is the first non-rewriting level with a real prefix, so it is the first level that can
reject anything — and it rejects everything. `/api/api/api` is not under `/api/v1`,
`strings.CutPrefix` fails, `result` is empty, and the empty map is assigned.

The deeper reason it fails: the paths were anchored into `product-v1`'s *local* prefix space,
while the next ancestor up judges them *absolutely*.

Case C is identical except the ApiDoc starts at `/`, `/{path}`, so the intermediate values are
`/api`, then `/api/api` — still not under `/api/v1`. Same death, same pass.

## 5. Case B — survives because its direct parent does not rewrite

Projected rule `product-v1` itself: own match `PathPrefix /api`, own rewrite
`ReplacePrefixMatch: /`.

Inherit composition: `delegationChain[0]` is `tenant`, which has **no** rewrite, so
`inheritedChildPrefix` takes the other branch and returns `Path.Value` = `/api/v1`. That is a
real prefix, so composition happens: `path.Join("/api/v1", "/api")` = `/api/v1/api`.

| Pass | Level | Configured match | Prefix seen by projection | Rewrite | Action | Paths after the pass |
|------|-------|------------------|---------------------------|---------|--------|----------------------|
| own | `product-v1` | `/api` | **`/api/v1/api`** (composed) | → `/` | prepend | `/api/v1/api/api`, `/api/v1/api/api/{path}` |
| chain[0] | `tenant` | `/api/v1` | `/api/v1` | none | filter — passes | unchanged |
| chain[1] | `tenant` (dup) | `/api/v1` | `/api/v1` | none | filter — passes | unchanged |
| chain[2] | `root` | `/` | `/` | none | identity | unchanged |

The two prefix columns are the correction to an earlier version of this table, which showed only
the composed value and read as if `product-v1` were configured with `/api/v1/api`. It is
configured with `/api`; `/api/v1/api` is what `mergeInheritedParentPrefix` hands to the
projector. The measured `/api/v1/api/api` = `/api/v1/api` + the ApiDoc's `/api` is the direct
evidence that the composition happened.

So case B works **only** because its direct parent has no URL rewrite — but its output is
**correct**. `/api/v1/api/api` is exactly where the backend path `/api` declared by the ApiDoc is
published (both verified against the gateway in §8). Case B is the reference answer that the
other five should have matched, not merely the one that happened to produce something.

## 6. Cases D and E — a rewrite on the leaf or the root changes nothing

Both add `ReplacePrefixMatch: /` to a rule whose match is `/`, which §2 point 2 already covers:
the prefix trims to `""`, so the pass prepends `""`. An identity transform, exactly like the
rewrite-less leaf in case A.

- **D** (rewrite on the leaf `product`): measured `{}`, same as A. ✔
- **E** (also on the root): measured `{}`, identical to D. ✔

Worth stating plainly, because it is counter-intuitive: **the two places you would instinctively
add `replacePrefixMatch: /` are the two places where it cannot do anything.** Both routes match
on `/`, and a `/` match has no prefix to contribute.

## 7. Case F — why that path is so long

F is case E plus `ReplacePrefixMatch: /` **on the tenant**. That one change flips the tenant from
the filtering column into the prepending column, and it is the only level whose prefix is
`/api/v1`. Two things happen at once:

**(1) Nothing filters any more.** In A the tenant was the executioner. In F it rewrites, so per
§2 it cannot reject anything — it just prepends `/api/v1`. No level in F filters, so no path is
ever dropped. F trades A's empty document for a surviving but meaningless one.

**(2) Every prepend happens once per chain entry — including the duplicates.** The chain has six
entries for three real ancestors (§3a), and now that they all prepend, all six are visible:

| Pass | Level | Prefix | Rewrite | Prepends | Paths after the pass |
|------|-------|--------|---------|----------|----------------------|
| own | `product` | `/` → `""` | → `/` | nothing | `/api` |
| chain[0] | `product-v1` | `/api` | → `/` | `/api` | `/api/api` |
| chain[1] | `product-v1` **(dup)** | `/api` | → `/` | `/api` | `/api/api/api` |
| chain[2] | `tenant` | `/api/v1` | → `/` | `/api/v1` | `/api/v1/api/api/api` |
| chain[3] | `product-v1` **(dup)** | `/api` | → `/` | `/api` | `/api/api/v1/api/api/api` |
| chain[4] | `tenant` **(dup)** | `/api/v1` | → `/` | `/api/v1` | `/api/v1/api/api/v1/api/api/api` |
| chain[5] | `root` | `/` → `""` | → `/` | nothing | unchanged |

Measured: `/api/v1/api/api/v1/api/api/api` — that exact string, all eight segments in that order.

### How the string is actually built

One line does all of it. Because every level in F rewrites to `/`, every pass takes the
root-replacement branch of `applyPrefixMatchRewrite`:

```go
replacementPrefix := trimTrailingSlash(replacePrefixMatch)   // "/" -> ""
if isRootPath(replacementPrefix) {
    if isRootPath(backendPath) { return normalizeToRoot(gatewayPrefix), true }
    return gatewayPrefix + backendPath, true      // <-- plain concatenation
}
```

Note what is *not* there: no `path.Join`, no normalisation, no check for a prefix that is already
present. Each pass is literally `new = gatewayPrefix + old`, and the strip half of the operation
removes `""` — the rewrite target is `/`, so there is nothing to take off the front. **Six
concatenations, zero removals.** That is the whole construction.

Both spec keys ride through in parallel, since the projector treats a path key as an opaque
string and never interprets `{path}`:

```
                            key 1                             key 2
spec (ApiDoc)               /api                              /api/{path}
own       + ""           =  /api                              /api/{path}
chain[0]  + "/api"       =  /api/api                          /api/api/{path}
chain[1]  + "/api"       =  /api/api/api                      /api/api/api/{path}
chain[2]  + "/api/v1"    =  /api/v1/api/api/api               /api/v1/api/api/api/{path}
chain[3]  + "/api"       =  /api/api/v1/api/api/api           /api/api/v1/api/api/api/{path}
chain[4]  + "/api/v1"    =  /api/v1/api/api/v1/api/api/api    /api/v1/api/api/v1/api/api/api/{path}
chain[5]  + ""           =  (unchanged)                       (unchanged)
```

The map key is replaced on every pass — `result.Set(projectedPath, …)` writes the new key and the
old one simply doesn't exist in the fresh `result` map — so this is a rename chain, not six
separate entries.

Read the final path right-to-left and every segment has an owner. Each prepend lands in front of
everything already accumulated, so the *last* pass ends up leftmost:

```
/api/v1  /api  /api/v1  /api  /api  /api
   │       │      │       │     │     └── the ApiDoc's own declared path
   │       │      │       │     └──────── chain[0]  product-v1
   │       │      │       └────────────── chain[1]  product-v1   DUPLICATE
   │       │      └────────────────────── chain[2]  tenant
   │       └───────────────────────────── chain[3]  product-v1   DUPLICATE
   └───────────────────────────────────── chain[4]  tenant       DUPLICATE
```

**Four of the eight segments are pure duplication.** Delete the three duplicate passes and the
same configuration yields `/api/v1` + `/api` + `/api` = `/api/v1/api/api` — four segments, and
identical to case B's measured output, which is what you would expect since B and F describe the
same public API. (`./simulate-projection.py` prints this hypothetical as its last block.)

That is why case F matters beyond being a curiosity: **eight segments cannot be produced by a
chain of three ancestors.** It is the measurement that proves the duplication in §3a rather than
merely inferring it from the code, and its fingerprint identifies each duplicate individually.

For reference, the *correct* output for case F is `/api/v1/api/api` and `/api/v1/api/api/{path}` —
the composed public prefix `/api/v1/api` (tenant `/api/v1` + product-v1 `/api`, composed **once**)
plus the ApiDoc's declared backend path `/api`. That is identical to case B's measured output,
which is what you would expect: F and B publish the same API at the same URLs (§8).

### A vs F, side by side

Same four-level chain, same ApiDoc, one filter turned into a prepend:

| | Case A | Case F |
|---|---|---|
| tenant `/api/v1` | no rewrite → **filters** | rewrite `/` → **prepends** |
| what the tenant pass does | rejects `/api/api/api` | prepends `/api/v1` |
| duplicate passes | invisible (idempotent filters) | each one prepends again |
| result | `{}` | 8 segments, 4 of them duplication |

Both are the same defect seen from two sides: the projector treats every ancestor as another
prefix operation on an already-projected document, and it has more ancestors than the route
topology contains.

## 8. The invariant all of this violates

Cases A–G publish the **same API at the same URLs**. Measured through the gateway, per case
`case-{a..g}.example.com`:

| public path | HTTP | path the echo backend received |
|---|---|---|
| `/api/v1/api/api` | 200 | `/api` |
| `/api/v1/api` | 200 | `/` |
| `/api` | 404 | — |

Identical for a through g — the rewrites differ in placement and (in G) in value, but compose to
the same public-to-backend mapping, because only the deepest rewrite wins (case G proves it). The
stitched document exists only to describe that mapping, so:

> **Seven route configurations with a byte-identical public interface must produce a byte-identical
> stitched OpenAPI document.**

That is the cleanest statement of the defect, because it needs no reference to delegation
internals. It also fixes what "correct" means, per ApiDoc variant:

| ApiDoc declares (backend side) | Correct stitched paths | Cases | Measured |
|---|---|---|---|
| `/api`, `/api/{path}` | `/api/v1/api/api`, `…/{path}` | A, B, D, E, F, G | A/D/E/G `{}` · **B correct** · F 8 segments |
| `/`, `/{path}` | `/api/v1/api`, `…/{path}` | C | `{}` |

So case B is not "the lucky one" — it is the right answer, produced for the wrong reason (its
direct parent happens not to rewrite, §5). Six of the seven are wrong in two distinct ways, and no
status condition reports either.

**Case H is the deliberate counterexample, not part of the invariant.** It sets
`kgateway.dev/inherited-policy-priority: ShallowMergePreferParent` on the root, which flips the
data-plane winner to the root (`prefix_rewrite: /rw-root`, backend `/rw-root/foo`) — a *different*
public interface. Its stitched doc is nonetheless byte-identical to case G's (`{}`), because the
projector does not read that annotation at all. So H shows the converse failure: the interface
changed and the document did not follow it.

### 8a. Confirmed in the Envoy configuration

The invariant does not rest on probing behaviour — it is visible in the generated config.
`envoy-config-dump.json` in this directory has all eight cases deployed. Cases A–G each get **one**
virtual host with **one** route:

```
match:   path_separated_prefix: /api/v1/api
rewrite: ^/api/v1/api\/*  ->  /
cluster: kube_portal-repro_echo-{a..g}_80
```

Diffing the A–G virtual hosts with the case identifiers masked leaves exactly two differences,
neither of them behavioural: the cluster name (each case has its own Service, by design) and the
route's `name` string (case B's leaf rule lives on the `-product-v1` route, so its generated name
differs). Match type, prefix, regex, and substitution are identical across A–G. Case H alone
differs meaningfully — `prefix_rewrite: /rw-root` and no regex — because its annotation elected a
different winning rewrite; that is the intended contrast, not a violation.

```
jq --arg h case-a.example.com '.configs[]|select(.dynamic_route_configs)
   |.dynamic_route_configs[].route_config.virtual_hosts[]|select(.domains[0]==$h)' envoy-config-dump.json
```

The important observation: **a four-level delegation chain carrying up to four separate
`replacePrefixMatch: /` filters flattens into a single route with a single rewrite.** kgateway's
data-plane translation composes the whole chain correctly — including case F's four rewrites —
into one net public prefix `/api/v1/api` and one substitution, and it does not duplicate anything.

The ApiProduct controller does not consume that result. It re-walks the HTTPRoute graph itself
(§3) and arrives at six chain entries with six rewrites where the translator arrived at one. So
the two defects in §9 are not "the projector composes prefixes incorrectly" so much as **there are
two independent prefix-composition implementations, and only the data-plane one is correct.** The
answer the portal needs is already computed next door.

## 9. Root cause

Two independent defects, both in how the ancestor chain is turned into path projections.

**(1) Ancestor matches are used as if they were absolute, when under `inherit-parent-matcher` they
are relative.**

It is tempting to blame `inheritedChildPrefix` for reading only `delegationChain[0]`, but its
answer for the *own* match is locally correct. The anchor it computes expresses the child's
relative match in the coordinate space of requests **arriving at that child**, which is why it
switches on the direct parent's rewrite:

| direct parent | branch | returns | why that is right |
|---|---|---|---|
| no rewrite | `parentMatch.Path.Value` | the parent's public prefix | the parent forwards unchanged, so paths arriving at the child are still in public space |
| `ReplacePrefixMatch: /x` | `URLRewrite.ReplacePrefixMatch` | `/x` | the parent rewrites, so paths arriving at the child start at `/x` |

On a two-level chain both branches produce the correct result:

```
parent /shop (rw -> /)  ->  child /pets (inherit), Service.  Backend serves /pets.
  own pass:      anchor "/" (parent rewrites)  -> /pets survives unchanged
  chain[0] pass: parent /shop, rw -> /         -> prepend /shop  =>  /shop/pets   ✓
```

The error is one level further up. **Each `DelegationChain` entry carries that ancestor's raw
match, and under `inherit-parent-matcher` that match is itself relative to its own parent** —
`product-v1`'s `/api` really means `/api/v1/api`. `extractDelegationParentMatches` does no
composition; only the projected rule's own match is ever composed (§3b). So chain[0] anchors the
paths with a *relative* prefix and chain[1] then judges them against an *absolute* one. Any
non-rewriting ancestor above a rewriting hop rejects everything.

Note the failure is not caused by the rewrite target being `/`. With
`ReplacePrefixMatch: /internal` the anchor becomes `/internal` and the ApiDoc's `/api` fails on
the rule's *own* pass — even earlier. The `/` only moves the point of death.

**(2) `resolveDelegationParent` duplicates the accumulated chain at every hop** (§3a), giving
h(h+1)/2 passes for h ancestors. Silent while ancestors filter idempotently; visible as repeated
path segments as soon as they rewrite (§7).

**Trigger for the empty-paths symptom, stated generally:** the ApiProduct's targeted route
delegates onward, that hop carries a prefix rewrite, and at least one ancestor above the hop has
a non-root prefix and no rewrite. Remove any one of the three and it stitches. That is why
pointing the targeted route directly at the Service fixes it — it removes the hop.

Both are real defects, independent of the two configuration problems in the reported setup (the
`/api/v1` + relative `/api` double prefix, and the ApiDoc declaring public rather than backend
paths — §2a). Those change *which* wrong paths come out, not whether the pipeline collapses.

## 10. Suggested fixes

- **The chain loop needs a different shape, not a patched `inheritedChildPrefix`.** Simulated
  against cases A–F:

  | candidate fix | A | B | C | D | E | F |
  |---|---|---|---|---|---|---|
  | de-duplicate the chain **and** make every ancestor match absolute | ✓ | ✓ | ✓ | ✓ | ✓ | ✗ `/api/v1/api/v1/api/api` |
  | one composition: absolute public prefix + net rewrite, ancestors filter only | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |

  The first candidate is the obvious reading of root cause (1) and it is **not sufficient**: once
  each ancestor's prefix is absolute, applying them in sequence double-counts, because
  `product-v1`'s absolute prefix already contains the tenant's. N nested prefixes cannot be applied
  as N independent operations. The correct algorithm is a single projection — compose the absolute
  public prefix and the net backend prefix across the chain once, then strip and prepend once,
  which is exactly the shape the translator already emits (§8a). Ancestors then have nothing left
  to contribute; keeping them as pure filters is harmless but redundant.
- **`resolveDelegationParent`**: don't re-append the child's accumulated chain. `merged` should
  start from `pc` (or `cfg` should not be re-cloned as the base) so the chain has exactly one
  entry per ancestor. Cheap, self-contained, and worth doing on its own — with the duplication
  present, *any* future path-composition fix will still produce doubled segments.
- **`applyRouteMatches`**: don't assign an empty `result` silently. Signalling "this pass matched
  nothing" would let the ApiProduct controller warn instead of reporting
  `Ready=True (Accepted) "Successfully processed all versions"` over an unusable document. This
  is the smallest change and addresses the reporter's actual complaint: nothing told them
  anything was wrong.

## 11. Reproducing the traces

`./test.sh` prints the measured `paths` per case. `./simulate-projection.py` encodes the pipeline
above as a standalone simulation of `projection.Project` and reproduces all eight measured outcomes
exactly — including F's eight segments — from the route configuration alone, printing every pass.
