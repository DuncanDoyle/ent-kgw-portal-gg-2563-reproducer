#!/usr/bin/env python3
"""Simulate SEFK 2.2.4 projection.Project for the reproducer's cases, incl. the
duplicated DelegationChain produced by resolveDelegationParent."""
import posixpath

def trim(p):  return p[:-1] if p.endswith("/") else p
def isroot(p): return p == "" or p == "/"
def norm(p):  return "/" if p == "" else p

class M:  # RouteMatch
    def __init__(self, path, rewrite=None):
        self.path, self.rewrite = path, rewrite   # rewrite = replacePrefixMatch or None

def project_one(p, m):
    """returns (newpath, include)"""
    prefix = trim(m.path)
    if m.rewrite is None:
        if isroot(prefix): return p, True
        if p.startswith(prefix):
            suf = p[len(prefix):]
            if suf == "" or suf.startswith("/"): return p, True
        return p, False
    rp = trim(m.rewrite)
    if isroot(rp):                              # root replacement -> prepend gateway prefix
        if isroot(p): return norm(prefix), True
        return prefix + p, True
    if p.startswith(rp):
        suf = p[len(rp):]
        if suf == "" or suf.startswith("/"): return norm(prefix + suf), True
    return p, False

def apply_matches(paths, matches):
    out = []
    for p in paths:
        for m in matches:
            np, inc = project_one(p, m)
            if inc and np not in out: out.append(np)
    return out

def inherited_child_prefix(chain):
    if not chain: return ""
    pm = chain[0][0]
    if pm.rewrite is None: return pm.path
    return pm.rewrite

def run(name, doc_paths, own, chain):
    prefix = inherited_child_prefix(chain)
    own_eff = [M(own.path, own.rewrite)]
    if prefix not in ("", "/"):
        # Go's path.Join concatenates then Cleans — unlike posixpath.join it does NOT
        # discard the first element when the second is absolute.
        own_eff = [M(posixpath.normpath(prefix + "/" + own.path), own.rewrite)]
    paths = list(doc_paths)
    trace = [("own %s (rw=%s)" % (own_eff[0].path, own_eff[0].rewrite), None)]
    paths = apply_matches(paths, own_eff)
    trace[-1] = (trace[-1][0], list(paths))
    for i, lvl in enumerate(chain):
        paths = apply_matches(paths, lvl)
        trace.append(("chain[%d] %s (rw=%s)" % (i, lvl[0].path, lvl[0].rewrite), list(paths)))
    print("=== %s" % name)
    for label, res in trace:
        print("   %-34s -> %s" % (label, res if res else "{}  EMPTY"))
    print("   FINAL: %s\n" % (paths if paths else "{}"))
    return paths

PUB = ["/api", "/api/{path}"]
BAK = ["/", "/{path}"]

# ---- case A: root(/) tenant(/api/v1) product-v1(/api, rw /) product(/)
T  = [M("/api/v1")]
PV1= [M("/api", "/")]
ROOT=[M("/")]
CHAIN_4LVL = [PV1, PV1, T, PV1, T, ROOT]     # duplicated as resolveDelegationParent builds it
run("A", PUB, M("/"), CHAIN_4LVL)
run("C", BAK, M("/"), CHAIN_4LVL)
# ---- case B: product-v1 carries the Service; chain = [T,T,ROOT]
run("B", PUB, M("/api", "/"), [T, T, ROOT])
# ---- case D: leaf rewrites
run("D", PUB, M("/", "/"), CHAIN_4LVL)
# ---- case E: leaf + root rewrite
ROOT_RW = [M("/", "/")]
run("E", PUB, M("/", "/"), [PV1, PV1, T, PV1, T, ROOT_RW])
# ---- case F: every level rewrites
T_RW = [M("/api/v1", "/")]
run("F", PUB, M("/", "/"), [PV1, PV1, T_RW, PV1, T_RW, ROOT_RW])
# ---- what F would give WITHOUT the chain duplication (3 entries)
run("F (no duplication, hypothetical)", PUB, M("/", "/"), [PV1, T_RW, ROOT_RW])
# ---- case G: distinct rewrite per level, deepest is "/". Leaf's direct parent (product-v1)
#      rewrites to /rw-pv1, so inherited_child_prefix anchors the leaf at /rw-pv1 (not /).
#      NB: this simulates only the PROJECTOR (buggy). The data plane keeps ONE rewrite; the
#      projector applies all of them — that divergence is the whole point of the case.
PV1_G  = [M("/api", "/rw-pv1")]
T_G    = [M("/api/v1", "/rw-tenant")]
ROOT_G = [M("/", "/rw-root")]
run("G", PUB, M("/", "/"), [PV1_G, PV1_G, T_G, PV1_G, T_G, ROOT_G])
# ---- case H: case G + kgateway.dev/inherited-policy-priority=ShallowMergePreferParent on root.
#      The data plane flips the winner to the root; the 2.2.4 projector ignores the annotation,
#      so its input and output are identical to G.
#      This script models the 2.2.4 projector only. case-h-doc now declares /rw-root/from-root
#      plus decoys rather than PUB; the fixed projector publishes /api/v1/api/from-root.
run("H (projector ignores the priority annotation; == G)", PUB, M("/", "/"),
    [PV1_G, PV1_G, T_G, PV1_G, T_G, ROOT_G])
