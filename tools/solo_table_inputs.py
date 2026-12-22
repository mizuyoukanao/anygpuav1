"""Use the pinned checkout or the kit's snapshot of the normative tables."""
from pathlib import Path
import hashlib, json, re


def load_tables():
    snapshot = Path(__file__).with_name('solo_tables.json')
    if snapshot.is_file():
        return json.loads(snapshot.read_text())
    base=Path('deps/av1gpu/av1core/include/av1g')
    tables={}
    for f,expected in {
            'cdf_defaults.h':'3d6b0b45a71d5d7a41780c2e13932333410d78e64b6f5d55e29ce34c8a29703f',
            'spec_tables.h':'d590ee75372e4b35ca4422e35ab8597447a05068dd69c6bc534dc20dd0f4c4b0'}.items():
        if hashlib.sha256((base/f).read_bytes().replace(b'\r\n',b'\n')).hexdigest()!=expected:
            raise RuntimeError('unexpected av1gpu tables, check docs/solo.md and line endings: '+f)
        for line in (base/f).read_text().splitlines():
            if line.startswith('AV1G_TABLE(') and '{' in line:
                key=line.split(',')[1].strip().removeprefix('Default_').removesuffix('_Cdf')
                tables[key]=list(map(int,re.findall(r'\d+',line.split('{',1)[1])))
    return tables
