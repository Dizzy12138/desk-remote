"""Add system-volume constraints and native Installer pages to a synthesized distribution."""
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

path, mode = Path(sys.argv[1]), sys.argv[2]
doc = ET.parse(path)
root = doc.getroot()
options = root.find('options')
expected = {'com.deskremote.network-agent', 'com.deskremote.app'}
components = [ref for ref in root.findall('pkg-ref') if ref.text and ref.text.strip()]
if options is None or {ref.get('id') for ref in components} != expected or len(components) != 2:
    raise SystemExit('无法确认安装组件，已停止构建。')
if mode not in ('test', 'release'):
    raise SystemExit('安装模式无效。')
# Universal: Apple silicon and Intel. Hosting on Intel depends on the bundled
# Sunshine build (the app checks its architecture at runtime).
options.set('hostArchitectures', 'arm64,x86_64')
ET.SubElement(root, 'title').text = 'Desk Remote' if mode == 'release' else 'Desk Remote（仅供内部测试）'
ET.SubElement(root, 'domains', enable_anywhere='false', enable_currentUserHome='false', enable_localSystem='true')
versions = ET.SubElement(ET.SubElement(root, 'volume-check'), 'allowed-os-versions')
ET.SubElement(versions, 'os-version', min='14.0')
for key in ('welcome', 'conclusion'):
    ET.SubElement(root, key, file=key + '.html', **{'mime-type': 'text/html'})
app = next(ref for ref in root.findall('pkg-ref')
           if ref.get('id') == 'com.deskremote.app' and ref not in components)
close = ET.SubElement(app, 'must-close')
for identifier in ('com.deskremote.app', 'local.deskremote.controller'):
    ET.SubElement(close, 'app', id=identifier)
doc.write(path, encoding='utf-8', xml_declaration=True)
