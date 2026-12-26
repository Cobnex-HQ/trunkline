from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from zipfile import ZipFile
import runpy

catalog = runpy.run_path(str(Path(__file__).parents[2] / 'Scripts/catalog.py'))['catalog']


class CatalogTests(TestCase):
    def test_archive_is_excluded_and_gallery_is_portable(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            catalog(root)
            (root / 'Archive').mkdir()
            (root / 'Archive/old.apk').touch()
            (root / 'Android/new.apk').touch()
            image = root / 'Screenshots/Android/Tablet/tablet-light & dark.png'
            image.touch()
            catalog(root)
            home = (root / 'index.html').read_text()
            self.assertIn('Android/new.apk', home)
            self.assertNotIn('old.apk', home)
            self.assertNotIn('Archive/', (root / 'SHA256SUMS').read_text())
            with ZipFile(root / 'Screenshots/Trunkline-Screenshots.zip') as bundle:
                self.assertEqual(set(bundle.namelist()), {'index.html', 'Android/Tablet/' + image.name})
                self.assertIn(b'Android/Tablet/tablet-light%20%26%20dark.png', bundle.read('index.html'))
