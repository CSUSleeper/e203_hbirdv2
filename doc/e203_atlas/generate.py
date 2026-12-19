#!/usr/bin/env python3
"""Build the E203 RTL atlas using Icarus Verilog and the Python standard library."""

from pathlib import Path
import csv
import json
import re
import subprocess
import tempfile

OUT = Path(__file__).resolve().parent
ROOT = OUT.parents[1]
TOP = 'e203_soc_top'
CPU = 'e203_cpu_top'
FLAGS = ['-g2005-sv', '-DDISABLE_SV_ASSERTION=1', '-Irtl/e203/core',
         '-Irtl/e203/perips', '-Irtl/e203/perips/apb_i2c']


def compile_rtl():
    files = []
    for project in ('e203_core.core', 'e203_soc.core'):
        files.extend(re.findall(r'^\s*-\s+(rtl/\S+\.v)\s*$', (ROOT / project).read_text(), re.M))
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'rtl'
        def run(*args):
            subprocess.run(['iverilog'] + FLAGS + list(args) + ['-o', str(path)] + files,
                           cwd=str(ROOT), check=True)
            return path.read_text(encoding='utf8', errors='replace')
        return run('-E'), run('-s', TOP), run('-s', CPU)


# Keep scopes from the compiler, including each generate iteration. The VVP
# backend records the elaborated width of every formal, including unused ones.
SCOPE = re.compile(r'^(S_\w+) \.scope (module|generate),? "([^"]+)" "([^"]+)" '
                   r'(\d+) (\d+)(?:, (\d+) (\d+) \d+, (S_\w+))?;')
PORT = re.compile(r'\s*\.port_info (\d+) /(\w+) (\d+) "([^"]+)";')
PARAM = re.compile(r'P_\w+ \.param/l "(\w+)" \d+ \d+ \d+, [^<]+<([01]+)>')


def hierarchy(vvp):
    files = re.findall(r'^\s*"([^"]+)";', vvp.split(':file_names ')[-1], re.M)
    scopes, nodes = {}, []
    for line in vvp.splitlines():
        m = SCOPE.match(line)
        if m:
            key, kind, inst, mod, src, row, definition, start, up = m.groups()
            parent, path, args = scopes.get(up, (None, '', {}))
            if up:
                assert parent is not None, line
            if kind == 'generate':
                scopes[key] = (parent, path + inst + '.', args.copy())
            else:
                current = dict(id=len(nodes), parent=parent, name=path+inst, module=mod,
                               file=files[int(definition or src)], start=int(start or row),
                               line=int(row), ports=[], gen=args)
                scopes[key] = (len(nodes), '', {})
                nodes.append(current)
        elif '.port_info ' in line:
            index, direction, width, name = PORT.match(line).groups()
            assert int(index) == len(current['ports'])
            current['ports'].append([name, direction.lower(), int(width)])
        elif '.param/l ' in line and 'key' in locals() and kind == 'generate':
            var = PARAM.match(line)
            if var and path.endswith('[{}].'.format(int(var[2], 2))):
                scopes[key][2][var[1]] = int(var[2], 2)
    assert len(nodes) == vvp.count('.scope module') and len(nodes) > 1
    assert sum(len(n['ports']) for n in nodes) == vvp.count('.port_info ')
    return nodes


def split_args(src, offset):
    """Top-level comma-separated fields, preserving line numbers."""
    depth, begin = 0, offset + 1
    assert src[offset] == '('
    for token in re.finditer(r'"(?:\\.|[^"\\])*"|[(){}\[\],]', src[begin:]):
        t, pos = token[0], offset + 1 + token.start()
        if not depth and t in ',)':
            raw = src[begin:pos]
            yield ' '.join(raw.split()), src.count('\n', 0, begin+len(raw)-len(raw.lstrip()))
            if t == ')':
                return
            begin = pos+1
        elif t in '([{':
            depth += 1
        elif t in ')]}':
            depth -= 1
    raise ValueError(src[offset:offset+100])


def get_modules(pp):
    clean = re.sub(r'//[^\n]*|/\*.*?\*/', lambda m: ' ' + '\n'*m[0].count('\n'), pp, flags=re.S)
    return {m[1]: m[0] for m in re.finditer(r'\bmodule\s+(\w+)\b.*?\bendmodule\b', clean, re.S)}


def attach(nodes, modules):
    # Match each *active* instance at its exact source line, not just by name.
    decls = {}
    for n in nodes:
        mod, formals = n['module'], n['ports']
        src = modules[mod]
        if mod not in decls:
            header = src[:src.index(';')]
            decls[mod] = {}
            for name, direction, width in formals:
                match = re.search(r'\b' + re.escape(name) + r'\b', header)
                assert match, (mod, name)
                decls[mod][name] = n['start'] + header.count('\n', 0, match.start())
        if n['parent'] is None:
            for p in formals:
                p.extend([decls[mod][p[0]], None, None])
            continue
        parent = nodes[n['parent']]
        src = modules[parent['module']]
        inst = n['name'].split('.')[-1]
        hits = [m for m in re.finditer(r'\b' + re.escape(inst) + r'\s*\(', src)
                if parent['start'] + src.count('\n', 0, m.start()) == n['line']]
        assert len(hits) == 1, (parent['module'], n['line'], inst,
                                [parent['start']+src.count('\n',0,m.start())
                                 for m in re.finditer(r'\b'+re.escape(inst)+r'\s*\(', src)])
        binds = {}
        for i, (term, at) in enumerate(split_args(src, hits[0].end()-1)):
            if term.startswith('.'):
                m = re.fullmatch(r'\.(\w+)\s*\((.*)\)', term)
                assert m, (inst, term)
                pin, expr = m[1], m[2].strip()
            else:
                pin, expr = formals[i][0], term
            assert pin not in binds, (mod, pin)
            binds[pin] = [expr, parent['start']+at]
        for p in formals:
            p.append(decls[mod][p[0]])
            p.extend(binds.pop(p[0], [None, None]))
        assert not binds, (inst, binds)


def paths(nodes):
    result = []
    for n in nodes:
        result.append((result[n['parent']]+'.' if n['parent'] is not None else '')+n['name'])
    assert len(result) == len(set(result))
    return result


def extract():
    pp, soc, cpu = compile_rtl()
    modules = get_modules(pp)
    nodes = hierarchy(soc)
    attach(nodes, modules)
    core = hierarchy(cpu)
    attach(core, modules)
    cpu_root = next(n['id'] for n in nodes if n['module'] == CPU)
    prefix = paths(nodes)[cpu_root]
    def signature(nodes, prefix):
        return {path[len(prefix):]: (n['module'], [p[:4] for p in n['ports']])
                for n, path in zip(nodes, paths(nodes)) if path.startswith(prefix)}
    assert signature(nodes, prefix) == signature(core, CPU)
    for scope in (nodes, core):
        print(scope[0]['module'],len(scope),'instances',len({n['module'] for n in scope}),
              'types',sum(len(n['ports']) for n in scope),'pins')
    print('Unspecified', [(n['module'],p[0]) for n in nodes[1:] for p in n['ports'] if p[4] is None][:40])
    print('Generate example',next(n for n in nodes if 'regfile[' in n['name']))
    return nodes


if __name__ == '__main__':
    nodes = extract()
    for n in nodes[1:]:
        parent = nodes[n['parent']]['module']
        if parent.startswith('e203_') and not n['module'].startswith('sirv_gnrl_dff'):
            print(parent,n['name'],n['module'],len(n['ports']))
