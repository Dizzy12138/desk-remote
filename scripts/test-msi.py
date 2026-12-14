"""Check Windows installer bindings without running or signing any installer."""
import argparse
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]
installer = root / 'installer/windows'
project = installer / 'DeskRemote.wixproj'
args = argparse.ArgumentParser()
args.add_argument('--build', action='store_true')
build = args.parse_args().build
doc = ET.parse(installer / 'DeskRemote.wxs')
package = doc.find('{*}Package')
assert package.get('Language') == '2052' and package.get('Codepage') == '936'
for node in package.iter():
    for value in node.attrib.values():
        value.encode('cp936')
assert package.get('Scope') == 'perMachine'
version = ET.parse(project).findtext('PropertyGroup/ProductVersion')
assert version == ET.parse(root / 'Sources/DeskWindows/DeskWindows.csproj').findtext('PropertyGroup/Version')
# WiX derives a component GUID from its key path. Each network file must
# be individually repairable, including the driver and both executables.
network_group = package.find('{*}ComponentGroup[@Id="NetworkDaemon"]')
shortcut = package.find('.//{*}File[@Id="DeskRemoteExe"]/{*}Shortcut[@Id="StartMenuShortcut"]')
assert shortcut is not None and shortcut.get('Advertise') == 'yes'
icon = package.find('{*}Icon[@Id="' + shortcut.get('Icon') + '"]')
assert icon is not None and icon.get('Id').endswith('.exe')
assert icon.get('SourceFile') == package.find('.//{*}File[@Id="DeskRemoteExe"]').get('Source')
network_keys = set()
for component in network_group.findall('{*}Component'):
    files = component.findall('{*}File')
    assert len(files) == 1 and files[0].get('KeyPath') == 'yes'
    network_keys.add(files[0].get('Id'))
assert network_keys == {'TailscaledExe', 'TailscaleExe', 'WintunDll', 'TailscaleLicense', 'WintunLicense'}
actions = {node.get('Id'): node for node in doc.findall('.//{*}CustomAction')}
sequence = {node.get('Action') for node in doc.findall('.//{*}InstallExecuteSequence/{*}Custom')}
ui_sequence = {node.get('Action') for node in doc.findall('.//{*}InstallUISequence/{*}Custom')}
# The only client-side action opens the installed app after an interactive install. It runs no maintenance command.
assert ui_sequence == {'LaunchDeskRemote'} and not sequence & ui_sequence
assert actions.keys() == sequence | ui_sequence and actions
launch = actions['LaunchDeskRemote']
assert launch.get('ExeCommand') == '' and launch.get('Return') == 'asyncNoWait' and launch.get('Execute') == 'immediate'
bindings = (root / 'Sources/DeskWindows/WindowsMaintenance.cs').read_text(encoding='utf-8')
for identifier in sequence:
    action = actions[identifier]
    command = action.get('ExeCommand')
    assert action.get('FileRef') == 'DeskRemoteExe'
    assert command.startswith('--desk-msi-') and '"' + command + '"' in bindings
    assert action.get('Impersonate') == ('yes' if command == '--desk-msi-user-cleanup' else 'no')
assert launch.get('FileRef') == 'DeskRemoteExe'
# Uninstall and rollback must never be blocked by a cleanup failure (it is logged to ProgramData instead).
for identifier in ('CleanupNetworkAndFirewall', 'RollbackNewServices', 'CleanupCurrentUserOptIn'):
    assert actions[identifier].get('Return') == 'ignore', identifier
# Ask the tray client to exit without ever terminating by name (the host service shares the file name).
closers = doc.findall('.//{http://wixtoolset.org/schemas/v4/wxs/util}CloseApplication')
assert [c.get('Target') for c in closers] == ['Desk Remote.exe']
assert all(c.get('TerminateProcess') is None and c.get('RebootPrompt') == 'no' and c.get('EndSessionMessage') == 'yes'
           for c in closers)
assert 'WixToolset.Util.wixext' in project.read_text(encoding='utf-8')
assert package.find('{*}Property[@Id="UNATTENDED"]').get('Value') == '0'
assert package.find('{*}Property[@Id="TICKET"]').get('Hidden') == 'yes'
print('PASS Windows MSI references and native commands')
if build:
    if os.name != 'nt':
        raise SystemExit('Building the WiX fixture requires Windows')
    with tempfile.TemporaryDirectory(prefix='desk-msi-fixture-') as work:
        base = Path(work)
        for file in (project, installer / 'DeskRemote.wxs'):
            shutil.copy2(file, base)
        stage = base / 'stage'
        network = base / 'network'
        for folder in [network, stage / 'Sunshine', stage / 'Moonlight']:
            folder.mkdir(parents=True)
        for name in ('tailscaled.exe', 'tailscale.exe', 'wintun.dll', 'LICENSE', 'WINTUN-LICENSE.txt', 'THIRD-PARTY.txt'):
            (network / name).write_bytes(b'fixture')
        for name in ('Desk Remote.exe', 'Sunshine/sunshine.exe', 'Moonlight/Moonlight.exe'):
            (stage / name).write_bytes(b'fixture')
        subprocess.run(['dotnet', 'build', project.name, '-c', 'Release', '-p:RepoRoot=' + str(root),
                        '-p:StageDir=' + str(stage), '-p:NetworkDir=' + str(network), '-o', str(base / 'result')],
                       cwd=base, check=True)
        assert (base / 'result' / f'DeskRemote-{version}-x64.msi').stat().st_size > 0
        print('PASS Windows WiX compilation with temporary fixtures')
