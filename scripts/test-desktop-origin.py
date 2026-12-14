#!/usr/bin/env python3
from pathlib import Path
import subprocess
import sys

def validate(value, mode='test'):
    return subprocess.run([sys.executable, '-I', Path(__file__).with_name('desktop-origin.py'), value, mode],
                          capture_output=True, text=True)

assert validate('', 'release').returncode == 1
assert validate('https://desk.example.org', 'release').returncode == 0
assert validate('https://desk.example.org', 'other').returncode == 1
for value, expected in [
    ('', ''), ('https://desk.EXAMPLE.org:443/', 'https://desk.example.org'),
    ('https://desk:44205', 'https://desk:44205'),
    ('https://[2001:db8::5]:65535/', 'https://[2001:db8::5]:65535'),
    ('https://192.168.1.4:10000', 'https://192.168.1.4:10000')
]:
    result = validate(value)
    assert result.returncode == 0 and result.stdout.strip() == expected, (value, result)

for value in ['https://example.org:0', 'https://example.org:65536', 'https://[::1]',
              'https://[::ffff:7f00:1]', 'https://[::]', 'https://127.0.0.2', 'https://localhost',
              'http://127.0.0.1:8787', 'https://[2001:db8::5]abc', 'https://user:pass@desk',
              'https://desk/?token=123', 'https://example.org:1#fragment', 'https://desk/prefix',
              'https://example.org\n', 'https://.a', 'https://bad..example', 'https://desk:']:
    result = validate(value)
    assert result.returncode == 1 and not result.stdout and 'Traceback' not in result.stderr, value
print('PASS desktop origin validation')
