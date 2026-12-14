param([ValidateRange(5,3600)][int]$Seconds=720);
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use Windows PowerShell 5.1 with -STA' };
if (-not ('DeskMotionProbe' -as [type])) {
Add-Type -AssemblyName WindowsBase,PresentationCore,PresentationFramework,System.Xaml;
$refs = [Windows.Window],[Windows.Media.CompositionTarget],[Windows.Threading.DispatcherTimer],[System.Xaml.XamlReader],[Diagnostics.Stopwatch] | ForEach-Object { $_.Assembly.Location };
Add-Type -ReferencedAssemblies $refs -IgnoreWarnings -Path (Join-Path $PSScriptRoot "DeskMotionProbe.cs");
};
$file='wpf-'+[guid]::NewGuid().ToString('N')+'.csv';
Write-Output $file;
[DeskMotionProbe]::new().Run((Join-Path $PWD.Path $file),$Seconds);
