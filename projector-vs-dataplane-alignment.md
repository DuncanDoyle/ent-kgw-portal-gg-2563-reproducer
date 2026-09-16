# The Portal ApiDoc projector does not match kgateway's delegation semantics

Source material for a GitHub issue against the Portal ApiProduct controller (the OpenAPI path
projector, `internal/portal/openapi/projection/…`). Compares the projector's model of HTTPRoute
delegation + prefix rewrite against how kgateway's data-plane translator actually behaves.

- Data-plane semantics (authoritative): [`delegation-prefix-rewrite-analysis.md`](delegation-prefix-rewrite-analysis.md), traced against kgateway OSS `main` and confirmed on a live SEFK 2.2.4 gateway.
- Projector behaviour: [`WHY-CASE-A-VS-B.md`](WHY-CASE-A-VS-B.md), per-pass traces on the same cluster, plus the projector source (`projection.go`, `extractor.go`, `route_rule_apidoc.go`).

## Verdict

**Not aligned — at the level of the model, not the details.** The data plane composes a delegation
chain into **one** match and **one** rewrite. The projector treats the chain as a **sequence of
independent per-level rewrites** — the precise mental model the data-plane analysis explicitly
refutes ("Delegation is *not* sequential in the data plane. There is no per-level re-matching or
re-writing."). The two agree only in the degenerate case of a two-level chain whose single rewrite
sits on the direct parent (reproducer case B). Every deeper or multi-rewrite configuration
diverges, and the divergence is what produces the customer-visible `paths: {}`.

## The two models side by side

**Data plane** (one route, computed once):

```
match   = path.Join(root, tenant, product-v1, product)     // concatenation of ALL prefixes
rewrite = the single winning URLRewrite in the chain        // leaf wins by default
          applied against the WHOLE composed match prefix
```

**Projector** (`projection.go:145-152`, one pass per level):

```go
applyRouteMatches(model, opts.Matches)            // the leaf, its own match pre-composed
                                                  //   with its DIRECT parent only (extractor.go)
for _, parentMatches := range opts.DelegationChain {
    applyRouteMatches(model, parentMatches)       // one more pass per ancestor, each stripping /
}                                                 //   prepending ITS OWN level's raw prefix
```

Each `applyRouteMatches` pass rebuilds `Paths.PathItems` from scratch, stripping the pass's
rewrite target and prepending the pass's match prefix. It is a pipeline of N+1 independent
strip/prepend operations where the data plane has a single composition.

## Where they diverge

### 1. Sequential per-level rewriting vs. one composition (the root misalignment)

- **Data plane:** the four-level chain becomes one Envoy route: `match /api/v1/api`,
  `regex_rewrite ^/api/v1/api\/* -> /`. No per-level residue.
- **Projector:** applies the rewrite once per level, innermost → outermost, each pass
  re-projecting the previous pass's output.

Everything below is a consequence of this one difference.

### 2. Every rewrite is applied vs. exactly one wins

- **Data plane:** all `URLRewrite` filters in the chain are gathered as builtin policies and
  merged; under the default (prefer-child / `AugmentedShallow`) **the deepest rewrite wins and
  every ancestor rewrite is silently dropped**. Case F puts `ReplacePrefixMatch: /` on all four
  levels and the wire result is byte-identical to case A's single rewrite.
- **Projector:** honours *every* level's rewrite. Case F prepends a prefix on every rewriting
  pass, yielding `/api/v1/api/api/v1/api/api/api` — eight segments for a chain the data plane
  collapsed to `/api/v1/api`. The projector must apply **at most one** rewrite from the chain; it
  applies all of them.

### 3. Policy priority / `inherited-policy-priority` — fixed in #2634

- **Data plane:** which rewrite wins is a merge decision. Default is prefer-child (leaf).
  A parent can set `delegation.kgateway.dev/inherited-policy-priority` to flip it to prefer-parent,
  so an ancestor's rewrite wins instead.
- **Projector before #2634:** no merge model; ignored the annotation.
- **Projector after #2634:** picks the same winner as the translator.

  **Measured (case H).** Case H is case G plus `ShallowMergePreferParent` on the root. On the wire
  the root wins: `prefix_rewrite: /rw-root`, backend receives `/rw-root/...`. `case-h-doc` declares
  one path under the root rewrite and three under losing targets:

  | declared | stitched |
  |---|---|
  | `/rw-root/from-root` | `/api/v1/api/from-root` |
  | `/rw-pv1/from-pv1` | dropped |
  | `/from-leaf` (the winner in case G) | dropped |
  | `/api` | dropped |

  `GET /api/v1/api/from-root` reaches the backend as `/rw-root/from-root`. Status `Accepted`.
  Same result on main (nightly 2026-09-16) and 2.3.x (`65361a5d`).

  With the original doc (`/api`, `/api/{path}`) the result was `{}` both before and after the fix:
  before because the annotation was ignored, after because neither path is under `/rw-root`.

### 4. Rewrite scope: whole composed prefix vs. per-level prefix

- **Data plane:** the winning rewrite strips the **entire composed match prefix**
  (`/api/v1/api`), not any single level's prefix.
- **Projector:** each pass strips only that pass's own `replacePrefixMatch` and prepends that
  pass's own match value. Even the leaf pass — whose match is composed with the *direct* parent
  only (`inheritedChildPrefix`, `extractor.go:28`) — never sees the full composed prefix. Ancestor
  passes use raw relative matches, so a relatively-anchored path is then judged against an
  absolute ancestor prefix and dropped (reproducer case A: `/api/api/api` tested against
  `/api/v1`, `CutPrefix` fails, document emptied).

### 5. `ReplacePrefixMatch: /` regex semantics not modelled

- **Data plane:** `ReplacePrefixMatch: /` emits an Envoy `regex_rewrite` `^<composed>\/* -> /`
  (segment-aware, tolerant of the trailing slash); any other value emits a native
  `prefix_rewrite` swapping the matched composed prefix.
- **Projector:** `applyPrefixMatchRewrite` models `ReplacePrefixMatch` as plain string
  concatenation per level. Adequate for a single route, wrong along a chain and at the
  trailing-slash boundary.

## Where they agree

- **`path.Join` composition primitive.** `mergeInheritedParentPrefix` (`extractor.go`) uses the
  same `path.Join` the translator uses — but applies it once (leaf ↔ direct parent) instead of
  down the whole chain.
- **Segment-boundary matching.** The projector's `CutPrefix` + `suffix == "" || strings.HasPrefix(suffix, "/")`
  check matches the translator's `path_separated_prefix` semantics: `/api` does not match
  `/apiXYZ`.
- **The inverse relationship in principle.** Projecting a backend path to a public path is
  correctly the inverse of the data-plane rewrite. The projector gets the *concept* right; it
  gets the *multi-level composition* wrong.

## What a correct projector must do

Derived directly from the data-plane spec — this is the "one composition" shape already suggested
in `WHY-CASE-A-VS-B.md` §10 and `ENGINEERING-BRIEF.md` §6, now with the winner-selection rule the
new analysis pins down:

1. **Compose the absolute public prefix once:** `path.Join` of every level's match, root → leaf.
2. **Select the single effective rewrite** the way the translator does — deepest rewrite wins by
   default, `inherited-policy-priority` flips to the outermost. Not an accumulation of rewrites;
   one winner.
3. **Project each spec path once:** strip the winning rewrite's target, prepend the composed public
   prefix. One strip, one prepend — no per-ancestor pipeline.

For the reproducer chain this yields `/api/v1/api` + the backend path, matching the data plane and
every one of the seven equivalent configurations (A–G).

The design question this raises (already in the brief): the correct behaviour *is* what the
translator emits — one match, one rewrite, per route, with duplicates collapsed and the winner
already chosen. Two independent implementations of prefix composition will keep diverging.
Consuming the translated route/IR, or factoring the composition into shared code, removes the
divergence at the source rather than re-deriving it.

## New facts this analysis contributes beyond the existing defect write-up

The earlier docs established *that* the projector diverges and named two defects (ancestor matches
treated as absolute; chain duplicated quadratically). This comparison adds the authoritative
*specification* the fix must target:

- Delegation flattens to **one** match + **one** rewrite; it is **not** sequential.
- **Exactly one** rewrite in a chain is effective; ancestors are dropped (so accumulating rewrites,
  which is what the projector does, is wrong by construction — the chain-duplication bug is moot in
  the data plane because rewrites do not stack there at all). **Measured** in reproducer case G:
  distinct rewrites per level, leaf `/`, and the backend receives `/foo` with Envoy emitting
  `^/api/v1/api\/* -> /` — the deepest rewrite wins, all ancestors dropped. (The projector still
  empties case G, confirming the divergence.)
- The winner is chosen by **policy-merge priority** (default prefer-child = deepest wins, measured
  in case G), overridable via `inherited-policy-priority` — a knob the projector does not model.
- The winner strips the **whole composed prefix**, and `ReplacePrefixMatch: /` is a **regex**
  rewrite, not concatenation.

## Sources

| Claim | Reference |
|---|---|
| Match = concatenation of all prefixes | `delegation-prefix-rewrite-analysis.md` §1; `delegation_helpers.go:131` |
| Chain flattens to one Envoy route | analysis §2, §"Concrete evidence"; live config dump |
| Exactly one rewrite wins (leaf default) | analysis §3–4; `builtin.go:690-696`, `merge.go` |
| Winner strips whole composed prefix; `/` → regex | analysis §5; `builtin.go:985-1013` |
| `inherited-policy-priority` override | analysis §"Answering the core question" |
| Projector = N+1 sequential passes | `projection.go:145-152` |
| Per-pass strip/prepend, per-level prefix | `projection.go:225-352` (`applyPrefixMatch`, `applyPrefixMatchRewrite`) |
| Leaf composed with direct parent only | `extractor.go:28`; `route_rule_apidoc.go:300` |
| Measured eight-case outcomes | `WHY-CASE-A-VS-B.md` §4–7; `README.md` |
