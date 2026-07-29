# Envoy request rewriting vs. Portal ApiDoc projection

Two things use the *same* HTTPRoute fields to do *opposite* jobs. Getting them straight explains
almost every surprise in a stitched ApiDoc.

## The one idea

| | Runs | Direction | Input | Output |
|---|---|---|---|---|
| **Envoy** | per request, in the data plane | public → backend | the URL a client called | the path the backend receives |
| **Projector** | per OpenAPI path, in the ApiProduct controller | backend → public | a key in the spec's `paths` map | the path the portal advertises |

An OpenAPI spec describes what **the backend process serves**. A portal must advertise what **a
client calls**. Those differ by exactly the route's rewrite — so building the portal document
means *undoing* the rewrite. The projector is the inverse of the data plane.

## The two strings

Both directions use the same two values from the HTTPRoute rule:

```yaml
matches:
  - path:
      type: PathPrefix
      value: /httpbin/v1          # PUBLIC side — what a client types
filters:
  - type: URLRewrite
    urlRewrite:
      path:
        type: ReplacePrefixMatch
        replacePrefixMatch: /     # BACKEND side — what the backend receives
```

```
Envoy, per request        (public -> backend)
    GET /httpbin/v1/get   --strip the MATCH  /httpbin/v1--  --prepend the REWRITE /--   ->  /get

Projector, per spec path  (backend -> public)
        /get              --strip the REWRITE /--  --prepend the MATCH /httpbin/v1-->  /httpbin/v1/get
```

Same two strings, roles swapped. In code the projector's signature says it outright:
`projectPathForPrefixMatch(backendPath, gatewayPrefix, rewrite)` — `backendPath` is a key from
the spec, `gatewayPrefix` is the match value.

## Strip, prepend, or drop

Every projection pass strips a backend-side prefix and prepends a public-side prefix. **The strip
is also the test:** a spec path that does not start with the backend-side prefix is not served by
this route, so it is dropped from the document.

| Rewrite on the rule | Strips (backend side) | Prepends (public side) | Net effect on the spec's paths |
|---|---|---|---|
| none | the match prefix itself | the match prefix | **filter** — kept unchanged, or dropped |
| `ReplacePrefixMatch: /x` | `/x` | the match prefix | swap `/x` for the match prefix |
| `ReplacePrefixMatch: /` | `""` | the match prefix | **prepend** — nothing can ever be dropped |
| `ReplaceFullPath: /f` | exact `/f` only | the match prefix | keep that one path, rename it |

Two degenerate cases are worth memorising:

- **No rewrite** strips and prepends the *same* string, so surviving paths come out unchanged and
  the only visible behaviour is the filter.
- **`ReplacePrefixMatch: /` on a rule whose match is also `/`** is a **no-op**. The match prefix
  is trimmed of its trailing slash, so `/` becomes `""` and the pass prepends nothing.

Consequence: a rewriting rule can never reject a path; only a non-rewriting rule with a real
prefix can.

## What this means for writing ApiDocs

**Describe the paths the backend serves, not the public URLs.** If a route publishes a service at
`/shop/v1` and rewrites to `/`, the spec should say `/pets`, not `/shop/v1/pets`. Projection adds
the public prefix itself.

Declaring public paths gives you a doubled prefix, which is easy to spot once you know it:

```
spec says          /shop/v1/pets     (public paths — the mistake)
projector strips   /                 (the rewrite target — nothing removed)
projector prepends /shop/v1          (the match)
portal advertises  /shop/v1/shop/v1/pets
```

The paths are also relative to the `servers:` block, which the controller fills in from the
Gateway listener and route hostnames. So the URL Swagger UI's *Try it out* actually calls is
`server URL + projected path` — a projection error is not cosmetic; it produces a document whose
buttons 404.

## Delegation

