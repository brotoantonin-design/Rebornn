#!/usr/bin/env python3
"""Evo : construit index.html (minifié) à partir de src_index.html (lisible)."""
import re,subprocess,sys
E='/opt/npm-tools/node_modules/.bin/esbuild'
src=sys.argv[1] if len(sys.argv)>1 else 'src_index.html'; dst=sys.argv[2] if len(sys.argv)>2 else 'index.html'
s=open(src).read()
def run(code,loader):
    r=subprocess.run([E,'--loader='+loader,'--minify','--charset=utf8','--target=es2019','--log-level=error'],input=code,capture_output=True,text=True)
    if r.returncode: sys.exit(r.stderr)
    return r.stdout.strip()
s=re.sub(r'<style([^>]*)>([\s\S]*?)</style>',lambda m:'<style'+m.group(1)+'>'+run(m.group(2),'css')+'</style>',s)
s=re.sub(r'<script([^>]*)>([\s\S]*?)</script>',lambda m:'<script'+m.group(1)+'>'+run(m.group(2),'js')+'</script>',s)
parts=re.split(r'(<script[^>]*>[\s\S]*?</script>|<style[^>]*>[\s\S]*?</style>)',s)
s=''.join(x if x.startswith(('<script','<style')) else re.sub(r'>\s*\n\s*<','><',x) for x in parts)
open(dst,'w').write(s);print(dst,len(s.encode()),'octets')
