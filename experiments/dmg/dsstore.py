"""Reads a .DS_Store (Finder's Bud1 B-tree) and prints its records:
the window (bwsp), icon view (icvp, with the background alias resolved
to its path on the volume) and each icon's position (Iloc).

Usage: python3 -I dsstore.py <volume>/.DS_Store
"""
import struct, sys, plistlib
def parse(data):
    assert data[4:8] == b'Bud1', 'not a .DS_Store'
    off, size, off2 = struct.unpack('>III', data[8:20])
    def block(addr):
        o = (addr & ~0x1f) + 4
        return data[o:o + (1 << (addr & 0x1f))]
    root = data[off + 4: off + 4 + size]
    count, _ = struct.unpack('>II', root[:8])
    addrs = list(struct.unpack('>%dI' % count, root[8:8 + 4 * count]))
    p = 8 + 4 * ((count + 255) // 256 * 256)
    ndirs, = struct.unpack('>I', root[p:p + 4]); p += 4
    dirs = {}
    for _ in range(ndirs):
        n = root[p]; name = root[p + 1:p + 1 + n].decode(); p += 1 + n
        dirs[name], = struct.unpack('>I', root[p:p + 4]); p += 4
    master = block(addrs[dirs['DSDB']])
    top, = struct.unpack('>I', master[:4])
    recs = []
    def rec(b, q):
        ln, = struct.unpack('>I', b[q:q + 4]); q += 4
        name = b[q:q + 2 * ln].decode('utf-16-be'); q += 2 * ln
        code, typ = b[q:q + 4].decode(), b[q + 4:q + 8].decode(); q += 8
        if typ == 'long' or typ == 'shor': v, = struct.unpack('>I', b[q:q + 4]); q += 4
        elif typ == 'bool': v = b[q] != 0; q += 1
        elif typ in ('blob',): ln, = struct.unpack('>I', b[q:q + 4]); v = b[q + 4:q + 4 + ln]; q += 4 + ln
        elif typ == 'ustr': ln, = struct.unpack('>I', b[q:q + 4]); v = b[q + 4:q + 4 + 2 * ln].decode('utf-16-be'); q += 4 + 2 * ln
        elif typ == 'type': v = b[q:q + 4].decode(); q += 4
        elif typ in ('comp', 'dutc'): v, = struct.unpack('>Q', b[q:q + 8]); q += 8
        else: raise ValueError(typ)
        return (name, code, typ, v), q
    def node(i):
        b = block(addrs[i])
        P, n = struct.unpack('>II', b[:8]); q = 8
        for _ in range(n):
            if P:
                child, = struct.unpack('>I', b[q:q + 4]); q += 4
                node(child)
            r, q = rec(b, q); recs.append(r)
        if P: node(P)
    node(top)
    return recs
def alias_posix(a):
    # Alias v2/v3: tagged fields after a fixed header; tag 18 = POSIX path from the volume root.
    q = 150 if struct.unpack('>H', a[6:8])[0] == 2 else 58
    while q + 4 <= len(a):
        tag, ln = struct.unpack('>hH', a[q:q + 4])
        if tag == -1: break
        v = a[q + 4:q + 4 + ln]
        if tag == 18: return v.decode('utf-8')
        q += 4 + ln + (ln & 1)
for name, code, typ, v in parse(open(sys.argv[1], 'rb').read()):
    if typ == 'blob' and v[:6] == b'bplist':
        d = plistlib.loads(v)
        if 'backgroundImageAlias' in d: d['backgroundImageAlias'] = 'posix=' + str(alias_posix(d['backgroundImageAlias']))
        print(repr(name), code, d)
    elif code == 'Iloc':
        x, y = struct.unpack('>II', v[:8]); print(repr(name), 'Iloc', (x, y))
    else:
        print(repr(name), code, typ, v if typ != 'blob' else ('%d bytes' % len(v)))
