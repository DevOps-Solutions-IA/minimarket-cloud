import csv
import io
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from parse_catalog import CatalogFileError, HEADER, MAX_BYTES, parse_file
from openpyxl import Workbook

ROW=["12345678-1234-4321-9876-123456789abc","abc45678-1234-4321-9876-123456789abc","000031","Fruta, \"premium\"","GRAM","9007199254740993","0","1000",json.dumps([{"code":"00003","kind":"PLU"}])]
class CatalogImportTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup);self.root=Path(self.temp.name)
    def csv(self,rows):
        p=self.root/"items.csv"
        with p.open("w",encoding="utf-8-sig",newline="") as f: csv.writer(f).writerows(rows)
        return p
    def xlsx(self,rows,sheet="catalog"):
        p=self.root/"items.xlsx"; wb=Workbook();wb.active.title=sheet
        for r in rows:wb.active.append(r)
        wb.save(p);wb.close();return p
    def test_real_csv_and_xlsx_identical_exact_values(self):
        a=parse_file(self.csv([HEADER,ROW]));b=parse_file(self.xlsx([HEADER,ROW]))
        self.assertEqual(a,b);self.assertEqual(a[0][0]["sku"],"000031");self.assertEqual(a[0][0]["priceMinor"],"9007199254740993")
        self.assertEqual(a[0][0]["codes"][0]["code"],"00003");self.assertEqual(a[1],[])
    def test_row_errors_preserve_original_order(self):
        b=ROW.copy();b[-1]="invalid JSON"
        rows,errors=parse_file(self.csv([HEADER,ROW,b,ROW[:-1]]))
        self.assertEqual([r is None for r in rows],[False,True,True])
        self.assertEqual([e["rowNumber"] for e in errors],[2,3])
        n=ROW.copy();n[5]=123;f=ROW.copy();f[5]="=123+1"
        rows,errors=parse_file(self.xlsx([HEADER,ROW,n,f]))
        self.assertEqual([r is None for r in rows],[False,True,True]);self.assertEqual(len(errors),2)
    def test_file_and_row_limits(self):
        with self.assertRaisesRegex(CatalogFileError,"INVALID_HEADER"):parse_file(self.csv([HEADER[::-1],ROW]))
        with self.assertRaisesRegex(CatalogFileError,"ROW_LIMIT"):parse_file(self.csv([HEADER]+[ROW]*51))
        with self.assertRaisesRegex(CatalogFileError,"XLSX_CELL_LIMIT"):parse_file(self.xlsx([HEADER]+[ROW]*51))
        with self.assertRaisesRegex(CatalogFileError,"INVALID_WORKSHEET"):parse_file(self.xlsx([HEADER,ROW],"wrong"))
        p=self.root/"large.csv";p.write_bytes(b"a"*(MAX_BYTES+1))
        with self.assertRaisesRegex(CatalogFileError,"FILE_SIZE_LIMIT"):parse_file(p)
    def test_archive_and_xml_security(self):
        p=self.xlsx([HEADER,ROW])
        with zipfile.ZipFile(p,"a") as z:z.writestr("../escape.xml","<x/>")
        with self.assertRaisesRegex(CatalogFileError,"UNSAFE_XLSX_ENTRY"):parse_file(p)
        p=self.xlsx([HEADER,ROW])
        with zipfile.ZipFile(p,"a",compression=zipfile.ZIP_DEFLATED) as z:z.writestr("xl/large.xml","a"*(2*1024*1024))
        with self.assertRaisesRegex(CatalogFileError,"XLSX_ARCHIVE_LIMIT"):parse_file(p)
        p=self.xlsx([HEADER,ROW])
        with zipfile.ZipFile(p,"a") as z:z.writestr("xl/extra.xml","<!DOCTYPE x [<!ENTITY amp SYSTEM 'file:///etc/passwd'>]><x>&amp;</x>")
        with self.assertRaisesRegex(CatalogFileError,"INVALID_OR_UNSAFE_XLSX"):parse_file(p)
    def test_cli_json_is_preview_body_only(self):
        p=self.csv([HEADER,ROW])
        proc=subprocess.run([sys.executable,str(Path(__file__).with_name("parse_catalog.py")),str(p)],capture_output=True,text=True,check=True)
        self.assertEqual(set(json.loads(proc.stdout)),{"rows"});self.assertEqual(proc.stderr,"")
if __name__=="__main__":
    unittest.main()
