# Drives the installed Desk Remote window for windows-rtc.mjs, through the same accessibility names a screen reader uses.
param([Parameter(Mandatory)][ValidateSet('Accept', 'Connect', 'Picture', 'Control', 'Close')][string]$Action, [string]$Code, [string]$Password, [string]$Path)
$ErrorActionPreference = 'Stop'
if ($Action -eq 'Picture') {
  Add-Type -AssemblyName System.Drawing, System.Windows.Forms
  $area = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
  $bitmap = [System.Drawing.Bitmap]::new($area.Width, $area.Height)
  [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen($area.Location, [System.Drawing.Point]::Empty, $area.Size)
  $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Jpeg)
  return
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$auto = [System.Windows.Automation.AutomationElement]

function Find([string]$Name, [System.Windows.Automation.ControlType]$Type, [int]$Seconds = 40) {
  $condition = [System.Windows.Automation.AndCondition]::new(
    [System.Windows.Automation.PropertyCondition]::new($auto::NameProperty, $Name),
    [System.Windows.Automation.PropertyCondition]::new($auto::ControlTypeProperty, $Type))
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    foreach ($process in Get-Process -Name 'Desk Remote' -ErrorAction SilentlyContinue | Where-Object SessionId -ne 0) {
      $windows = $auto::RootElement.FindAll('Children',
        [System.Windows.Automation.PropertyCondition]::new($auto::ProcessIdProperty, $process.Id))
      foreach ($window in $windows) {
        $found = $window.FindFirst('Descendants', $condition)
        if ($found -and $found.Current.IsEnabled) { return $found }
      }
    }
    Start-Sleep -Milliseconds 300
  }
  $seen = foreach ($process in Get-Process -Name 'Desk Remote' -ErrorAction SilentlyContinue) {
    "process $($process.Id)"
    $auto::RootElement.FindAll('Children', [System.Windows.Automation.PropertyCondition]::new($auto::ProcessIdProperty, $process.Id)) | ForEach-Object {
      "window '$($_.Current.Name)'"
      $_.FindAll('Descendants', [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
        "  $($_.Current.ControlType.ProgrammaticName) '$($_.Current.Name)' $($_.Current.IsEnabled)" }
    }
  }
  $seen | Out-Host
  throw "Did not find '$Name'"
}
function Press($Element) { $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Type-Into($Element, [string]$Text) {
  $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Text)
}

$button = [System.Windows.Automation.ControlType]::Button
$edit = [System.Windows.Automation.ControlType]::Edit
if ($Action -eq 'Accept') {
  # A system message box: its buttons have no invoke pattern here, only a window handle.
  $ok = Find 'OK' ([System.Windows.Automation.ControlType]::Pane)
  $send = Add-Type -PassThru -Namespace Desk -Name Message -MemberDefinition '[DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr w, IntPtr l);'
  if (-not $send::PostMessageW([IntPtr]$ok.Current.NativeWindowHandle, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)) { throw 'BM_CLICK failed' }
}
elseif ($Action -in 'Control', 'Close') {
  # The window of the remote desktop: "<device> · Desk Remote".
  $viewer = Get-Process -Name 'Desk Remote' | Where-Object SessionId -ne 0 | ForEach-Object {
    $auto::RootElement.FindAll('Children', [System.Windows.Automation.PropertyCondition]::new($auto::ProcessIdProperty, $_.Id))
  } | Where-Object { $_.Current.Name -like '* · Desk Remote' } | Select-Object -First 1
  if (-not $viewer) { throw 'The remote desktop window is not open' }
  $handle = [IntPtr]$viewer.Current.NativeWindowHandle
  $native = Add-Type -PassThru -Namespace Desk -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool PostMessageW(IntPtr window, uint message, IntPtr w, IntPtr l);
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
[DllImport("user32.dll")] public static extern void keybd_event(byte key, byte scan, uint flags, UIntPtr extra);
'@
  if ($Action -eq 'Close') { [void]$native::PostMessageW($handle, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero); return }
  [void]$native::SetForegroundWindow($handle)
  $box = $viewer.Current.BoundingRectangle
  [void]$native::SetCursorPos([int]($box.X + $box.Width / 2), [int]($box.Y + $box.Height * 0.6))
  Start-Sleep -Milliseconds 200
  $native::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero); Start-Sleep -Milliseconds 60; $native::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero)
  Start-Sleep -Milliseconds 300
  foreach ($key in @(0x11, 0x1D, 0), @(0x43, 0x2E, 0), @(0x43, 0x2E, 2), @(0x11, 0x1D, 2)) {
    $native::keybd_event($key[0], $key[1], $key[2], [UIntPtr]::Zero); Start-Sleep -Milliseconds 40
  }
}
else {
  Type-Into (Find '远程设备码' $edit) $Code
  Type-Into (Find '远程连接密码' $edit) $Password
  Press (Find '连接' $button)
}
