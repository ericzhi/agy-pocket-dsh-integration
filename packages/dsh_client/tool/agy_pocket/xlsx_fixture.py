"""Generate synthetic XLSX inputs for the local excerpt fixture."""
import sys
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

from openpyxl import Workbook

folder = Path(sys.argv[1])
wb = Workbook()
ws = wb.active
ws.title = "验证"
ws["A1"] = "标记-外部不可见"
ws["B2"] = 123.125
ws["B6"] = "=B2*2"
ws["I1"] = "越界"
ws["A21"] = "越界"
wb.create_sheet("第二页")["A1"] = "其他表内容"
good = folder / "normal.xlsx"
wb.save(good)

with ZipFile(good) as src, ZipFile(folder / "oversized.xlsx", "w", ZIP_DEFLATED) as dst:
    for name in src.namelist():
        data = src.read(name)
        if name == "xl/workbook.xml":
            data += b" " * (2 * 1024 * 1024)
        dst.writestr(name, data)
