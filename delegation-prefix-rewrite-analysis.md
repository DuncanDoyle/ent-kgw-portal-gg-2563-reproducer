# HTTPRoute delegation + prefix rewrite in kgateway

How `delegation.kgateway.dev/inherit-parent-matcher: "true"` interacts with
`URLRewrite` / `ReplacePrefixMatch` when rewrites are configured at multiple levels of a
delegation chain.

Traced against kgateway OSS `main` (commit `e448e21dc0`). Ground-truth data-path measurements
from this reproducer (SEFK 2.2.4, live cluster).

---

## TL;DR

The common mental model — *parent matches `/api/v1`, rewrites, hands the rewritten path to
the child, child matches on that, rewrites again, …* — is **wrong**. Delegation is **not**
sequential in the data plane. There is no per-level re-matching or re-writing.

kgateway **flattens the entire delegation chain into one single Envoy route** at translation
time:

1. **The match is a concatenation** of every level's prefix (`path.Join` down the chain).
2. **All `URLRewrite` filters in the chain are gathered as policies**, ordered leaf→root, and
   **exactly one wins** — the deepest/leaf-most one. The rest are silently dropped.
3. The winning rewrite is applied against the **whole composed match prefix**, not against any
   single level's prefix.

Envoy sees exactly one match and one rewrite. That is why, in the reproducer, **cases A–G
produce an identical data path** — even case F, which puts a `ReplacePrefixMatch: /` on *every*
level. Stacking rewrites changes nothing on the wire because they do not stack. The one way to
change *which* rewrite wins is the `inherited-policy-priority` annotation (case H) — see the
override knob below.

---

## Worked example (the reproducer's chain)

```
root(/) ── tenant(/api/v1) ── product-v1(/api, rewrite ->/) ── product(/) ── Service
  │             │                     │                            │
  └─ inherit-parent-matcher on every child, so each match is RELATIVE to its parent
```

Composed match on the single flattened leaf route: `/` + `/api/v1` + `/api` + `/` = **`/api/v1/api`**.

Only `product-v1` carries a `ReplacePrefixMatch: /`. Because the replacement is `/`, kgateway
emits a **regex** rewrite that strips the *entire composed prefix*:

```
regex: ^/api/v1/api\/*   substitution: /
```

Measured data path (live cluster) — matches the regex exactly:

| public path         | regex match on `^/api/v1/api\/*` | backend receives |
|---------------------|----------------------------------|------------------|
| `/api/v1/api`       | `/api/v1/api` → `/`              | `/`              |
| `/api/v1/api/api`   | `/api/v1/api/` → `/`             | `/api`           |
| `/api`              | no match                         | 404              |

---

## The mechanism, step by step

### 1. Match composition — concatenation

With `inherit-parent-matcher: "true"`, `mergeParentChildRouteMatch` joins parent + child paths:

```go
// pkg/kgateway/translator/httproute/delegation_helpers.go:131
child.Path.Value = new(path.Join(*parent.Path.Value, *child.Path.Value))
```

Walked down the chain this produces one leaf route matching `/api/v1/api`. This is the
"prefix matcher is a concatenation of all prefix matchers in the chain" observation — confirmed.

### 2. The chain flattens to ONE Envoy route

Only the leaf rule (the one with the real Service `backendRef`) becomes an Envoy route. Each
output route keeps a back-pointer up the chain via `DelegatingParent`:

```go
// pkg/kgateway/translator/httproute/gateway_http_route_translator.go:137
DelegatingParent: delegatingParent,
```

(`flattenDelegatedRoutes` in `delegation.go` recurses the tree; the leaf carries the whole
ancestry as a linked list of `DelegatingParent`.)

### 3. Rewrites gathered leaf→root; leaf = highest priority

```go
// pkg/kgateway/translator/irtranslator/route.go:483-505
// AttachedPolicies ordered leaf→root; a policy earlier in the list has HIGHER priority.
attachedPolicies.Append(in.ExtensionRefs, in.AttachedPolicies)        // leaf rule-level
if in.Parent != nil { attachedPolicies.Append(in.Parent.AttachedPolicies) }  // leaf route-level
for delegatingParent != nil {                    // walk up: each ancestor LOWER priority
    hierarchicalPriority--
    attachedPolicies.AppendWithPriority(hierarchicalPriority, ...)
    delegatingParent = delegatingParent.DelegatingParent
}
```

The Gateway API `URLRewrite` filter is a **builtin policy**, so it rides this exact merge path:

```go
// pkg/krtcollections/builtin.go:819
case gwv1.HTTPRouteFilterURLRewrite:
    uw := convertURLRewriteIR(kctx, f.URLRewrite)   // -> urlRewriteIr{ PrefixReplace, FullReplace, HostRewrite }
```

### 4. Only ONE rewrite survives (leaf wins by default)

Builtin policies are applied **highest→lowest priority**, once per policy:

```go
// pkg/krtcollections/builtin.go:690-696
// ApplyForRoute is invoked per policy in order of priority from highest (child route
// policies) to lowest (parent).
```

