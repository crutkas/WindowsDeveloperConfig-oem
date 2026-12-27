<#
.SYNOPSIS
  Checks that App Installer updating itself during a run doesn't fail Apply, Check or Uninstall. A simulated winget.exe
  refuses to start, then moves to a new folder; nothing real is installed or removed.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$stepsDirectory = Join-Path $PSScriptRoot '..\..\windows-dev-config\steps'
. (Join-Path $stepsDirectory '_environment.ps1')
. (Join-Path $stepsDirectory '_retry.ps1')
. (Join-Path $stepsDirectory '_winget.ps1')

$script:passed = 0
$script:failed = 0
function Check([string] $Name, [scriptblock] $Action) {
    try {
        & $Action
        Write-Host "PASS  $Name" -ForegroundColor Green
        $script:passed++
    } catch {
        Write-Host "FAIL  ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    }
}
function Assert($Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

$oldWinget = 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.29.379.0_x64__8wekyb3d8bbwe\winget.exe'
$newWinget = 'C:\Program Files\WindowsApps\Microsoft.DesktopAppInstaller_1.30.320.0_x64__8wekyb3d8bbwe\winget.exe'

# The simulated App Installer: winget.exe runs from the old folder until the update starts after $StartsAfter runs.
# Then the old copy is denied once, gone for $GoneFor lookups, and the new copy runs.
function Use-Update([int] $StartsAfter = 1, [int] $GoneFor = 2, [switch] $NeverReturns) {
    $script:runs = [Collections.Generic.List[string]]::new()
    $script:sleeps = 0
    $script:startsAfter = $StartsAfter
    $script:goneFor = $GoneFor
    $script:neverReturns = [bool]$NeverReturns
    $script:updating = $false
    $script:lookups = 0
    $script:exitCode = 0
    $Script:DevConfigWinGetStarted = $false
    Remove-Variable -Name DevConfigWingetAllVersions -Scope Script -ErrorAction SilentlyContinue
}
function Resolve-DevConfigWinGetPath {
    if (-not $script:updating) { return $oldWinget }
    $script:lookups++
    if ($script:neverReturns -or $script:lookups -le $script:goneFor) { return $null }
    return $newWinget
}
function Invoke-DevConfigNativeCommand {
    param($FilePath, $Arguments, $TimeoutSeconds)
    if ($FilePath -eq $oldWinget -and $script:runs.Count -ge $script:startsAfter) {
        $script:updating = $true
        throw [Management.Automation.ApplicationFailedException]::new("Program 'winget.exe' failed to run: Access is denied",
            [ComponentModel.Win32Exception]::new(5))
    }
    $script:runs.Add("$(Split-Path (Split-Path $FilePath -Parent) -Leaf) $($Arguments -join ' ')")
    [pscustomobject]@{ ExitCode = $script:exitCode; Output = '1.30.320' }
}
function Start-Sleep { param([int] $Seconds) $script:sleeps += $Seconds }
function Invoke-DevConfigUserTool { param($Name, $Arguments, $TimeoutSeconds) [pscustomobject]@{ ExitCode = 0; Output = '' } }
function Get-AppxPackage { @() }
function Runs([string] $Pattern) { return , @($script:runs | Where-Object { $_ -like $Pattern }) }

Check 'Uninstall: a machine-scope removal that hits the update waits for it, then removes every app once' {
    Use-Update -StartsAfter 2
    $log = Invoke-DevConfigPackageCleanup -Ids @('OpenJS.NodeJS.LTS', 'Python.PythonInstallManager') 6>&1 | Out-String
    foreach ($id in 'OpenJS.NodeJS.LTS', 'Python.PythonInstallManager') {
        Assert ((Runs "* uninstall $id * machine *").Count -eq 1) "$id must be removed once at machine scope: $($script:runs -join ' | ')"
    }
    Assert ((Runs '*1.30.320.0* uninstall Python.PythonInstallManager * machine *').Count -eq 1) "The removal that hit the update must run on the new winget.exe: $($script:runs -join ' | ')"
    Assert ($log -match 'App Installer may be updating') "The wait must be logged: $log"
}

Check 'Check: a winget list that hits the update waits for it and still reports the result' {
    Use-Update -StartsAfter 1
    $script:exitCode = $Script:DevConfigWingetNotFound
    $absent = Invoke-DevConfigPackageCleanup -Ids @('OpenJS.NodeJS.LTS') -CheckOnly 6>$null
    Assert ($absent -eq $true) 'An app winget no longer lists must check as removed.'
    Assert ((Runs '*1.30.320.0* list OpenJS.NodeJS.LTS * machine *').Count -eq 1) "The machine-scope check must run once, on the new winget.exe: $($script:runs -join ' | ')"
}

Check 'Apply: a winget install that hits the update waits for it, then installs once' {
    Use-Update -StartsAfter 1
    $null = Invoke-DevConfigWingetCli -Arguments @('--version')
    $Script:DevConfigWinGetMode = 'Cli'
    Install-DevConfigWingetPackage -Id 'Git.Git' 6>$null
    Assert ((Runs '* install --id Git.Git *').Count -eq 1) "The install must run once: $($script:runs -join ' | ')"
    Assert ((Runs '*1.30.320.0* install --id Git.Git *').Count -eq 1) 'The install must run from the new winget.exe.'
}

Check 'Apply: the read-back after a stuck module install also follows the update' {
    Use-Update -StartsAfter 1
    $null = Invoke-DevConfigWingetCli -Arguments @('--version')
    Assert ((Test-DevConfigWinGetReadBack -Operation Install -Id 'Git.Git' 6>$null) -eq $true) 'The read-back must still answer.'
    Assert ((Runs '*1.30.320.0* list --id Git.Git *').Count -eq 1) "The read-back must run on the new winget.exe: $($script:runs -join ' | ')"
}

Check 'A winget.exe that started is never run again, whatever it returned' {
    Use-Update -StartsAfter 99
    $script:exitCode = -2147024891
    $result = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'Example.Tool')
    Assert ($result.ExitCode -eq -2147024891 -and $script:runs.Count -eq 1 -and $script:sleeps -eq 0) "Access denied from winget itself must be returned, not retried: $($script:runs -join ' | ')"

    function Invoke-DevConfigNativeCommand { param($FilePath, $Arguments, $TimeoutSeconds) $script:runs.Add($FilePath); throw [TimeoutException]::new('stopped') }
    try {
        $script:runs.Clear()
        $threw = $false
        try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'Example.Tool') -TimeoutSeconds 5 } catch [TimeoutException] { $threw = $true }
        Assert ($threw -and $script:runs.Count -eq 1 -and $script:sleeps -eq 0) 'A timed-out winget.exe must not be retried.'
    } finally {
        Remove-Item Function:\Invoke-DevConfigNativeCommand
    }
}

