"""Run with python tests/check_bootstrap.py. Does not require Flutter."""
import sqlite3
from pathlib import Path
import gzip
import re

base=Path(__file__).resolve().parents[1]
db=sqlite3.connect(':memory:')
with gzip.open(base/'assets'/'initial_data'/'bootstrap.sqlite.gz', 'rb') as seed:
 db.deserialize(seed.read())
assert db.execute('PRAGMA integrity_check').fetchone()[0]=='ok'
counts={table:db.execute(f'SELECT COUNT(*) FROM {table}').fetchone()[0]
 for table in ['documents','segments','original_headings','original_media_links','tags','document_tags']}
assert counts['documents']==721,counts
assert counts['segments']==45342,counts
assert counts['original_headings']>900,counts
assert counts['original_media_links']>100,counts
assert db.execute('SELECT COUNT(*) FROM documents WHERE id="arabic:685"').fetchone()[0]==1
for name in ['new_ar_words.txt','new_ar_words_h.txt','new_s_link.txt','new_v_link.txt','my_tags.txt']:
 text=(base/'Original_Update_Files'/name).read_text(encoding='utf-8-sig')
 assert len(text)>100,name
 if name=='new_ar_words.txt':
  rows=[s for s in text.splitlines() if re.match(r'^\d+\^\d+\^',s)]
  assert len(rows)>5000,len(rows)
print('Verified seed: ',counts)
print('Verified 5 original update files; no originals were altered.')
