<#
.SYNOPSIS
  Checks that App Installer updating itself during a run doesn't fail Apply, Check or Uninstall, at machine or user scope.
  A simulated winget.exe refuses to start, then moves to a new folder; nothing real is installed or removed.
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
    $script:timeouts = [Collections.Generic.List[int]]::new()
    $script:userGoneFor = 0
    $script:userExitCode = 0
    $Script:DevConfigWinGetStarted = $false
    $Script:DevConfigWinGetWaitExpired = $false
    $Script:DevConfigWinGetUserWaitExpired = $false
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
    $script:timeouts.Add([int]$TimeoutSeconds)
    [pscustomobject]@{ ExitCode = $script:exitCode; Output = '1.30.320' }
}
function Start-Sleep { param([int] $Seconds) $script:sleeps += $Seconds }
$script:signedIn = $true
function Test-DevConfigIsAdmin { $true }
function Test-DevConfigRunsForSignedInUser { $script:signedIn }
# The per-user task: 9009 while the user's winget.exe can't start, as Get-DevConfigUnelevatedScript reports it.
function Invoke-DevConfigUserTool {
    param($Name, $Arguments, $TimeoutSeconds)
    if ($script:userGoneFor -gt 0) {
        $script:userGoneFor--
        return [pscustomobject]@{ ExitCode = 9009; Output = "Program 'winget.exe' failed to run: Access is denied" }
    }
    $script:runs.Add("user $($Arguments -join ' ')")
    [pscustomobject]@{ ExitCode = $script:userExitCode; Output = '' }
}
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

Check 'Uninstall: a user-scope removal that hits the update waits for it, then removes the app once' {
    Use-Update -StartsAfter 99
    $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
    # Two probes fail and the third starts; the removal itself failed before them.
    $script:userGoneFor = 3
    $log = Invoke-DevConfigPackageCleanup -Ids @('Git.Git') 6>&1 | Out-String
    Assert ((Runs 'user uninstall Git.Git * user *').Count -eq 1) "The user-scope removal must run once: $($script:runs -join ' | ')"
    Assert ((Runs 'user --version').Count -eq 1) "The wait must probe as the user: $($script:runs -join ' | ')"
    Assert ($log -match 'App Installer may be updating') "The wait must be logged: $log"

    Use-Update -StartsAfter 99
    $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
    $script:userExitCode = 1
    $failure = $null
    try { $null = Invoke-DevConfigCleanupCommand -FilePath 'winget.exe' -Arguments @('uninstall', 'Git.Git') -Unelevated } catch { $failure = $_ }
    Assert ($failure -and (Runs 'user uninstall Git.Git').Count -eq 1 -and $script:sleeps -eq 0) "A user-scope winget that started and failed must not be run again: $($script:runs -join ' | ')"

    # Elevated as another account, user scope runs the checked App Installer copy, and it waits for the update the same way.
    Use-Update -StartsAfter 1
    $script:signedIn = $false
    try {
        $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
        $null = Invoke-DevConfigCleanupCommand -FilePath 'winget.exe' -Arguments @('uninstall', 'Git.Git', '--scope', 'user') -Unelevated 6>$null
        Assert ((Runs 'user *').Count -eq 0) "Nothing may run through the per-user task: $($script:runs -join ' | ')"
        Assert ((Runs '*1.30.320.0* uninstall Git.Git --scope user').Count -eq 1) "The removal must run once, on the new winget.exe: $($script:runs -join ' | ')"
    } finally {
        $script:signedIn = $true
    }
}

