#!/usr/bin/env python3
"""Evo : construit index.html (minifié) à partir de index_lisible.html (lisible).
Usage : python3 source/build.py source/index_lisible.html index.html
        python3 source/build.py source/admin_lisible.html admin.html
Inscrit aussi le numéro de version (date et heure) à la place de "__BUILD__" :
c'est lui qui déclenche le bandeau « Nouvelle version d'Evo » chez les utilisateurs."""
import re,subprocess,sys,shutil,datetime
E=shutil.which('esbuild') or '/opt/npm-tools/node_modules/.bin/esbuild'
src=sys.argv[1] if len(sys.argv)>1 else 'source/index_lisible.html'; dst=sys.argv[2] if len(sys.argv)>2 else 'index.html'
s=open(src,encoding='utf-8').read()
ver=datetime.datetime.now().strftime('%Y%m%d-%H%M')
s,n=re.subn(r'(const\s+EVO_V\s*=\s*)"__BUILD__"',lambda m:m.group(1)+'"'+ver+'"',s,count=1)
if not n: ver="(pas de version)"
def run(code,loader):
    r=subprocess.run([E,'--loader='+loader,'--minify','--charset=utf8','--target=es2019','--log-level=error'],input=code,capture_output=True,text=True)
    if r.returncode: sys.exit(r.stderr)
    return r.stdout.strip()
s=re.sub(r'<style([^>]*)>([\s\S]*?)</style>',lambda m:'<style'+m.group(1)+'>'+run(m.group(2),'css')+'</style>',s)
s=re.sub(r'<script([^>]*)>([\s\S]*?)</script>',lambda m:'<script'+m.group(1)+'>'+run(m.group(2),'js')+'</script>',s)
parts=re.split(r'(<script[^>]*>[\s\S]*?</script>|<style[^>]*>[\s\S]*?</style>)',s)
s=''.join(x if x.startswith(('<script','<style')) else re.sub(r'>\s*\n\s*<','><',x) for x in parts)
open(dst,'w',encoding='utf-8').write(s);print(dst,len(s.encode()),'octets · version',ver)