The default merge strategy (no `inherited-policy-priority` annotation) is
`AugmentedShallow` = **prefer-child**, under which a field is settable only if currently empty:

```go
// pkg/pluginsdk/policy/merge.go — AugmentedShallowMerge / IsSettable
return isNil(p1) && !isNil(p2)   // set only if not already set
```

So the leaf's rewrite sets the path rewrite first; every ancestor's rewrite then finds it
already set (`isPathRewriteSettable == false`) and becomes a **no-op**. Leaf wins; ancestors
are discarded.

### 5. The winner rewrites the FULL composed prefix

The apply reads the *final route's* match, not its own level's prefix:

```go
// pkg/krtcollections/builtin.go:985-1013
path := outputRoute.GetMatch().GetPrefix()          // = "/api/v1/api", the COMPOSED prefix
if path != "" && u.PrefixReplace == "/" {
    // ReplacePrefixMatch: /  -> regex that strips the WHOLE composed prefix
    action.RegexRewrite = { Pattern: "^" + path + "\\/*", Substitution: "/" }
} else {
    action.PrefixRewrite = u.PrefixReplace           // Envoy prefix_rewrite: swaps matched prefix
}
```

Note the special case: `ReplacePrefixMatch: /` becomes a **RegexRewrite**
(`^<fullprefix>\/*` → `/`); any other value becomes a native Envoy **`prefix_rewrite`** that
swaps the matched prefix for that value.

---

## Answering the core question

**"How does `ReplacePrefixMatch` work when different values are set at different levels?"**

- The **deepest level that specifies a rewrite wins**; all ancestor rewrites are dropped.
- The winner strips the **entire composed match prefix** (e.g. `/api/v1/api`) and replaces it
  with *its own* `ReplacePrefixMatch` value.
- `ReplacePrefixMatch: /` → regex `^<fullprefix>\/*` → `/`. Any other value → native
  `prefix_rewrite`.
- Same value at every level (case F) ⇒ every candidate computes the identical regex from the
  same composed prefix ⇒ indistinguishable ⇒ identical data path.

**Override knob:** a parent can flip the winner by setting the annotation
`kgateway.dev/inherited-policy-priority` on that parent (Gateway or parent HTTPRoute). Values:
`ShallowMergePreferParent`, `ShallowMergePreferChild` (default), `DeepMergePreferParent`,
`DeepMergePreferChild` (`api/annotations/policy.go`). `ShallowMergePreferParent` maps to the
`OverridableShallow` merge strategy (`merge.go:96`), under which the annotated route's rewrite
overwrites whatever a deeper route already set — so that ancestor's rewrite wins instead of the
leaf. Absent the annotation the default is `ShallowMergePreferChild` and the leaf always wins.

### Measured confirmation (case G)

Case F cannot show *which* rewrite wins because every level uses the same value (`/`). Case G
(`routes/case-g-distinct-rewrites.yaml`) resolves that: it puts **distinct** values on each level
so the winner is observable —

```
root(/) rw ->/rw-root   tenant(/api/v1) rw ->/rw-tenant   product-v1(/api) rw ->/rw-pv1   product(/) rw ->/
```

Measured on the live SEFK 2.2.4 gateway:

| observation | value | verdict |
|---|---|---|
| `GET case-g.example.com/api/v1/api/foo` → backend `.path` | `/foo` | leaf's `/` won |
| Envoy route for `case-g` | `match /api/v1/api`, `regex_rewrite ^/api/v1/api\/* -> /` | byte-identical to cases A–F |

The backend receives `/foo`, not `/rw-pv1/foo`, `/rw-tenant/foo` or `/rw-root/foo`, and the emitted
substitution is `/`, not any `/rw-*` value. So the **deepest rewrite wins and all three ancestor
rewrites are dropped** — the "leaf wins by default" rule is now measured, not only code-traced.

Case H (`routes/case-h-prefer-parent.yaml`) is case G plus
`kgateway.dev/inherited-policy-priority: ShallowMergePreferParent` on the **root** route.
Measured, the winner flips:

| case | annotation | Envoy route | backend for `/api/v1/api/foo` | winner |
|---|---|---|---|---|
| G | none (default prefer-child) | `regex_rewrite ^/api/v1/api\/* -> /` | `/foo` | leaf (`/`) |
| H | `ShallowMergePreferParent` on root | `prefix_rewrite: /rw-root` | `/rw-root/foo` | root (`/rw-root`) |

So the annotation **flips the effective rewrite from the deepest to the annotated ancestor**, and
the emitted rewrite switches from `regex_rewrite` (the `/` special case) to a native
`prefix_rewrite` — confirming the override end to end. Still code-traced only: the exact behaviour
of `DeepMerge*` and of the annotation on a *mid-chain* route rather than the root.

---

## Concrete evidence: the generated Envoy config

Decoded from the reproducer's `envoy-config-dump.json` (the live SEFK 2.2.4 gateway). This is
the actual RDS output, and it confirms every claim above.

**Each case flattens to exactly ONE route** — not one route per delegation level. A 4-level
chain (`root → tenant → product-v1 → product`) yields a single Envoy route:

