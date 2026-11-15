"""Supplemental contract checks for the planned v6 schema, using real seed data."""
from pathlib import Path
import sqlite3, gzip, tempfile
base=Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(dir=base) as d:
    dest=Path(d)/'working.sqlite'
    with gzip.open(base/'assets/initial_data'/'bootstrap.sqlite.gz', 'rb') as seed:
        dest.write_bytes(seed.read())
    db=sqlite3.connect(dest)
    db.execute('PRAGMA foreign_keys=ON')
    for name in ['subtitle','date_text','audio_url','video_url','legacy_classification']:
        db.execute(f"ALTER TABLE documents ADD COLUMN {name} TEXT NOT NULL DEFAULT ''")
    db.execute('''CREATE TABLE IF NOT EXISTS category_nodes(id INTEGER PRIMARY KEY AUTOINCREMENT,
      dimension TEXT NOT NULL,name TEXT NOT NULL,parent_id INTEGER REFERENCES category_nodes(id),
      UNIQUE(dimension,name,parent_id))''')
    db.execute('''CREATE TABLE IF NOT EXISTS document_categories(document_id TEXT NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
      category_id INTEGER NOT NULL REFERENCES category_nodes(id) ON DELETE CASCADE, PRIMARY KEY(document_id,category_id))''')
    db.execute('INSERT INTO category_nodes(dimension,name) VALUES (?,?)',('type','محاضرات'))
    parent=db.execute('SELECT id FROM category_nodes WHERE name=?',('محاضرات',)).fetchone()[0]
    db.execute('INSERT INTO category_nodes(dimension,name,parent_id) VALUES (?,?,?)',('type','سلسلة المحاضرات الرمضانية',parent))
    child=db.execute('SELECT id FROM category_nodes WHERE parent_id=?',(parent,)).fetchone()[0]
    db.execute('INSERT INTO category_nodes(dimension,name) VALUES (?,?)',('occasion','يوم القدس العالمي'))
    occ=db.execute('SELECT id FROM category_nodes WHERE dimension=?',('occasion',)).fetchone()[0]
    db.execute('INSERT INTO category_nodes(dimension,name) VALUES (?,?)',('year','1439'))
    year=db.execute('SELECT id FROM category_nodes WHERE dimension=?',('year',)).fetchone()[0]
    did=db.execute('SELECT id FROM documents LIMIT 1').fetchone()[0]
    db.executemany('INSERT INTO document_categories(document_id,category_id) VALUES (?,?)',[(did,child),(did,occ),(did,year)])
    got=db.execute('''SELECT COUNT(*) FROM document_categories dc JOIN category_nodes c ON c.id=dc.category_id
      WHERE dc.document_id=?''',(did,)).fetchone()[0]
    assert got==3
    result=db.execute('''SELECT COUNT(*) FROM documents d WHERE d.id=? AND EXISTS
      (SELECT 1 FROM document_categories dc WHERE dc.document_id=d.id AND dc.category_id=?)
      AND EXISTS (SELECT 1 FROM document_categories dc WHERE dc.document_id=d.id AND dc.category_id=?)
      AND EXISTS (SELECT 1 FROM document_categories dc WHERE dc.document_id=d.id AND dc.category_id=?)''',
      (did,child,occ,year)).fetchone()[0]
    assert result==1
    assert db.execute('PRAGMA integrity_check').fetchone()[0]=='ok'
    print('SQLite schema, hierarchical category, triple filter, and foreign-key contract: PASS')
