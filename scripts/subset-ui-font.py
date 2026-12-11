"""Regenerate the Web UI font or the optional mail content fallback.

Pass NotoSansCJKsc-Regular.otf from Noto Sans CJK release Sans2.004:
https://github.com/notofonts/noto-cjk/releases/tag/Sans2.004
Run with fonttools 4.59.2 installed. The --mail output also needs Brotli.
"""

import sys
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont


if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--mail"):
    raise SystemExit(
        "Usage: python3 scripts/subset-ui-font.py NotoSansCJKsc-Regular.otf [--mail]"
    )

root = Path(__file__).resolve().parent.parent
ui_font = root / "MailisleClient/assets/fonts/mailisle-ui-sc.otf"
mail = len(sys.argv) == 3
if mail:
    # GB2312 level-one contains 3,755 commonly used simplified Chinese characters.
    characters = {
        bytes((0xb0 + index // 94, 0xa1 + index % 94)).decode("gb2312")
        for index in range(3755)
    }
    with TTFont(ui_font) as ui:
        characters.difference_update(map(chr, ui.getBestCmap()))
    output = root / "MailisleClient/web/assets/fonts/mailisle-mail-sc.woff2"
else:
    sources = [
        *(root / "MailisleClient/lib").rglob("*.dart"),
        *(root / "MailisleServer/src/main/kotlin").rglob("*.kt"),
    ]
    characters = {
        char
        for source in sources
        for char in source.read_text(encoding="utf-8")
        if "\u3000" <= char <= "\u303f"
        or "\u3400" <= char <= "\u9fff"
        or "\uff00" <= char <= "\uffef"
    }
    output = ui_font
font = TTFont(sys.argv[1], recalcTimestamp=False)
missing = characters - {chr(codepoint) for codepoint in font.getBestCmap()}
if missing:
    raise SystemExit(f"Characters missing from the font: {''.join(sorted(missing))}")

options = subset.Options()
options.name_IDs += [13, 14]
subsetter = subset.Subsetter(options=options)
subsetter.populate(text="".join(sorted(characters)))
subsetter.subset(font)

family = "MailIsle Mail SC" if mail else "MailIsle UI SC"
postscript_name = "MailIsleMailSC-Regular" if mail else "MailIsleUISC-Regular"
for record in font["name"].names:
    name = {1: family, 3: postscript_name, 4: family, 6: postscript_name}.get(
        record.nameID
    )
    if name:
        record.string = name
for top_dict in font["CFF "].cff.topDictIndex:
    top_dict.FamilyName = family
    top_dict.FullName = family
font["CFF "].cff.fontNames = [postscript_name]

if mail:
    font.flavor = "woff2"
    output.parent.mkdir(parents=True, exist_ok=True)
font.save(output)
