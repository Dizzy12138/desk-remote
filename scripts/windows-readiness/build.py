"""Build the standalone offline probe; no installer, production app or service code is run."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
SDK = ROOT / 'local/windows-sdk'
OUT = ROOT / 'local/validation-1.0.1/next'
VENDOR = ROOT / 'local/windows-vendor'
NETWORK = ROOT / 'local/direct-win'


def digest(data):
    return hashlib.sha256(data).hexdigest()


def layout_fixture(source):
    # Extract the actual declarations, dimensions, rows, cards, styles and DPI handlers.
    # Exclude DeskClient, its constructor, IPC, settings, timers and *all* button actions.
    def part(start, end):
        if source.count(start) != 1 or source.count(end) != 1:
            raise ValueError('Window source changed; review fixture: ' + start)
        return source[source.index(start):source.index(end, source.index(start))]

    actions = re.compile(r'^        (\w+) = MakeButton\(("[^"]*"),.*$', re.M)
    text = 'namespace DeskWindows;\ninternal sealed partial class DeskWindow : Form\n{\n'
    text += part('    private static readonly Color Accent', '    private readonly DeskClient client')
    text += part('    private readonly Panel updateBar', '    private readonly ToolStripMenuItem trayDisconnectItem')
    text += '    internal DeskWindow()\n    {\n'
    text += part('        SuspendLayout();\n        AutoScaleDimensions', '        using var iconData')
    text += part('        quality.Items.AddRange', '        enrollLinkButton = MakeButton')
    text += ''.join(f'        {var} = MakeButton({label});\n' for var, label in actions.findall(source))
    text += part('        transferActionButton = new Button', '        transferActionButton.Click +=')
    text += actions.sub('', part('        var toolsLayout = new TableLayoutPanel', '        var loginSetting = LoginStartup.Read()'))
    text += '        bool? loginSetting = false;\n'
    text += part('        var launchOnLogin = new CheckBox', '        launchOnLogin.Click +=').replace(
        'WindowsMaintenance.RunningInstalled', 'true')
    text += part('        content.Controls.Add(Row(controllerAccountButton', '        var trayMenu = new ContextMenuStrip')
    text += part('        ResumeLayout(true);\n        Load +=', '    private DialogResult ShowAdaptive').replace(
        'if (closing || IsDisposed)', 'if (IsDisposed)')
    text += part('    private static FlowLayoutPanel Row(', '    private Button MakeButton(')
    text += '    private static Button MakeButton(string text)\n    {\n'
    text += part('        var button = new Button\n', '        button.Click += async')
    text += '        return button;\n    }\n}\n'
    if re.search(r'DeskClient|Launch|Process\.|Registry|File\.|\.Click\s*\+=|\.Shown\s*\+=|Installation\.', text):
        raise ValueError('Found a non-visual dependency in the generated form')
    return text


def prepare(work):
    (work / 'Layout.g.cs').write_text(layout_fixture((ROOT / 'Sources/DeskWindows/Program.cs').read_text()))
    # Use exactly the product's pinned archives and direct-only component build.
    for name in ('Sunshine.zip', 'Moonlight.zip'):
        (work / name).write_bytes((VENDOR / name).read_bytes())
    for name in ('tailscale.exe', 'tailscaled.exe', 'wintun.dll', 'LICENSE', 'WINTUN-LICENSE.txt', 'direct-only.sha256'):
        (work / name).write_bytes((NETWORK / name).read_bytes())
    for tool, args in [('verify-direct-network.py', [work, 'windows']),
                       ('verify-distribution.py', ['windows-assets', work])]:
        subprocess.run([sys.executable, '-I', HERE.parent / tool, *args], check=True)
    digests = {}
    for name, prefix in [('Sunshine.zip', ''), ('Moonlight.zip', 'Moonlight/')]:
        with zipfile.ZipFile(work / name) as archive:
            for item in archive.infolist():
                if not item.is_dir():
                    digests[prefix + item.filename] = digest(archive.read(item))
    for name in ('tailscale.exe', 'tailscaled.exe', 'wintun.dll', 'LICENSE', 'WINTUN-LICENSE.txt'):
        digests['Network/' + name] = digest((work / name).read_bytes())
    (work / 'digests.json').write_text(json.dumps(digests, sort_keys=True))
    return digest((work / 'Sunshine.zip').read_bytes())


def main():
    os.umask(0o077)
    OUT.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT.parent, prefix='win-probe-') as directory:
        work = Path(directory)
        expected = prepare(work)
        env = dict(os.environ, DOTNET_CLI_TELEMETRY_OPTOUT='1', DOTNET_NOLOGO='1',
                   DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE='true', DOTNET_CLI_HOME=str(SDK),
                   NUGET_PACKAGES=str(SDK / 'nuget'))
        subprocess.run([SDK / 'dotnet', 'publish', HERE / 'WindowsReadiness.csproj', '-c', 'Release',
                        '-r', 'win-x64', '--self-contained', 'true', '--source', SDK / 'nuget',
                        '--artifacts-path', work / 'obj', '--disable-build-servers', '-p:NuGetAudit=false',
                        '-p:ProbeInputs=' + str(work), '-warnaserror', '-o', work / 'app'], env=env, check=True)
        artifact, = (work / 'app').iterdir()
        data = artifact.read_bytes()
        if data[:2] != b'MZ' or not artifact.name.endswith('.exe') or expected.encode() not in (HERE / 'Probe.cs').read_bytes():
            raise RuntimeError('Check PE output and runtime source pin')
        target = OUT / 'DeskRemote-Readiness-Diagnostics.exe'
        artifact.replace(target)
        print(digest(data), target)


if __name__ == '__main__':
    main()
