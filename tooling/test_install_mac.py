"""Test Mac build/update indexing and rollback with fake SDK tools, no user data."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

ID = 'com.jonlimx.ngslGo'


def bundle(path, content='old', identifier=ID):
    (path / 'Contents').mkdir(parents=True, exist_ok=True)
    with (path / 'Contents/Info.plist').open('wb') as f:
        plistlib.dump({'CFBundleIdentifier': identifier}, f)
    (path / 'Contents/version').write_text(content)


class MacInstallerTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='ngsl_mac_installer_')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / 'NGSL project'
        self.mac_home = Path(self.temp.name) / 'user'
        self.bin = Path(self.temp.name) / 'sdk'
        (self.root / 'tooling').mkdir(parents=True)
        (self.root / 'app').mkdir()
        self.bin.mkdir()
        shutil.copy2(Path(__file__).with_name('install_mac.sh'), self.root / 'tooling/install_mac.sh')
        self.destination = self.mac_home / 'Applications/NGSL Go.app'
        bundle(self.destination)
        self.data = self.mac_home / 'Library/Containers/com.jonlimx.ngslGo/Data/Documents/ngsl_go/study.json'
        self.data.parent.mkdir(parents=True)
        self.data.write_bytes(b'learning progress must remain byte-for-byte identical')
        self.log = Path(self.temp.name) / 'commands.log'
        self.env = {**os.environ, 'PATH': f'{self.bin}:{os.environ["PATH"]}',
                    'NGSL_MAC_HOME': str(self.mac_home), 'TEST_ROOT': str(self.root),
                    'TEST_LOG': str(self.log)}
        self.tool('flutter', '''
import os,sys,plistlib
from pathlib import Path
with open(os.environ['TEST_LOG'],'a') as f: f.write('flutter '+ ' '.join(sys.argv[1:])+'\\n')
if sys.argv[1:3] == ['build','macos']:
 p=Path(os.environ['TEST_ROOT'])/'app/build/macos/Build/Products/Release/ngsl_go.app/Contents'
 p.mkdir(parents=True,exist_ok=True)
 with (p/'Info.plist').open('wb') as f: plistlib.dump({'CFBundleIdentifier':'com.jonlimx.ngslGo'},f)
 (p/'version').write_text('new')
 if os.environ.get('FAIL_BUILD'): sys.exit(1)
''')
        self.tool('codesign', '''
import os,sys
if os.environ.get('FAIL_VERIFY') and sys.argv[-1].endswith('/new'): sys.exit(1)
''')
        self.tool('ditto', '''
import shutil,sys
shutil.copytree(sys.argv[1],sys.argv[2])
''')
        self.tool('mv', '''
import os,sys
if os.environ.get('FAIL_SWAP') and sys.argv[1].endswith('/new'): sys.exit(1)
os.execv('/bin/mv',['/bin/mv']+sys.argv[1:])
''')
        self.tool('lsregister', '''
import os,sys
from pathlib import Path
with open(os.environ['TEST_LOG'],'a') as f: f.write('lsregister '+ ' '.join(sys.argv[1:])+'\\n')
if '-dump' in sys.argv:
 for name,identity in [('Applications/NGSL Go.app','com.jonlimx.ngslGo'),('old_build/ngsl_go.app','com.jonlimx.ngslGo'),('Other.app','org.other')]:
  print('-----------------------')
  print('path: '+str(Path(os.environ['NGSL_MAC_HOME'])/name))
  print('identifier: '+identity)
''')
        for name in ['mdimport', 'open']:
            self.tool(name, f'''
import os,sys
with open(os.environ['TEST_LOG'],'a') as f: f.write('{name} '+ ' '.join(sys.argv[1:])+'\\n')
''')

    def tool(self, name, body):
        path = self.bin / name
        path.write_text('#!/usr/bin/env python3\n' + body)
        path.chmod(0o755)

    def run_installer(self, *args, **flags):
        result = subprocess.run(['bash', str(self.root / 'tooling/install_mac.sh'), *args],
                                env={**self.env, **flags}, capture_output=True, text=True)
        self.assertEqual(self.data.read_bytes(), b'learning progress must remain byte-for-byte identical')
        return result

    def log_text(self):
        return self.log.read_text() if self.log.exists() else ''

    def test_update_retires_all_build_apps_and_registers_only_installed_path(self):
        build = self.root / 'app/build/macos/Build/Products'
        bundle(build / 'Debug/ngsl_go.app')
        bundle(build / 'Profile/ngsl_go.app')
        bundle(build / 'Debug/other.app', identifier='org.other')
        result = self.run_installer('--update')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.destination / 'Contents/version').read_text(), 'new')
        self.assertFalse((self.root / 'app/build/macos').is_symlink())
        self.assertTrue((self.root / 'app/build/macos/.metadata_never_index').exists())
        self.assertFalse((build / 'Release/ngsl_go.app').exists())
        self.assertFalse((build / 'Debug/ngsl_go.app').exists())
        self.assertFalse((build / 'Profile/ngsl_go.app').exists())
        self.assertTrue((build / 'Debug/other.app').exists())
        self.assertFalse((self.mac_home / 'Applications/.ngsl-install.noindex').exists())
        log = self.log_text()
        self.assertIn(f'lsregister -u {self.mac_home}/old_build/ngsl_go.app', log)
        self.assertIn(f'lsregister -f {self.destination}', log)
        self.assertIn(f'mdimport -i {self.destination}', log)
        self.assertNotIn(f'lsregister -u {self.destination}', log)
        self.assertNotIn(f'lsregister -u {self.mac_home}/Other.app', log)
        self.assertNotIn(' -kill', log)
        self.assertNotIn(' -delete', log)

    def test_repeated_updates_keep_one_install_and_standard_build_path(self):
        for _ in range(2):
            result = self.run_installer('--update')
            self.assertEqual(result.returncode, 0, result.stderr)
        apps = list((self.mac_home / 'Applications').glob('*.app'))
        self.assertEqual(apps, [self.destination])
        self.assertFalse(list((self.root / 'app/build/macos').glob('Build/Products/*/ngsl_go.app')))

    def test_update_builds_with_unlinked_legacy_directory(self):
        build = self.root / 'app/build'
        (build / 'macos').mkdir(parents=True)
        legacy_products = build / 'macos.noindex/Build/Products'
        bundle(legacy_products / 'Release/ngsl_go.app')

        for _ in range(2):
            result = self.run_installer('--update')
            self.assertEqual(result.returncode, 0, result.stderr)

        self.assertEqual((self.destination / 'Contents/version').read_text(), 'new')
        self.assertTrue(legacy_products.is_dir())
        self.assertFalse((legacy_products / 'Release/ngsl_go.app').exists())

    def test_migrates_symlink_and_discards_modules_with_old_absolute_paths(self):
        legacy = self.root / 'app/build/macos.noindex'
        stale = legacy / 'Build/Intermediates.noindex/stale-module.pcm'
        stale.parent.mkdir(parents=True)
        stale.write_text('old absolute path')
        module = legacy / 'SDKExplicitPrecompiledModules/stale.pcm'
        module.parent.mkdir()
        module.write_text('old module')
        (self.root / 'app/build/macos').symlink_to('macos.noindex')
        result = self.run_installer('--update')
        self.assertEqual(result.returncode, 0, result.stderr)
        current = self.root / 'app/build/macos'
        self.assertFalse(current.is_symlink())
        self.assertFalse(legacy.exists())
        self.assertFalse((current / 'Build/Intermediates.noindex/stale-module.pcm').exists())
        self.assertFalse((current / 'SDKExplicitPrecompiledModules/stale.pcm').exists())

    def test_failed_build_removes_discoverable_output_and_keeps_installed_app(self):
        result = self.run_installer('--update', FAIL_BUILD='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.destination / 'Contents/version').read_text(), 'old')
        self.assertFalse((self.root / 'app/build/macos/Build/Products/Release/ngsl_go.app').exists())
        self.assertNotIn('open ', self.log_text())

    def test_failed_verification_leaves_installed_app_and_no_staging_copy(self):
        result = self.run_installer('--update', FAIL_VERIFY='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.destination / 'Contents/version').read_text(), 'old')
        self.assertFalse((self.mac_home / 'Applications/.ngsl-install.noindex').exists())

    def test_failed_swap_restores_old_app(self):
        result = self.run_installer('--update', FAIL_SWAP='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual((self.destination / 'Contents/version').read_text(), 'old')
        self.assertFalse((self.mac_home / 'Applications/.ngsl-install.noindex').exists())

    def test_other_bundle_at_install_destination_is_not_replaced(self):
        bundle(self.destination, identifier='org.other')
        result = self.run_installer('--update')
        self.assertNotEqual(result.returncode, 0)
        with (self.destination / 'Contents/Info.plist').open('rb') as f:
            self.assertEqual(plistlib.load(f)['CFBundleIdentifier'], 'org.other')
        self.assertNotIn('flutter build', self.log_text())

    def test_first_install_mode_refuses_existing_learning_data(self):
        shutil.rmtree(self.destination)
        result = self.run_installer('/unused/snapshot.json')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('flutter build', self.log_text())


if __name__ == '__main__':
    unittest.main(verbosity=2)
