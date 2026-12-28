# Drives the installed Desk Remote window for windows-rtc.mjs, through the same accessibility names a screen reader uses.
param([Parameter(Mandatory)][ValidateSet('Accept', 'Connect')][string]$Action, [string]$Code, [string]$Password)
$ErrorActionPreference = 'Stop'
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
  throw "Did not find '$Name' in the Desk Remote window"
}
function Press($Element) { $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Type-Into($Element, [string]$Text) {
  $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Text)
}

$button = [System.Windows.Automation.ControlType]::Button
$edit = [System.Windows.Automation.ControlType]::Edit
if ($Action -eq 'Accept') { Press (Find 'OK' $button) }
else {
  Type-Into (Find '远程设备码' $edit) $Code
  Type-Into (Find '远程连接密码' $edit) $Password
  Press (Find '连接' $button)
}
