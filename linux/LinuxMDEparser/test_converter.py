import csv
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).with_name('main.py').resolve()


class ConverterTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.input = self.root / 'wdavhistory'
        self.output = self.root / 'wdavhistory.csv'

    def write(self, value, path=None):
        (path or self.input).write_text(json.dumps(value, ensure_ascii=False), encoding='utf-8')

    def run_cli(self, command='wdavhistory'):
        return subprocess.run(
            [sys.executable, str(SCRIPT), command, '--convert'],
            cwd=self.root, capture_output=True, text=True
        )

    def read_csv(self, path=None):
        with (path or self.output).open(encoding='utf-8', newline='') as output:
            return list(csv.reader(output))

    def test_homogeneous_rows_keep_original_order_and_utf8(self):
        self.write({'events': [{'z': 'café', 'a': '漢字'}, {'z': 'x,y', 'a': 'z'}]})
        self.assertEqual(self.run_cli().returncode, 0)
        self.assertEqual(self.read_csv(), [['z', 'a'], ['café', '漢字'], ['x,y', 'z']])

    def test_later_fields_are_retained(self):
        self.write({'events': [{'id': 1}, {'id': 2, 'later': True}]})
        self.assertEqual(self.run_cli().returncode, 0)
        self.assertEqual(self.read_csv(), [['id', 'later'], ['1', ''], ['2', 'True']])

    def test_empty_record_list_fails_without_creating_csv(self):
        self.write({'events': []})
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('No records', result.stderr)
        self.assertFalse(self.output.exists())

    def test_invalid_row_preserves_existing_csv(self):
        self.write({'events': [{'id': 1}, 2]})
        self.output.write_bytes(b'existing')
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('JSON object', result.stderr)
        self.assertEqual(self.output.read_bytes(), b'existing')

    def test_malformed_json_fails(self):
        self.input.write_text('{', encoding='utf-8')
        self.assertNotEqual(self.run_cli().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_missing_input_fails(self):
        self.assertNotEqual(self.run_cli().returncode, 0)
        self.assertFalse(self.output.exists())

    def test_failed_output_replacement_cleans_temporary_file(self):
        self.write({'events': [{'id': 1}]})
        self.output.mkdir()
        result = self.run_cli()
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue(self.output.is_dir())
        self.assertEqual({p.name for p in self.root.iterdir()}, {self.input.name, self.output.name})

    def test_real_time_protection_uses_documented_file_names(self):
        self.write({'events': [{'id': 1}]}, self.root / 'real_time_protection.json')
        self.assertEqual(self.run_cli('real-time-protection').returncode, 0)
        self.assertEqual(self.read_csv(self.root / 'real_time_protection.csv'), [['id'], ['1']])