With `HTTPRoute` delegation the public prefix is spread over several routes, and
`delegation.kgateway.dev/inherit-parent-matcher: "true"` makes each child's match *relative* to its
parent's delegation point. Two things have to be resolved before anything can be projected: the
**absolute public prefix** (the `path.Join` of all the ancestors' matches) and the **effective
rewrite**. The rewrites do **not** stack: exactly one wins — the deepest (leaf-most) by default,
or the one on the route carrying `kgateway.dev/inherited-policy-priority: ShallowMergePreferParent`
if set — and it strips the *whole* composed prefix. (Measured: reproducer cases G and H, see
[`delegation-prefix-rewrite-analysis.md`](delegation-prefix-rewrite-analysis.md).)

**The data plane does exactly that, once.** A four-level chain — even one carrying a
`replacePrefixMatch` on all four routes — is translated into a *single* Envoy route with a single
match and a single rewrite (all but the winning `replacePrefixMatch` are dropped). There is no
per-level residue in the generated config.

**The projector does not.** It applies the strip/prepend operation once for the rule being
projected and then **once per delegation ancestor**, innermost first, each pass re-projecting the
previous pass's output. Two consequences:

1. **A path must survive every level.** Any single pass whose strip fails drops that path, and if
   all paths are dropped the document is written with `paths: {}` — while `components` still
   merges, which is the signature to look for.
2. **Only the projected rule's own match gets composed.** Each ancestor's match is used as
   written, so an ancestor that is *itself* relative to a prefix-bearing parent is treated as
   absolute — which is how `paths: {}` happens on a configuration that routes traffic perfectly
   well.

That per-ancestor shape is itself the defect, not the intended design. It is correct only while
every ancestor's raw match already equals its absolute public prefix. This example satisfies that
and projects correctly:

```
root(/) -> tenant(/shop) -> product(/v1, rewrite -> /) -> Service     spec: /pets
                             ^ has the Service, so this is the projected rule
  own pass:  anchor /shop (tenant does not rewrite) + /v1  =>  prepend /shop/v1  ->  /shop/v1/pets
  tenant, root passes: filters, both pass                              ->  /shop/v1/pets   ✓
```

Add one delegation level and the same API empties out, because `product`'s `/v1` is now an
*ancestor* and nothing composes it with `/shop`:

```
root(/) -> tenant(/shop) -> product(/v1, rewrite -> /) -> leaf(/) -> Service     spec: /pets
                                                          ^ now the projected rule
  own pass:      anchor / (product rewrites)             ->  /pets
  product pass:  prepend /v1  (relative! should be /shop/v1)  ->  /v1/pets
  tenant pass:   filter on /shop — /v1/pets fails        ->  {}   EMPTY
```

## Debugging checklist

The stitched document lives on the generated ApiDoc, so you can read exactly what the UI renders:

```
kubectl -n <ns> get apidoc <product>-v1 -o jsonpath='{.spec.source.stitched.content}' | jq '.paths | keys'
```

- `paths: {}` **but `components` populated** → the ApiDoc was matched and merged; a projection
  pass rejected everything. Walk the chain and find the first non-rewriting level with a real
  prefix.
- **Paths present but with a repeated prefix** (`/shop/v1/shop/v1/...`) → the ApiDoc is declaring
  public paths instead of backend paths, or a prefix is being applied more than once.
- **Paths present but the portal's Try-It 404s** → compare the advertised path against what the
  gateway actually serves; curl the backend through the gateway and look at the path the backend
  reports.
- **A green status proves nothing.** A zero-path stitch still reports
  `Ready=True (Accepted) "Successfully processed all versions"`.

## Known defects in this area (SEFK 2.2.4)

Measured, with per-pass traces, in [WHY-CASE-A-VS-B.md](WHY-CASE-A-VS-B.md):

1. **Ancestor matches are treated as absolute when they are relative.** Only the projected rule's
   own match is composed (by `inheritedChildPrefix`, which is correct for that job); each
   `DelegationChain` entry carries the ancestor's raw match. In a chain deeper than two levels one
   pass anchors the paths relatively and the next judges them absolutely → `paths: {}`.
2. `resolveDelegationParent` re-appends the accumulated delegation chain at every hop, so the
   projector runs h(h+1)/2 passes for h ancestors. Harmless while ancestors filter (filtering is
   idempotent); once they rewrite, each duplicate prepends its prefix again.

Note that fixing (1) by absolutising every ancestor match is **not** sufficient — nested prefixes
then get applied more than once. The composition has to happen once, which is the shape the data
plane already produces.