Check 'A machine where winget.exe never started does not wait' {
    Use-Update -StartsAfter 0
    $failure = $null
    try { $null = Invoke-DevConfigWinGetExe -Arguments @('--version') } catch { $failure = $_.Exception }
    Assert ($failure -is [Management.Automation.ApplicationFailedException]) "The launch error must come back as it was: $failure"
    Assert ($script:sleeps -eq 0) 'Nothing ever ran, so there is no update to wait for.'

    Use-Update -NeverReturns
    $script:updating = $true
    $failure = $null
    try { $null = Invoke-DevConfigWinGetExe -Arguments @('--version') } catch { $failure = $_.Exception }
    Assert ($failure -is [Management.Automation.CommandNotFoundException]) "A missing winget.exe must fail as before: $failure"
    Assert ($script:sleeps -eq 0) 'A missing winget.exe that never ran must fail at once.'
    Assert (-not (Test-DevConfigWingetCliUsable)) 'winget.exe must not count as usable.'
}

Check 'An update that never finishes gives up after the wait, says so, and returns the first error' {
    Use-Update -StartsAfter 1 -NeverReturns
    $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
    $script:failure = $null
    $log = & { try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'Example.Tool') } catch { $script:failure = $_.Exception } } 6>&1 | Out-String
    $failure = $script:failure
    Assert ($failure -is [Management.Automation.ApplicationFailedException]) "The first error must come back: $failure"
    Assert ($script:sleeps -eq 120) "The wait must be bounded at 120 seconds, not $($script:sleeps)."
    Assert ($script:runs.Count -eq 1) 'Only the earlier run may have started.'
    Assert ($log -match 'waiting up to 120 seconds' -and $log -match 'still waiting for winget.exe -- 30s' -and $log -match 'still could not start after 120 seconds') "The wait must be logged: $log"
}

Check 'Cancelling the run stops the wait at once' {
    $shell = [PowerShell]::Create()
    try {
        $null = $shell.AddScript({
            param($Steps)
            . (Join-Path $Steps '_environment.ps1')
            function Resolve-DevConfigWinGetPath { $null }
            $Script:DevConfigWinGetStarted = $true
            Invoke-DevConfigWinGetExe -Arguments @('--version') 6>$null
        }).AddArgument((Resolve-Path $stepsDirectory).Path)
        $pending = $shell.BeginInvoke()
        [Threading.Thread]::Sleep(3000)
        Assert (-not $pending.IsCompleted) 'The wait must still be running before the cancel.'
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $shell.Stop()
        Assert ($timer.Elapsed.TotalSeconds -lt 5) "Stopping took $([int]$timer.Elapsed.TotalSeconds) seconds."
        Assert ($shell.InvocationStateInfo.State -eq 'Stopped') "Unexpected state: $($shell.InvocationStateInfo.State)"
    } finally {
        $shell.Dispose()
    }
}

Write-Host "Results: $script:passed passed, $script:failed failed."
if ($script:failed) { exit 1 }
