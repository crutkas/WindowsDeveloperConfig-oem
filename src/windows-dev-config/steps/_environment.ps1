<#
.SYNOPSIS
  Shared helpers for PATH refresh, TLS, native process execution, and UTF-8 text I/O.
#>

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Get-DevConfigPathValue {
    param(
        [Parameter(Mandatory)] [ValidateSet('Machine', 'User')] [string] $Scope
    )
    return [Environment]::GetEnvironmentVariable('Path', $Scope)
}

# dev-config.ps1 sets $Script:DevConfigMachinePathOnly. Elevated for the signed-in user, it then searches only machine
# PATH folders that only administrators can change, because anything found elsewhere would run as administrator.
# WinGet comes first from the App Installer package; per-user tools run as the user (Invoke-DevConfigUserTool).
# Elevated as SYSTEM or another administrator, that account's own user PATH stays, since the signed-in user can't change it.
function Update-DevConfigSessionPath {
    $machinePath = Get-DevConfigPathValue -Scope Machine
    $userPath    = Get-DevConfigPathValue -Scope User
    if ((Test-Path Variable:Script:DevConfigMachinePathOnly) -and $Script:DevConfigMachinePathOnly -and (Test-DevConfigIsAdmin)) {
        # Trim first: the checks below must not find commands in user folders.
        $machinePath = (@(([string]$machinePath) -split ';' | Where-Object {
            -not [string]::IsNullOrWhiteSpace($_) -and (Test-DevConfigAdminOnlyDirectory -Path $_)
        })) -join ';'
        $env:Path = $machinePath
        if (Test-DevConfigRunsForSignedInUser) {
            $userPath = $null
        }
        $winget = Get-DevConfigSystemToolPath -Name 'winget.exe'
        if ($winget) {
            $machinePath = [IO.Path]::GetDirectoryName($winget) + ';' + $machinePath
        }
    }
    # A missing per-user PATH is normal, so empty values are filtered before joining.
    $env:Path    = (@($machinePath, $userPath) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ';'
}
# Reads the raw user PATH so %VAR% entries and the value kind survive a rewrite.
function Get-DevConfigUserPathValue {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
    if (-not $key) {
        return [pscustomobject]@{ Value = ''; Kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
    }
    try {
        if ($null -eq $key.GetValue('Path')) {
            return [pscustomobject]@{ Value = ''; Kind = [Microsoft.Win32.RegistryValueKind]::ExpandString }
        }
        return [pscustomobject]@{
            Value = [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            Kind  = $key.GetValueKind('Path')
        }
    } finally {
        $key.Dispose()
    }
}

function Test-DevConfigUserPathEntry {
    param(
        [Parameter(Mandatory)] [string] $Directory
    )
    $target = $Directory.TrimEnd('\')
    $current = Get-DevConfigUserPathValue
    # Windows expands %VAR% entries only in a REG_EXPAND_SZ PATH; a REG_SZ PATH keeps them literal.
    $expand = $current.Kind -eq [Microsoft.Win32.RegistryValueKind]::ExpandString
    foreach ($entry in ($current.Value -split ';')) {
        if (-not $entry) { continue }
        $resolved = if ($expand) { [Environment]::ExpandEnvironmentVariables($entry) } else { $entry }
        if ($resolved.TrimEnd('\') -eq $target) {
            return $true
        }
    }
    return $false
}

function Add-DevConfigUserPathEntry {
    param(
        [Parameter(Mandatory)] [string] $Directory
    )
    if (Test-DevConfigUserPathEntry -Directory $Directory) {
        return
    }
    $current = Get-DevConfigUserPathValue
    if ($current.Kind -notin @([Microsoft.Win32.RegistryValueKind]::String, [Microsoft.Win32.RegistryValueKind]::ExpandString)) {
        throw "The user PATH is stored as $($current.Kind), not a string, so $Directory was not added. Add it to PATH manually."
    }
    $entries = @($current.Value -split ';' | Where-Object { $_ }) + $Directory
    $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
    try {
        $key.SetValue('Path', ($entries -join ';'), $current.Kind)
    } finally {
        $key.Dispose()
    }

    # Explorer only rereads the environment for new processes after this broadcast.
    if (-not ('DevConfigEnvironmentBroadcast' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class DevConfigEnvironmentBroadcast
{
    [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern IntPtr SendMessageTimeout(
        IntPtr hWnd, uint msg, UIntPtr wParam, string lParam, uint flags, uint timeout, out UIntPtr result);
}
'@
    }
    $result = [UIntPtr]::Zero
    # HWND_BROADCAST, WM_SETTINGCHANGE, SMTO_ABORTIFHUNG
    [void][DevConfigEnvironmentBroadcast]::SendMessageTimeout([IntPtr]0xffff, 0x1A, [UIntPtr]::Zero, 'Environment', 2, 5000, [ref]$result)
}

# PowerShell 7 puts the user's Documents module folder back on PSModulePath whenever a runspace opens (PackageManagement,
# [PowerShell]::Create()), so elevated setup resets it after each and before every phase. .NET calls only.
function Reset-DevConfigModulePath {
    $env:PSModulePath = [string]::Join(';', [string[]]@(
        [IO.Path]::Combine($PSHOME, 'Modules')
        if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
        [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
        [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
    ))
}

# Normalize native failures to exit codes so callers are not tied to shell-specific error behavior.
function Invoke-DevConfigNativeCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [ValidateRange(0, 86400)] [int] $TimeoutSeconds = 0
    )
    $invoke = {
        param($FilePath, $Arguments)
        # A new runspace starts with the user's module folder again; reset it before any cmdlet runs.
        $env:PSModulePath = [string]::Join(';', [string[]]@(
            [IO.Path]::Combine($PSHOME, 'Modules')
            if ($PSVersionTable.PSEdition -eq 'Core') { [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'PowerShell', 'Modules') }
            [IO.Path]::Combine([Environment]::GetFolderPath('ProgramFiles'), 'WindowsPowerShell', 'Modules')
            [IO.Path]::Combine([Environment]::GetFolderPath('System'), 'WindowsPowerShell', 'v1.0', 'Modules')
        ))
        $ErrorActionPreference = 'Continue'
        $PSNativeCommandUseErrorActionPreference = $false
        $previousExitCode = if (Test-Path Variable:global:LASTEXITCODE) { $global:LASTEXITCODE } else { $null }
        Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
        try {
            $output = & $FilePath @Arguments 2>&1 | Out-String
            if (-not (Test-Path Variable:global:LASTEXITCODE)) {
                throw "Native command '$FilePath' did not launch successfully."
            }
            [pscustomobject]@{ ExitCode = $global:LASTEXITCODE; Output = $output }
        } finally {
            if ($null -ne $previousExitCode) {
                $global:LASTEXITCODE = $previousExitCode
            } else {
                Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }
    if ($TimeoutSeconds -eq 0) {
        return & $invoke $FilePath $Arguments
    }

    $pipeline = [PowerShell]::Create().AddScript($invoke.ToString()).AddArgument($FilePath).AddArgument($Arguments)
    try {
        $pending = $pipeline.BeginInvoke()
        $timer = [Diagnostics.Stopwatch]::StartNew()
        $nextProgress = 60
        while (-not $pending.IsCompleted) {
            if ($timer.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                $pipeline.Stop()
                throw [TimeoutException]::new("The command timed out and was stopped: $FilePath $($Arguments -join ' ').")
            }
            if ($timer.Elapsed.TotalSeconds -ge $nextProgress) {
                Write-Host "  still working -- $([int]$timer.Elapsed.TotalMinutes)m so far" -ForegroundColor DarkGray
                $nextProgress += 60
            }
            Start-Sleep -Milliseconds 500
        }
        $result = $pipeline.EndInvoke($pending)
        # A command that cannot start fails inside the runspace, not here; surface it like the in-process path does.
        if ($pipeline.Streams.Error.Count -gt 0) {
            throw $pipeline.Streams.Error[0].Exception
        }
        return $result
    } finally {
        Reset-DevConfigModulePath
        $pipeline.Dispose()
    }
}

# The winget.exe to run now, or $null. Elevated it comes only from Microsoft's App Installer package in a folder only
# administrators can change, never from PATH, checked on every call: App Installer can update itself during a run,
# which replaces the versioned folder PATH still names.
function Resolve-DevConfigWinGetPath {
    if (Test-DevConfigIsAdmin) {
        $candidate = Get-DevConfigSystemToolPath -Name 'winget.exe'
        if ($candidate -and (Test-DevConfigAdminOnlyDirectory -Path ([IO.Path]::GetDirectoryName($candidate)))) {
            return $candidate
        }
        return $null
    }
    $command = Get-Command -Name 'winget.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) { return $command.Source }
    return $null
}

# Once winget.exe has started in this run, a later failure to start means App Installer is mid-update, not missing.
function Test-DevConfigWinGetStartedBefore {
    return (Test-Path Variable:Script:DevConfigWinGetStarted) -and $Script:DevConfigWinGetStarted
}

# Whether a command never started, as opposed to starting and failing: it wasn't found, or Windows refused to create the
# process (file or path not found, access denied, or an app alias whose package is gone), which PowerShell wraps in
# ApplicationFailedException. Only then is it safe to run it again.
function Test-DevConfigLaunchFailure {
    param(
        [Parameter(Mandatory)] [Exception] $Exception
    )
    $launching = $false
    for ($e = $Exception; $null -ne $e; $e = $e.InnerException) {
        if ($e -is [TimeoutException]) { return $false }
        if ($e -is [Management.Automation.CommandNotFoundException]) { return $true }
        # Only Windows' own refusal to start the program; the same codes from anything after the start don't count.
        if ($e -is [Management.Automation.ApplicationFailedException]) { $launching = $true }
        if ($launching -and $e -is [ComponentModel.Win32Exception] -and $e.NativeErrorCode -in @(2, 3, 5, 1920)) { return $true }
    }
    return $false
}

# One try at winget.exe: as the signed-in user from their own PATH when this run is elevated for them, otherwise from the
# path Resolve-DevConfigWinGetPath checks. When it doesn't start, the error is one Test-DevConfigLaunchFailure recognizes.
function Invoke-DevConfigWinGetOnce {
    param(
        [string[]] $Arguments = @(),
        [ValidateRange(0, 86400)] [int] $TimeoutSeconds = 0,
        [switch] $Unelevated
    )
    # Another account elevated (SYSTEM, or a different administrator) has no lower-rights user to run it as, and its
    # elevated PATH may still name the App Installer folder from before an update.
    if ($Unelevated -and (Test-DevConfigIsAdmin) -and (Test-DevConfigRunsForSignedInUser)) {
        $result = Invoke-DevConfigUserTool -Name 'winget.exe' -Arguments $Arguments -TimeoutSeconds $(if ($TimeoutSeconds -gt 0) { $TimeoutSeconds } else { 900 })
        # The per-user task's code for a tool that never started (Get-DevConfigUnelevatedScript); winget's own are HRESULTs.
        if ($result.ExitCode -eq 9009) {
            throw [Management.Automation.CommandNotFoundException]::new("winget.exe could not start for the signed-in user: $(([string]$result.Output).Trim())")
        }
        return $result
    }
    $path = Resolve-DevConfigWinGetPath
    if (-not $path) {
        throw [Management.Automation.CommandNotFoundException]::new('winget.exe was not found. Install or repair App Installer from the Microsoft Store, then run setup again.')
    }
    return Invoke-DevConfigNativeCommand -FilePath $path -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
}

# Waits for App Installer to finish replacing winget.exe, trying winget --version, which changes nothing, every few
# seconds. True once it starts; false after about $TimeoutSeconds, tries included. One-second sleeps let a cancelled run
# stop it promptly; they're counted as well as timed, so the limit holds even where sleeping takes no time.
function Wait-DevConfigWinGet {
    param(
        [Parameter(Mandatory)] [string] $Reason,
        [ValidateRange(1, 3600)] [int] $TimeoutSeconds = 120,
        [ValidateRange(1, 60)] [int] $PollSeconds = 5,
        [switch] $Unelevated
    )
    Write-Host "  winget.exe could not start ($Reason). App Installer may be updating; waiting up to $TimeoutSeconds seconds for it." -ForegroundColor Yellow
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $slept = 0
    $nextNote = 30
    while ($true) {
        for ($i = 0; $i -lt $PollSeconds -and [Math]::Max($slept, $timer.Elapsed.TotalSeconds) -lt $TimeoutSeconds; $i++) {
            Start-Sleep -Seconds 1
            $slept++
        }
        $remaining = [int][Math]::Floor($TimeoutSeconds - [Math]::Max($slept, $timer.Elapsed.TotalSeconds))
        if ($remaining -lt 1) { break }
        $started = $true
        try {
            $null = Invoke-DevConfigWinGetOnce -Arguments @('--version') -TimeoutSeconds ([Math]::Min(30, $remaining)) -Unelevated:$Unelevated
        } catch {
            $started = -not (Test-DevConfigLaunchFailure -Exception $_.Exception)
        }
        $waited = [int][Math]::Max($slept, $timer.Elapsed.TotalSeconds)
        if ($started) {
            Write-Host "  winget.exe starts again after about $waited seconds." -ForegroundColor DarkGray
            return $true
        }
        if ($waited -ge $nextNote -and $waited -lt $TimeoutSeconds) {
            Write-Host "  still waiting for winget.exe -- ${waited}s so far" -ForegroundColor DarkGray
            while ($nextNote -le $waited) { $nextNote += 30 }
        }
    }
    Write-Host "  winget.exe still could not start after $TimeoutSeconds seconds." -ForegroundColor Yellow
    return $false
}

# Runs winget.exe and returns its exit code and output. If it can't start after it has started earlier in this run, it
# waits for App Installer and tries once more. A winget.exe that started is never run again. Once a wait runs out,
# later calls fail at once, without waiting, until winget.exe starts again.
function Invoke-DevConfigWinGetExe {
    param(
        [string[]] $Arguments = @(),
        [ValidateRange(0, 86400)] [int] $TimeoutSeconds = 0,
        [ValidateRange(1, 3600)] [int] $WaitSeconds = 120,
        [switch] $Unelevated
    )
    $attempt = @{ Arguments = $Arguments; TimeoutSeconds = $TimeoutSeconds; Unelevated = $Unelevated }
    # The user's side reports through a task the user controls, so a wait it runs out doesn't stop the elevated side's.
    $expiredName = if ($Unelevated) { 'DevConfigWinGetUserWaitExpired' } else { 'DevConfigWinGetWaitExpired' }
    $failure = $null
    try {
        $result = Invoke-DevConfigWinGetOnce @attempt
        $Script:DevConfigWinGetStarted = $true
        Set-Variable -Name $expiredName -Scope Script -Value $false
        return $result
    } catch {
        if (-not (Test-DevConfigLaunchFailure -Exception $_.Exception)) {
            $Script:DevConfigWinGetStarted = $true
            throw
        }
        $failure = $_.Exception
    }
    $expired = [bool](Get-Variable -Name $expiredName -Scope Script -ValueOnly -ErrorAction SilentlyContinue)
    if ($expired -or -not (Test-DevConfigWinGetStartedBefore)) { throw $failure }
    if (-not (Wait-DevConfigWinGet -Reason $failure.Message.Split("`n")[0].Trim() -TimeoutSeconds $WaitSeconds -Unelevated:$Unelevated)) {
        Set-Variable -Name $expiredName -Scope Script -Value $true
        throw $failure
    }
    Write-Host "  Retrying: winget $($Arguments -join ' ')" -ForegroundColor DarkGray
    return Invoke-DevConfigWinGetOnce @attempt
}
function Invoke-DevConfigCleanupCommand {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [int[]] $SuccessCodes = @(0),
        [switch] $Unelevated,
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 900
    )
    # As the user, the name resolves through the user's own PATH, not the elevated one.
    $result = if ($FilePath -in @('winget', 'winget.exe')) {
        Invoke-DevConfigWinGetExe -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds -Unelevated:$Unelevated
    } elseif ($Unelevated) {
        Invoke-DevConfigUserTool -Name $FilePath -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    } else {
        $command = Get-Command $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1
        Invoke-DevConfigNativeCommand -FilePath $command.Source -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    }
    if ($null -eq $result.ExitCode -or $result.ExitCode -notin $SuccessCodes) {
        throw "$FilePath $($Arguments -join ' ') failed ($($result.ExitCode)): $(([string]$result.Output).Trim())"
    }
    return $result
}

# Some installers can wait indefinitely, so process waits are bounded and emit periodic progress.
function Invoke-DevConfigProcess {
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $Arguments = @(),
        [Parameter(Mandatory)] [int] $TimeoutSeconds,
        [switch] $NoNewWindow,
        [string] $RedirectStandardOutput,
        [string] $RedirectStandardError,
        [string] $RedirectStandardInput
    )
    # Start-Process can pick a same-named file from the current folder; Get-Command searches only PATH.
    if (-not [IO.Path]::IsPathRooted($FilePath)) {
        $FilePath = (Get-Command -Name $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    }
    $start = @{ FilePath = $FilePath; PassThru = $true }
    if ($Arguments.Count)         { $start.ArgumentList           = $Arguments }
    if ($NoNewWindow)             { $start.NoNewWindow            = $true }
    if ($RedirectStandardOutput)  { $start.RedirectStandardOutput = $RedirectStandardOutput }
    if ($RedirectStandardError)   { $start.RedirectStandardError  = $RedirectStandardError }
    if ($RedirectStandardInput)   { $start.RedirectStandardInput  = $RedirectStandardInput }

    $process   = Start-Process @start
    # Cache the process handle before exit so Windows PowerShell can still report ExitCode.
    try { $null = $process.Handle } catch { Write-Verbose "Could not hold a handle on $FilePath." }
    $startedAt = Get-Date
    $deadline  = $startedAt.AddSeconds($TimeoutSeconds)
    $nextBeat  = $startedAt.AddSeconds(60)
    while (-not $process.HasExited) {
        $now = Get-Date
        if ($now -ge $deadline) {
            try { $process.Kill() } catch { Write-Verbose "Could not stop $FilePath : $($_.Exception.Message)" }
            $minutes = [Math]::Round($TimeoutSeconds / 60)
            # TimeoutException lets retry logic distinguish a bounded wait from retryable install failures.
            throw [System.TimeoutException]::new("$FilePath did not finish within $minutes minutes, so it was stopped.")
        }
        if ($now -ge $nextBeat) {
            Write-Host "  still working -- $([int]($now - $startedAt).TotalMinutes)m so far" -ForegroundColor DarkGray
            $nextBeat = $now.AddSeconds(60)
        }
        Start-Sleep -Milliseconds 500
    }
    $process.WaitForExit()
    return $process.ExitCode
}

# TLS 1.2 is enabled once so downloads work on Windows PowerShell 5.1 defaults.
function Enable-DevConfigModernTls {
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
        Write-Verbose "Could not raise the TLS version: $($_.Exception.Message)"
    }
}

# ReadAllText preserves UTF-8 files without relying on Windows PowerShell 5.1 ANSI decoding.
function Read-DevConfigTextFile {
    param(
        [Parameter(Mandatory)] [string] $Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }
    return [System.IO.File]::ReadAllText($Path)
}

# Write through a UTF-8 no-BOM temp file to avoid truncation and edition-specific encoding behavior.
function Write-DevConfigTextFile {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $temp = "$Path.new"
    [System.IO.File]::WriteAllText($temp, $Content, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temp -Destination $Path -Force
}