Check 'After a wait runs out, later calls fail at once until winget.exe starts again' {
    Use-Update -StartsAfter 1 -NeverReturns
    $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
    foreach ($id in 'A.One', 'B.Two') {
        try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', $id) 6>$null } catch { Write-Verbose $_.Exception.Message }
    }
    Assert ($script:sleeps -eq 120) "Only the first call may wait, not $($script:sleeps) seconds."
    $script:neverReturns = $false
    $result = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'C.Three') 6>$null
    Assert ($result.ExitCode -eq 0 -and (Runs '*1.30.320.0* uninstall C.Three').Count -eq 1) "A winget.exe that's back must run: $($script:runs -join ' | ')"
    $script:neverReturns = $true
    $script:lookups = 0
    $script:sleeps = 0
    try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'D.Four') 6>$null } catch { Write-Verbose $_.Exception.Message }
    Assert ($script:sleeps -eq 120) "Once winget.exe started again, the next failure must wait again, not $($script:sleeps) seconds."

    # The user's side reports through a task the user controls; its wait running out must not stop the elevated side's.
    Use-Update -StartsAfter 1 -NeverReturns
    $null = Invoke-DevConfigWinGetExe -Arguments @('--version')
    $script:userGoneFor = 1000
    try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'U.One') -Unelevated 6>$null } catch { Write-Verbose $_.Exception.Message }
    Assert ($script:sleeps -eq 120) "The user-side call must wait, not $($script:sleeps) seconds."
    $script:sleeps = 0
    try { $null = Invoke-DevConfigWinGetExe -Arguments @('uninstall', 'M.One') 6>$null } catch { Write-Verbose $_.Exception.Message }
    Assert ($script:sleeps -eq 120) "The elevated call must still wait after the user side's ran out, not $($script:sleeps) seconds."
}

Check 'Only a refusal to start the program counts as a launch failure, not the same Windows code from later' {
    $refused = [Management.Automation.ApplicationFailedException]::new('Access is denied', [ComponentModel.Win32Exception]::new(5))
    Assert (Test-DevConfigLaunchFailure -Exception $refused) 'A refused launch must count.'
    Assert (-not (Test-DevConfigLaunchFailure -Exception ([ComponentModel.Win32Exception]::new(5)))) 'A bare Win32 error from after the start must not count.'
    Assert (-not (Test-DevConfigLaunchFailure -Exception ([InvalidOperationException]::new('read', [ComponentModel.Win32Exception]::new(2))))) 'A Win32 error inside another error must not count.'
}

Check 'The wait counts the time its tries take, and no try runs past the limit' {
    Use-Update -StartsAfter 1 -NeverReturns
    $Script:DevConfigWinGetStarted = $true
    $script:probeTimeouts = @()
    function Invoke-DevConfigWinGetOnce {
        param($Arguments, $TimeoutSeconds, [switch] $Unelevated)
        $script:probeTimeouts += $TimeoutSeconds
        [Threading.Thread]::Sleep(1500)
        throw [Management.Automation.CommandNotFoundException]::new('gone')
    }
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $back = Wait-DevConfigWinGet -Reason 'test' -TimeoutSeconds 4 -PollSeconds 1 6>$null
        Assert (-not $back) 'winget.exe never came back.'
        Assert ($timer.Elapsed.TotalSeconds -lt 5.5) "The wait took $([int]$timer.Elapsed.TotalSeconds) seconds."
        Assert ($script:probeTimeouts.Count -ge 1 -and @($script:probeTimeouts | Where-Object { $_ -gt 3 }).Count -eq 0) "A try may not outlast the limit: $($script:probeTimeouts -join ', ')"
    } finally {
        Remove-Item Function:\Invoke-DevConfigWinGetOnce
    }
}

Check 'The read-back and the winget.exe fallback go straight to their time-limited command on first use' {
    Use-Update -StartsAfter 99
    Assert ((Test-DevConfigWinGetReadBack -Operation Install -Id 'Git.Git') -eq $true) 'The read-back must answer.'
    $Script:DevConfigWinGetStarted = $false
    $Script:DevConfigWinGetModuleTimeoutSeconds = 600
    $result = Invoke-DevConfigWinGetCliFallback -Operation Install -Id 'Git.Git' -Reason 'timed out.' 6>$null
    Assert ($result.Succeeded()) 'The fallback must install.'
    Assert ((Runs '* --version').Count -eq 0) "Nothing may run without a time limit first: $($script:runs -join ' | ')"
    Assert (@($script:timeouts | Where-Object { $_ -le 0 }).Count -eq 0) "Every run must have a time limit: $($script:timeouts -join ', ')"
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
