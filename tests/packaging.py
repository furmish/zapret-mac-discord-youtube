"""Check both installer downloads and the in-app update without running postinstall."""
import os
import plistlib
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path

root = Path(__file__).resolve().parents[1]
dist = root / 'dist'
app = root / 'build/macos/ZapretMac.app'
info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
version = info['CFBundleShortVersionString']
icon = Path('Contents/Resources') / info['CFBundleIconFile']
package = dist / f'ZapretMac-{version}.pkg'

with tempfile.TemporaryDirectory() as work:
    tmp = Path(work)
    subprocess.run(['iconutil', '-c', 'iconset', '-o', tmp / 'App.iconset', app / icon], check=True)
    for size in (16, 32, 128, 256, 512):
        for suffix in ('', '@2x'):
            assert (tmp / f'App.iconset/icon_{size}x{size}{suffix}.png').is_file()

    subprocess.run(['ditto', '-x', '-k', str(package) + '.zip', tmp / 'finder'], check=True)
    restored = tmp / 'finder' / package.name
    assert package.read_bytes() == restored.read_bytes()
    fork = Path('..namedfork/rsrc')
    assert (package / fork).stat().st_size > 0
    assert (package / fork).read_bytes() == (restored / fork).read_bytes()
    finder_info = subprocess.check_output(['xattr', '-px', 'com.apple.FinderInfo', restored])
    assert bytes.fromhex(finder_info.decode())[8] & 0x04  # kHasCustomIcon

    subprocess.run(['pkgutil', '--expand-full', restored, tmp / 'installer'], check=True)
    distribution = ET.parse(tmp / 'installer/Distribution')
    assert distribution.findtext('title') == 'ZapretMac'
    assert info == plistlib.loads((root / 'macos/Info.plist').read_bytes())
    assert (root / 'README.md').read_text().splitlines()[0] == '# ZapretMac ' + version
    for key in ('background', 'background-darkAqua'):
        name = distribution.find(key).attrib['file']
        assert (tmp / 'installer/Resources' / name).is_file()
    component = tmp / 'installer/ZapretMacComponent.pkg'
    assert ET.parse(component / 'PackageInfo').getroot().get('version') == version
    assert os.access(component / 'Scripts/postinstall', os.X_OK)
    subprocess.run(['ditto', '-x', '-k', dist / 'ZapretMac-macOS-universal.zip', tmp / 'update'], check=True)
    for parent in (component / 'Scripts', tmp / 'update'):
        bundle = parent / app.name
        subprocess.run(['codesign', '--verify', '--deep', '--strict', bundle], check=True)
        assert (bundle / icon).read_bytes() == (app / icon).read_bytes()

        payload = bundle / 'Contents/Resources/Payload'
        for script in (root / 'macos/Payload').glob('*.sh'):
            assert (payload / script.name).read_bytes() == script.read_bytes()
        assert (payload / 'bin/utunws').read_bytes() == (app / 'Contents/Resources/Payload/bin/utunws').read_bytes()

print('Installer, Finder metadata, version, payload and update bundle OK.')
