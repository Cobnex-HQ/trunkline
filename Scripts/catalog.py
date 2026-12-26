"""Index local Trunkline packages and approved screenshot folders without publishing them."""
from hashlib import sha256
from html import escape
from pathlib import Path
from urllib.parse import quote
from zipfile import ZipFile

PLATFORMS = {"Android": ".apk", "iOS": ".ipa", "macOS": ".dmg", "Windows": ".exe",
             "Linux": ".deb", "Portable": ".zip"}
VIEWS = {"Android/Phone": "Android phone", "Android/Tablet": "Android tablet",
         "iPhone": "iPhone", "iPad": "iPad", "Desktop": "Desktop"}
STYLE = """
:root{color-scheme:light dark;font:16px/1.5 system-ui,sans-serif;background:light-dark(#f8f9fe,#12141b);color:light-dark(#19233b,#eff2ff)}
body{max-width:1300px;margin:4vw auto;padding:0 4vw 5vw}
h1{font-size:clamp(2rem,5vw,4rem);letter-spacing:-.05em;line-height:1.1;margin-bottom:1rem}
h2{letter-spacing:-.03em;margin-top:2.5rem}
a{color:inherit;text-decoration:none}nav,section{display:flex;flex-wrap:wrap;gap:16px}
nav a{background:light-dark(#dce5ff,#27375e);padding:10px 17px;border-radius:2rem}
section{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,250px),1fr))}
section.wide{grid-template-columns:repeat(auto-fit,minmax(min(100%,480px),1fr))}
section a{border-radius:20px;padding:16px;background:light-dark(#e9edf9,#202736);overflow-wrap:anywhere}
a:hover,a:focus-visible{outline:3px solid #759bfa}
img{width:100%;display:block;border-radius:10px;margin-top:12px}
strong{display:block;font-size:1.15rem;margin-bottom:.5rem}
"""


def page(title, body):
    return (f'<!doctype html><html lang="en"><meta charset="utf-8">'
            f'<meta name="viewport" content="width=device-width,initial-scale=1">'
            f'<title>{title}</title><style>{STYLE}</style><body><h1>{title}</h1>{body}</body></html>')


def files(folder, suffix):
    return sorted(p for p in folder.glob('*' + suffix)
                  if p.is_file() and not p.is_symlink() and not p.name.startswith('.'))


def catalog(root):
    shots = root / 'Screenshots'
    artifacts, cards, pictures, links, sections = [], [], [], [], []
    for platform, suffix in PLATFORMS.items():
        folder = root / platform
        folder.mkdir(parents=True, exist_ok=True)
        for item in files(folder, suffix):
            artifacts.append(item)
            cards.append(f'<a href="{quote(item.relative_to(root).as_posix())}" download>'
                         f'<strong>{platform}</strong>{escape(item.name)}</a>')
            if item.with_suffix('.json').is_file():
                artifacts.append(item.with_suffix('.json'))

    for name, label in VIEWS.items():
        folder = shots / name
        folder.mkdir(parents=True, exist_ok=True)
        images = files(folder, '.png')
        if not images:
            continue
        pictures.extend(images)
        anchor = name.replace('/', '-')
        links.append(f'<a href="#{anchor}">{label} · {len(images)}</a>')
        layout = 'wide' if name in ('Android/Tablet', 'iPad', 'Desktop') else 'phone'
        sections.append(f'<h2 id="{anchor}">{label}</h2><section class="{layout}">')
        for img in images:
            url = quote(img.relative_to(shots).as_posix())
            title = escape(img.stem.split('-', 1)[-1].removeprefix('mini-').replace('-', ' ').capitalize())
            sections.append(f'<a href="{url}">{title}<img loading="lazy" src="{url}" alt="{label} · {title}"></a>')
        sections.append('</section>')

    gallery = shots / 'index.html'
    gallery.write_text(page('Trunkline screenshots',
                            f'<p>{len(pictures)} images · Select a screenshot for full resolution.</p>'
                            f'<nav>{"".join(links)}</nav>{"".join(sections)}'), encoding='utf-8')
    archive = shots / 'Trunkline-Screenshots.zip'
    with ZipFile(archive.with_suffix('.zip.tmp'), 'w') as bundle:
        for path in [gallery, *pictures]:
            bundle.write(path, path.relative_to(shots))
    archive.with_suffix('.zip.tmp').replace(archive)
    home = root / 'index.html'
    home.write_text(page('Trunkline builds',
                         '<p>Local packages for testing. Device restrictions apply to signed iOS builds.</p>'
                         '<nav><a href="Screenshots/index.html">View screenshots</a>'
                         '<a href="Screenshots/Trunkline-Screenshots.zip" download>Download screenshots</a>'
                         '<a href="SHA256SUMS">Checksums</a></nav>'
                         f'<h2>Packages</h2><section>{"".join(cards)}</section>'), encoding='utf-8')
    with (root / 'SHA256SUMS').open('w', encoding='utf-8') as manifest:
        for path in sorted([home, gallery, archive, *artifacts, *pictures]):
            digest = sha256()
            with path.open('rb') as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                    digest.update(chunk)
            print(digest.hexdigest(), path.relative_to(root), sep='  ', file=manifest)
    print(f'{len(cards)} packages and {len(pictures)} screenshots indexed in {home}')


if __name__ == '__main__':
    catalog(Path(__file__).resolve().parents[1] / 'dist')
