"""Print versions of the guides: every page becomes one 300 dpi image on an
exact A4 page (PDF 1.4, no fonts, no transparency, no vector effects).
Printers that reject the browser-made PDFs (e.g. error 1004) print these.

    python docs/guide/flatten.py
"""
import io
import os
import sys

import pymupdf
from PIL import Image

DOCS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DPI = 300
A4 = (2480, 3508)  # 210 x 297 mm at 300 dpi


def flatten(src: str, dst: str) -> None:
    doc = pymupdf.open(src)
    pages = []
    for page in doc:
        pix = page.get_pixmap(dpi=DPI, alpha=False, colorspace=pymupdf.csRGB)
        img = Image.open(io.BytesIO(pix.tobytes('png'))).convert('RGB')
        # Exact A4 at 300 dpi regardless of the browser's rounding.
        pages.append(img.resize(A4, Image.LANCZOS))
    pages[0].save(
        dst,
        'PDF',
        resolution=DPI,
        save_all=True,
        append_images=pages[1:],
        quality=88,
        title=os.path.splitext(os.path.basename(dst))[0],
    )
    print(dst, len(pages), 'pages', os.path.getsize(dst) // 1024, 'KB')


if __name__ == '__main__':
    for name in ('KOSMOS3D-Guide', 'KOSMOS3D-Anleitung'):
        flatten(
            os.path.join(DOCS, name + '.pdf'),
            os.path.join(DOCS, name + '-Print.pdf'),
        )
    sys.exit(0)
