# Drives the installed Desk Remote window for windows-rtc.mjs, through the same accessibility names a screen reader uses.
param([Parameter(Mandatory)][ValidateSet('Accept', 'Connect', 'Picture')][string]$Action, [string]$Code, [string]$Password, [string]$Path)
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
else {
  Type-Into (Find '远程设备码' $edit) $Code
  Type-Into (Find '远程连接密码' $edit) $Password
  Press (Find '连接' $button)
}
