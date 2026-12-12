param([ValidateSet('DiskMark', 'DiskInfo')] [string] $App)
$ErrorActionPreference = 'Stop'

$installer = Join-Path $env:RUNNER_TEMP WindowsAppRuntimeInstall-x64.exe
Write-Host 'Downloading the Windows App Runtime'
Invoke-WebRequest 'https://aka.ms/windowsappsdk/2.7/2.7.0/windowsappruntimeinstall-x64.exe' -OutFile $installer -TimeoutSec 40
Write-Host 'Checking the Windows App Runtime signature'
if ((Get-AuthenticodeSignature $installer).Status -ne 'Valid') { throw 'Invalid Windows App Runtime signature' }
Write-Host 'Installing the Windows App Runtime'
$install = Start-Process $installer -ArgumentList '--quiet' -Wait -PassThru
if ($install.ExitCode -ne 0) { throw "Runtime installation exited with $($install.ExitCode)" }

Write-Host 'Preparing app launch'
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
    if ($window) {
        $window.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition) |
            ForEach-Object { Write-Host "$($_.Current.ControlType.ProgrammaticName) [$($_.Current.AutomationId)] $($_.Current.Name)" }
    }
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
        # The NVMe identify model can differ from the WMI friendly name.
        $modelCondition = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::AutomationIdProperty, 'ModelText')
        $findDiskView = {
            $model = $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $modelCondition)
            if ($model -and $model.Current.Name.Trim()) { return $model }
        }
        $diskView = Wait-For $findDiskView 'populated or empty disk view' -Seconds 60
        Write-Host "CrystalDiskInfo disk view: $($diskView.Current.Name)"
        $shell = New-Object -ComObject WScript.Shell
        if (!$shell.AppActivate($process.Id)) { throw 'Could not activate CrystalDiskInfo' }
        $shell.SendKeys('{F6}')
        Start-Sleep -Seconds 2
        Wait-For $findDiskView 'disk view after F6' | Out-Null
        $firstRow = Find-Name 'Power Cycles'
        if ($firstRow) { $oldId = $firstRow.GetRuntimeId() -join ',' }
        $shell.SendKeys('{F5}')
        Start-Sleep -Seconds 2
        Wait-For $findDiskView 'disk view after F5' | Out-Null
        Write-Host 'CrystalDiskInfo displayed its disk view after F6 and F5.'
        if ($firstRow) {
            $newRow = Wait-For { Find-Name 'Power Cycles' } 'SMART attribute after refresh'
            Write-Host "Power Cycles element retained after F5: $(($newRow.GetRuntimeId() -join ',') -eq $oldId)"
        }
        Set-Clipboard -Value 'Awaiting report'
        $shell.SendKeys('^c')
        Start-Sleep -Milliseconds 800
        if ((Get-Clipboard -Raw) -eq 'Awaiting report') {
            Write-Host 'Invoking Copy through the Edit menu.'
            $edit = Find-Name 'Edit'
            $edit.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
            Invoke-Control (Wait-For { Find-Name 'Copy' } 'Copy menu command')
        }
        Wait-For { (Get-Clipboard -Raw) -match '(?s)CrystalDiskInfo .*Crystal Dew World' } 'clipboard report' | Out-Null
        Write-Host 'Verified asynchronous CrystalDiskInfo clipboard report.'
        return
    }

    Invoke-Control (Wait-For { $all = Find-Name 'All'; if ($all.Current.IsEnabled) { $all } } 'enabled All button')
    $ok = Wait-For { Find-Name 'OK' } 'dismiss failure button'
    if (!(Find-Name 'DiskSpd could not complete the benchmark.')) {
        Write-Host 'The dialog message was not exposed through UI Automation.'
    }
    Invoke-Control $ok
    Wait-For { Find-Name 'All' } 'idle state after failure' | Out-Null
    Check-Cleanup
    Write-Host 'Invalid DiskSpd showed an error and removed the test directory.'

    $release = Join-Path $env:RUNNER_TEMP CrystalDiskMarkRelease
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
