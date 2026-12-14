#!/bin/bash
# Only protocol interoperability. No real mesh connection, credentials or installation.
set -euo pipefail
umask 077
root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d /private/tmp/desk-peer-files.XXXXXX)"
host_pid=""
cleanup() {
    if [[ -n "$host_pid" ]]; then
        kill "$host_pid" 2>/dev/null || true
        wait "$host_pid" 2>/dev/null || true
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT
cd "$work"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DOTNET_ROOT="$root/local/windows-sdk"
export DOTNET_CLI_HOME="$work/home" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE=1
export NUGET_PACKAGES="$work/packages"
dotnet="$DOTNET_ROOT/dotnet"
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
export NO_PROXY=127.0.0.1,localhost
cp "$root/Sources/DeskWindows/PeerTransfer.cs" "$root/scripts/interop/PeerTransferHost.cs" .
cat >Fixture.csproj <<'XML'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net10.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <NuGetAudit>false</NuGetAudit>
  </PropertyGroup>
</Project>
XML
echo '<configuration><packageSources><clear /></packageSources></configuration>' > NuGet.Config
"$dotnet" build Fixture.csproj -c Release --nologo --disable-build-servers -v quiet
swiftc -swift-version 6 -parse-as-library -module-cache-path "$work/swift-cache" \
  "$root/Sources/DeskCore/"{DeskAPI,PeerFileTransfer,PeerFileClient,SessionControls}.swift \
  "$root/scripts/interop/PeerTransferProbe.swift" -o probe
"$dotnet" bin/Release/net10.0/Fixture.dll &
host_pid=$!
for ((i=0; i<200; i++)); do
    [[ -f settings.json ]] && break
    kill -0 "$host_pid"
    sleep .05
done
[[ -f settings.json ]] || { echo "Local fixture did not start" >&2; exit 1; }
./probe
touch done
wait "$host_pid"
host_pid=""
