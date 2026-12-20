"""Compare two parity.py outputs case by case.

Usage: parity_diff.py <before.jsonl> <after.jsonl>

Errors are compared by kind; their detail text is backend wording.
"""
import json
import sys


def load(p):
    return {r["case"]: r for r in map(json.loads, open(p))}


def norm(part):
    if "error" in part:
        e = part["error"]
        return {"error": e.get("kind", e)}
    return part


a, b = load(sys.argv[1]), load(sys.argv[2])
same = 0
for case in a:
    ra, rb = a[case], b.get(case)
    if rb is None:
        print(f"## {case}: missing from {sys.argv[2]}")
        continue
    diffs = []
    for key in ("info", "x"):
        na, nb = norm(ra[key]), norm(rb[key])
        if na == nb:
            continue
        if "error" in na or "error" in nb:
            diffs.append(f"  {key}: {json.dumps(na, ensure_ascii=False)[:160]}\n   -> {json.dumps(nb, ensure_ascii=False)[:160]}")
            continue
        for field in sorted(set(na) | set(nb)):
            if field in ("entries", "tree"):
                sa = {json.dumps(x, ensure_ascii=False) for x in na.get(field, [])}
                sb = {json.dumps(x, ensure_ascii=False) for x in nb.get(field, [])}
                for x in sorted(sa - sb):
                    diffs.append(f"  {key}.{field} - {x}")
                for x in sorted(sb - sa):
                    diffs.append(f"  {key}.{field} + {x}")
            elif na.get(field) != nb.get(field):
                diffs.append(f"  {key}.{field}: {na.get(field)!r} -> {nb.get(field)!r}")
    if diffs:
        print(f"## {case}")
        print("\n".join(diffs))
    else:
        same += 1
print(f"\n{same} of {len(a)} cases identical")
