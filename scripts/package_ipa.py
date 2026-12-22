#!/usr/bin/env python3
"""Package an app without AppleDouble metadata that iOS treats as plug-ins."""
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED, ZipInfo
import os, stat, sys, hashlib
app = Path(sys.argv[1]).resolve()
out = Path(sys.argv[2]).resolve()
assert app.suffix == '.app' and (app/'Info.plist').is_file()
staging = out.with_suffix('.ipa.new')
try:
    with ZipFile(staging, 'w', compression=ZIP_DEFLATED, compresslevel=6) as z:
        for p in sorted(app.rglob('*')):
            relative=p.relative_to(app)
            if any(x.startswith('._') or x in ['__MACOSX','.DS_Store'] for x in relative.parts): continue
            name='Payload/'+app.name+'/'+str(relative)
            if p.is_symlink():
                i=ZipInfo(name);i.create_system=3;i.external_attr=(stat.S_IFLNK|0o777)<<16
                z.writestr(i,os.readlink(p))
            elif p.is_file(): z.write(p,name)
    with ZipFile(staging) as z:
        assert z.testzip() is None
        assert not any('__MACOSX' in n or any(x.startswith('._') for x in n.split('/')) for n in z.namelist())
        assert 'Payload/'+app.name+'/PlugIns/VideoScribeShare.appex/Info.plist' in z.namelist()
        print(out.name, 'verified entries=',len(z.namelist()))
    staging.replace(out)
except Exception:
    staging.unlink(missing_ok=True)
    raise
h = hashlib.sha256()
with out.open('rb') as f:
    for chunk in iter(lambda: f.read(1024 * 1024), b''):
        h.update(chunk)
print(h.hexdigest())
