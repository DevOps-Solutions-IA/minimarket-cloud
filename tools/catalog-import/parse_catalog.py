#!/usr/bin/env python3
"""Bounded local CSV/XLSX decoder. Emits JSON for the authorized preview API, never commits."""
from __future__ import annotations
import argparse
import csv
import io
import json
import os
import re
import stat
import sys
import zipfile
from pathlib import Path, PurePosixPath

HEADER = ["productId","categoryId","sku","name","unit","priceMinor","minimum","maximum","codes"]
MAX_BYTES = 256 * 1024
MAX_EXPANDED = 2 * 1024 * 1024
MAX_ROWS = 50

class CatalogFileError(ValueError):
    pass

def fail(code: str):
    raise CatalogFileError(code)

def convert(records):
    if not records or records[0] != HEADER:
        fail("INVALID_HEADER")
    if not 1 <= len(records)-1 <= MAX_ROWS:
        fail("ROW_LIMIT")
    rows, errors = [], []
    for number, values in enumerate(records[1:], 1):
        if len(values) != len(HEADER) or any(not isinstance(v, str) or len(v) > 4096 for v in values):
            rows.append(None)
            errors.append({"rowNumber":number,"code":"INVALID_CELL_TYPE_OR_WIDTH"})
            continue
        row = dict(zip(HEADER, values))
        try:
            row["codes"] = json.loads(row["codes"])
        except (ValueError, RecursionError):
            rows.append(None)
            errors.append({"rowNumber":number,"code":"INVALID_CODES_JSON"})
            continue
        rows.append(row)
    return rows, errors

def parse_csv(raw):
    csv.field_size_limit(4096)
    try:
        records = []
        for row in csv.reader(io.StringIO(raw.decode("utf-8-sig"), newline=""), strict=True):
            records.append(row)
            if len(records) > MAX_ROWS+1:
                fail("ROW_LIMIT")
        return convert(records)
    except (UnicodeDecodeError, csv.Error):
        fail("INVALID_CSV")

def admit_xlsx(raw):
    from defusedxml.ElementTree import fromstring
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        infos = z.infolist()
        names = [i.filename for i in infos]
        observed_row=0
        if not 1 <= len(infos) <= 64 or len(set(names)) != len(names) or sum(i.file_size for i in infos) > MAX_EXPANDED:
            fail("XLSX_ARCHIVE_LIMIT")
        if not {"[Content_Types].xml","xl/workbook.xml","xl/worksheets/sheet1.xml"}.issubset(names) or [n for n in names if re.fullmatch(r"xl/worksheets/[^/]+\.xml",n)] != ["xl/worksheets/sheet1.xml"]:
            fail("INVALID_XLSX")
        for i in infos:
            p=PurePosixPath(i.filename)
            if p.is_absolute() or ".." in p.parts or "\\" in i.filename or i.flag_bits & 1 or stat.S_ISLNK(i.external_attr >> 16):
                fail("UNSAFE_XLSX_ENTRY")
            name=i.filename.lower()
            if name.startswith(("xl/externallinks/","xl/embeddings/","xl/activex/")) or "vbaproject" in name or name=="xl/connections.xml":
                fail("UNSUPPORTED_XLSX_FEATURE")
            if name.endswith((".xml",".rels")):
                root=fromstring(z.read(i),forbid_dtd=True,forbid_entities=True,forbid_external=True)
                if name.endswith(".rels") and any(e.attrib.get("TargetMode","").lower()=="external" for e in root.iter()):
                    fail("UNSUPPORTED_XLSX_FEATURE")
                if name=="[content_types].xml" and any("macroenabled" in v.lower() or "vba" in v.lower() for e in root.iter() for v in e.attrib.values()):
                    fail("UNSUPPORTED_XLSX_FEATURE")
                if name.startswith("xl/worksheets/") and name.endswith(".xml"):
                    for elem in root.iter():
                        if elem.tag.rsplit("}",1)[-1]=="c":
                            # Exact template: columns A-I, row 1 header + at most 50 data rows.
                            cell=elem.attrib.get("r","")
                            if not re.fullmatch(r"[A-I](?:[1-9]|[1-4][0-9]|5[01])",cell):
                                fail("XLSX_CELL_LIMIT")
                            observed_row=max(observed_row,int(cell[1:]))
                        elif elem.tag.rsplit("}",1)[-1]=="row":
                            n=elem.attrib.get("r","")
                            if not re.fullmatch(r"(?:[1-9]|[1-4][0-9]|5[01])",n):
                                fail("XLSX_CELL_LIMIT")
                            observed_row=max(observed_row,int(n))
        return observed_row
def parse_xlsx(raw):
    # openpyxl recommends defusedxml; force that path and do not parse unbounded XML/ZIP.
    os.environ["OPENPYXL_LXML"]="False"
    os.environ["OPENPYXL_DEFUSEDXML"]="True"
    from openpyxl import load_workbook, DEFUSEDXML, LXML
    if not DEFUSEDXML or LXML:
        fail("XML_HARDENING_UNAVAILABLE")
    try:
        observed_row=admit_xlsx(raw)
        wb=load_workbook(io.BytesIO(raw),read_only=True,data_only=False,keep_links=False)
        try:
            if wb.sheetnames != ["catalog"]:
                fail("INVALID_WORKSHEET")
            sheet=wb["catalog"]
            if sheet.max_row is None or sheet.max_column is None or sheet.max_row<observed_row or sheet.max_row>MAX_ROWS+1 or sheet.max_column!=len(HEADER):
                fail("XLSX_CELL_LIMIT")
            # Formulas, numerical Excel cells and dates never become commercial identifiers or amounts.
            records=[[c.value if c.data_type=="s" and isinstance(c.value,str) else None for c in row]
                     for row in sheet.iter_rows(min_row=1,max_row=sheet.max_row,min_col=1,max_col=len(HEADER))]
            return convert(records)
        finally:
            wb.close()
    except CatalogFileError:
        raise
    except Exception:
        # Malformed customer files must not leak paths, raw cell values, parser internals or tracebacks.
        fail("INVALID_OR_UNSAFE_XLSX")

def parse_file(path):
    path=Path(path)
    if path.suffix.lower() not in (".csv",".xlsx"):
        fail("UNSUPPORTED_FORMAT")
    if not path.is_file():
        fail("INVALID_FILE")
    with path.open("rb") as f:
        raw=f.read(MAX_BYTES+1)
    if not raw or len(raw)>MAX_BYTES:
        fail("FILE_SIZE_LIMIT")
    return (parse_csv if path.suffix.lower()==".csv" else parse_xlsx)(raw)

def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("file",type=Path)
    args=ap.parse_args()
    try:
        rows,errors=parse_file(args.file)
    except (CatalogFileError,OSError) as e:
        print(str(e) if isinstance(e,CatalogFileError) else "FILE_UNAVAILABLE",file=sys.stderr)
        return 2
    for entry in errors:
        print(json.dumps(entry,separators=(",",":")),file=sys.stderr)
    # The output is the private POST /v1/catalog/import-preview body, not an import decision.
    print(json.dumps({"rows":rows},ensure_ascii=False,separators=(",",":")))
    return 0
if __name__=="__main__":
    raise SystemExit(main())
