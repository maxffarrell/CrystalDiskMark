param([ValidateSet('DiskMark', 'DiskInfo')] [string] $App)
$ErrorActionPreference = 'Stop'

$installer = Join-Path $env:RUNNER_TEMP WindowsAppRuntimeInstall-x64.exe
Invoke-WebRequest 'https://aka.ms/windowsappsdk/2.7/2.7.0/windowsappruntimeinstall-x64.exe' -OutFile $installer
if ((Get-AuthenticodeSignature $installer).Status -ne 'Valid') { throw 'Invalid Windows App Runtime signature' }
$install = Start-Process $installer -ArgumentList '--quiet' -Wait -PassThru
if ($install.ExitCode -ne 0) { throw "Runtime installation exited with $($install.ExitCode)" }

$output = Resolve-Path 'src/Build/WinUI/x64/Release'
$scratch = New-Item (Join-Path $env:RUNNER_TEMP benchmark-scratch) -ItemType Directory
if ($App -eq 'DiskMark') {
    @"
[Setting]
TestCount=0
TestSize=0
MeasureTime=2
IntervalTime=0
DriveLetter=99
TargetPath=$($scratch.FullName)
"@ | Set-Content (Join-Path $output DiskMarkWinUI.ini) -Encoding Unicode
    $diskspd = Join-Path $output 'CdmResource/diskspd/diskspd64.exe'
    New-Item (Split-Path $diskspd) -ItemType Directory -Force | Out-Null
    Set-Content $diskspd 'Invalid Windows executable'
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
function Wait-For([scriptblock] $GetValue, [string] $What, [int] $Seconds = 30) {
    $limit = (Get-Date).AddSeconds($Seconds)
    do {
        if ($process.HasExited) { throw "App exited with $($process.ExitCode) while waiting for $What" }
        $value = & $GetValue
        if ($value) { return $value }
        Start-Sleep -Milliseconds 200
    } while ((Get-Date) -lt $limit)
    throw "Timed out waiting for $What"
}
function Find-Name([string] $Name) {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::NameProperty, $Name)
    $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}
function Invoke-Control($Control) {
    $Control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Check-Cleanup {
    if (Get-ChildItem $scratch) { throw 'Benchmark left temporary files behind' }
}

$process = Start-Process (Join-Path $output "${App}WinUI.exe") -ArgumentList runas -WorkingDirectory $output -PassThru
try {
    $handle = Wait-For { $process.Refresh(); if ($process.MainWindowHandle -ne 0) { $process.MainWindowHandle } } 'main window'
    $window = [Windows.Automation.AutomationElement]::FromHandle($handle)
    if ($window.Current.Name -notlike "Crystal${App}*") { throw "Unexpected main window $($window.Current.Name)" }
    Write-Host "Launched $($window.Current.Name)"

    if ($App -eq 'DiskInfo') {
        Wait-For { Find-Name 'Health Status' } 'health status view' | Out-Null
        Wait-For { Find-Name 'Disk Not Found' } 'no-SMART-disk view' -Seconds 60 | Out-Null
        $shell = New-Object -ComObject WScript.Shell
        if (!$shell.AppActivate($process.Id)) { throw 'Could not activate CrystalDiskInfo' }
        $shell.SendKeys('{F6}')
        Wait-For { Find-Name 'Disk Not Found' } 'disk view after F6' | Out-Null
        $shell.SendKeys('{F5}')
        Start-Sleep -Seconds 2
        if ($process.HasExited) { throw "Refresh exited with $($process.ExitCode)" }
        Write-Host 'CrystalDiskInfo displayed its disk view and remained running after F6 and F5.'
        return
    }

    Invoke-Control (Wait-For { Find-Name 'All' } 'All button')
    Wait-For { Find-Name 'DiskSpd could not complete the benchmark.' } 'DiskSpd failure dialog' | Out-Null
    Invoke-Control (Wait-For { Find-Name 'OK' } 'dismiss failure button')
    Wait-For { Find-Name 'All' } 'idle state after failure' | Out-Null
    Check-Cleanup
    Write-Host 'Invalid DiskSpd showed an error and removed the test directory.'

    $zip = Join-Path $env:RUNNER_TEMP CrystalDiskMark9_0_3.zip
    & curl.exe --fail --location --retry 2 --max-time 30 -o $zip 'https://downloads.sourceforge.net/project/crystaldiskmark/9.0.3/CrystalDiskMark9_0_3.zip'
    if ($LASTEXITCODE) { throw 'Could not download the upstream benchmark resources' }
    $release = Join-Path $env:RUNNER_TEMP CrystalDiskMarkRelease
    Expand-Archive $zip $release
    $diskspdSource = Get-ChildItem $release -Recurse -Filter diskspd64.exe | Select-Object -First 1
    if (!$diskspdSource) { throw 'The CrystalDiskMark release is missing diskspd64.exe' }
    Copy-Item $diskspdSource.FullName $diskspd -Force
    Invoke-Control (Wait-For { Find-Name 'All' } 'All button before benchmark')
    Wait-For { Find-Name 'Stop' } 'active benchmark' | Out-Null
    Wait-For { Find-Name 'All' } 'completed benchmark' -Seconds 100 | Out-Null
    if (Find-Name 'DiskSpd could not complete the benchmark.') { throw 'Upstream DiskSpd failed' }
    Check-Cleanup
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Text)
    $scores = @($window.FindAll([Windows.Automation.TreeScope]::Descendants, $condition) |
        ForEach-Object { $_.Current.Name } | Where-Object { $_ -match '^\d+\.\d{2}$' -and [double]$_ -gt 0 })
    if ($scores.Count -lt 8) { throw "Expected eight positive read/write results; observed $($scores.Count)" }
    Write-Host 'All eight measured benchmark results were positive, and cleanup completed.'

    Invoke-Control (Wait-For { Find-Name 'All' } 'All button before rerun')
    $stop = Wait-For { Find-Name 'Stop' } 'active rerun'
    Start-Sleep -Seconds 1
    Invoke-Control $stop
    Wait-For { Find-Name 'All' } 'idle state after Stop' -Seconds 10 | Out-Null
    Check-Cleanup
    Write-Host 'Stopped the second run and verified cleanup.'
} finally {
    if (!$process.HasExited) {
        [void]$process.CloseMainWindow()
        if (!$process.WaitForExit(5000)) { $process.Kill() }
    }
}
