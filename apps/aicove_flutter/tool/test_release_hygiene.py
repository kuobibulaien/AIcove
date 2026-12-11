import re
import subprocess
from pathlib import Path
from urllib.parse import urlparse
import unittest

APP_ROOT = Path(__file__).resolve().parent.parent


class ReleaseHygieneTest(unittest.TestCase):
    def asset_entries(self):
        lines = (APP_ROOT / 'pubspec.yaml').read_text().splitlines()
        entries = []
        in_assets = False
        for line in lines:
            if re.match(r'^\s+assets:\s*$', line):
                in_assets = True
                continue
            if in_assets:
                m = re.match(r'^\s+-\s+(\S+)\s*$', line)
                if m:
                    entries.append(m.group(1))
                elif line.strip() and not line.startswith('    '):
                    break
        return entries

    def dart_string_const(self, name):
        text = (APP_ROOT / 'lib/src/core/config.dart').read_text()
        m = re.search(r"const String %s = '([^']+)';" % name, text)
        self.assertIsNotNone(m, f'{name} not found in config.dart')
        return m.group(1)

    def test_pubspec_assets_do_not_glob_root_assets_dir(self):
        entries = self.asset_entries()
        self.assertIn('assets/agent_context_defaults.json', entries)
        self.assertIn('assets/prompt_defaults.json', entries)
        self.assertNotIn('assets/', entries,
                         'root assets/ entry would bundle local_keys.json automatically')
        for entry in entries:
            self.assertNotIn('local_keys', entry)

    def test_local_only_opusdocs_is_not_published(self):
        repo_root = APP_ROOT.parent.parent
        attributes = (repo_root / '.gitattributes').read_text().splitlines()
        self.assertIn('opusdocs export-ignore', attributes)
        self.assertIn('opusdocs/** export-ignore', attributes)
        # The private working repository has no remote; the public checkout does.
        remote = subprocess.run(['git', '-C', str(repo_root), 'remote'],
                                capture_output=True, text=True).stdout.strip()
        if remote:
            self.assertFalse((repo_root / 'opusdocs').exists(),
                             'opusdocs/ must not exist in the public repository checkout')
            for path in (APP_ROOT / 'test').rglob('*.dart'):
                self.assertNotIn('opusdocs', path.read_text(),
                                 f'public test depends on private opusdocs: {path}')

    def test_private_tooling_is_not_published(self):
        repo_root = APP_ROOT.parent.parent
        attributes = (repo_root / '.gitattributes').read_text().splitlines()
        names = ('.agents', '.claude', '.codex', '.gemini', '.pi', '.vscode', '.mcp.json',
                 'CLAUDE.md', 'GEMINI.md', 'hooks', 'design', 'website-deploy')
        for name in names:
            self.assertIn(f'{name} export-ignore', attributes)
        remote = subprocess.run(['git', '-C', str(repo_root), 'remote'],
                                capture_output=True, text=True).stdout.strip()
        if remote:
            for name in names:
                self.assertFalse((repo_root / name).exists(),
                                 f'{name} must not exist in the public repository checkout')

    def test_private_preset_audits_are_excluded_from_archives(self):
        repo_root = APP_ROOT.parent.parent
        attributes = (repo_root / '.gitattributes').read_text().splitlines()
        for name in ('silly_tavern_actual_presets_test.dart',
                     'preset_tag_mapping_local_presets_test.dart'):
            self.assertIn(
                f'apps/aicove_flutter/test/features/agent_context/domain/{name} export-ignore',
                attributes,
            )

    def test_default_api_urls_resolve_to_localhost(self):
        for name in ('_defaultApiUrl', '_localApiUrl', '_lanApiUrl'):
            host = urlparse(self.dart_string_const(name)).hostname
            self.assertEqual(host, 'localhost', f'{name} host is {host}')

    def test_publish_release_strips_deepseek_api_key_for_offline_tests(self):
        publish_script = (APP_ROOT / 'tool/publish_release.py').read_text()
        self.assertIn("if k != 'DEEPSEEK_API_KEY'", publish_script)
        self.assertIn('env=env', publish_script)


if __name__ == '__main__':
    unittest.main()