```
listener~80~case-a_example_com: 1 route(s)
listener~80~case-b_example_com: 1 route(s)
listener~80~case-c_example_com: 1 route(s)
listener~80~case-d_example_com: 1 route(s)
listener~80~case-e_example_com: 1 route(s)
listener~80~case-f_example_com: 1 route(s)
listener~80~case-g_example_com: 1 route(s)
listener~80~case-h_example_com: 1 route(s)
```

**Cases A–G are identical** on match + rewrite (only the target cluster differs). **Case H is the
one exception**: it carries `ShallowMergePreferParent` on its root, so the root's rewrite wins and
the route emits a `prefix_rewrite` instead of the `/`-special-case regex:

| vhost   | match (`path_separated_prefix`) | regex_rewrite pattern | substitution | prefix_rewrite |
|---------|---------------------------------|-----------------------|--------------|----------------|
| case-a  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-b  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-c  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-d  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-e  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-f  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-g  | `/api/v1/api`                   | `^/api/v1/api\/*`     | `/`          | —              |
| case-h  | `/api/v1/api`                   | —                     | —            | `/rw-root`     |

Cases G and H share A–F's composed match `/api/v1/api`; G confirms the default winner (leaf `/`),
H shows the `inherited-policy-priority` override flipping it to the root — see "Measured
confirmation" above.

**Case A** (rewrite on a single level, `product-v1`) — verbatim:

```json
{
  "match": { "path_separated_prefix": "/api/v1/api" },
  "route": {
    "prefix_rewrite": null,
    "regex_rewrite": {
      "pattern": { "regex": "^/api/v1/api\\/*" },
      "substitution": "/"
    },
    "cluster": "kube_portal-repro_echo-a_80"
  }
}
```

**Case F** (`ReplacePrefixMatch: /` on *every* one of the four levels) — verbatim, **byte-identical**
to case A apart from the cluster name:

```json
{
  "match": { "path_separated_prefix": "/api/v1/api" },
  "route": {
    "prefix_rewrite": null,
    "regex_rewrite": {
      "pattern": { "regex": "^/api/v1/api\\/*" },
      "substitution": "/"
    },
    "cluster": "kube_portal-repro_echo-f_80"
  }
}
```

What this proves, point by point:

- **Flattening** — 4 delegation levels → 1 Envoy route. There is no per-level route, hence no
  sequential per-level matching or rewriting on the wire.
- **Concatenation** — the match is the composed `/api/v1/api`, not any single level's prefix.
  (It surfaces as `path_separated_prefix`, kgateway's encoding for a Gateway API `PathPrefix`
  match, so the boundary is segment-aware — `/api/v1/apiXYZ` would not match.)
- **`ReplacePrefixMatch: /` → regex** — exactly `^/api/v1/api\/*` → `/`, stripping the *whole*
  composed prefix, as coded in `builtin.go:994-1005`.
- **Only one rewrite survives** — case F configures the rewrite four times yet the output is
  indistinguishable from case A's single rewrite. The leaf wins; the other three are dropped.
  Because they all replace with `/` against the same composed prefix, the winner is
  indistinguishable anyway — which is precisely why the data path is identical.

### Reproduce the decode

```bash
jq -r '.configs[]
  | select(."@type"|endswith("RoutesConfigDump"))
  | .dynamic_route_configs[]?.route_config.virtual_hosts[]?
  | select(.name|test("case-"))
  | "\(.name): match=\(.routes[0].match.path_separated_prefix)  "
    + "regex=\(.routes[0].route.regex_rewrite.pattern.regex)  "
    + "sub=\(.routes[0].route.regex_rewrite.substitution)"' \
  envoy-config-dump.json
```

---

## Caution: data plane ≠ portal projection

The reproducer's stitched-ApiDoc table shows case F producing a monster path
(`/api/v1/api/api/v1/api/api/api`). That is **not** the Envoy data path — it is the **portal
ApiDoc projector** (`internal/portal/openapi/projection/…`), a separate code path that runs the
*inverse* operation and has its own bugs. On the wire, F ≡ A. Keep the two firmly separate.

---

## Source references

| Concern | Location |
|---|---|
| Match concatenation (`inherit-parent-matcher`) | `pkg/kgateway/translator/httproute/delegation_helpers.go:117-142` |
| Delegation tree flattening | `pkg/kgateway/translator/httproute/delegation.go` |
| `DelegatingParent` back-pointer | `pkg/kgateway/translator/httproute/gateway_http_route_translator.go:137` |
| Chain policy gathering (leaf→root priority) | `pkg/kgateway/translator/irtranslator/route.go:476-548` |
| `URLRewrite` filter → builtin policy | `pkg/krtcollections/builtin.go:819`, `convertURLRewriteIR:1023` |
| Rewrite apply against composed match | `pkg/krtcollections/builtin.go:963-1015` |
| Merge strategy / `IsSettable` (prefer-child default) | `pkg/pluginsdk/policy/merge.go` |
| Apply order highest→lowest | `pkg/krtcollections/builtin.go:690-696` |
| Ground-truth curl measurements | reproducer `README.md` "Check the data path" |
