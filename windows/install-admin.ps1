<#
  The Chocolatey part of the dotfiles install: system-wide installs that need
  admin rights. install.ps1 runs it once through UAC (it works with a
  separate admin account). It also runs on its own from an elevated PowerShell:

    powershell -ExecutionPolicy Bypass -File .\windows\install-admin.ps1 [-Apps] [-RemoveExtras] [-RemoveOptional] [-DisableServices]
    powershell -ExecutionPolicy Bypass -File .\windows\install-admin.ps1 -RestoreServices

  Installs Chocolatey if missing, then installs or upgrades the packages, puts
  Notepad++ in Notepad's place when notepadplusplus is one of them, and installs
  the PSWindowsUpdate module for all users. Safe to run again.
#>
[CmdletBinding()]
param(
    # Also install the optional apps.
    [switch]$Apps,
    # Stop provisioning the Windows extras from the Remove list for new users.
    [switch]$RemoveExtras,
    # The same for RemoveOptional, plus no Bing results in Start search for everyone.
    [switch]$RemoveOptional,
    # Disable the DisableServices list, recording each start type first.
    [switch]$DisableServices,
    # Put the recorded start types back, then stop.
    [switch]$RestoreServices,
    # Append all output to this log (install.ps1 passes its own); console otherwise.
    [string]$Log,
    # Icons the installers put on the Public desktop during this run move here
    # (install.ps1 passes the user's Desktop\Applications); empty leaves them.
    [string]$ShortcutFolder
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$packageConfig = & (Join-Path $PSScriptRoot 'read-packages.ps1')
$systemPackages = @($packageConfig.ChocolateySystem)
$appPackages = @($packageConfig.ChocolateyApps)

function Add-LogLine([string]$Text) {
    if ($Log) { Add-Content -LiteralPath $Log -Value $Text -Encoding UTF8 } else { Write-Output $Text }
}

# Streams a block's output to the console and log; returns the exit code. A native
# command fails by its exit code (its stderr lines are only logged); a cmdlet
# fails by throwing or by writing an error record.
function Invoke-Logged([scriptblock]$Block) {
    $global:LASTEXITCODE = 0
    $script:cmdletFailed = $false
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Block *>&1 | ForEach-Object {
            if ($_ -is [Management.Automation.ErrorRecord] -and $_.FullyQualifiedErrorId -notlike 'NativeCommandError*') {
                $script:cmdletFailed = $true
            }
            if ($Log) { $_ | Out-File -LiteralPath $Log -Append -Encoding utf8 }
            $_ | Out-Host
        }
        $code = $LASTEXITCODE
    } catch {
        Add-LogLine ($_ | Out-String)
        if ($Log) { $_ | Out-Host }
        $code = 1
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($code -eq 0 -and $script:cmdletFailed) { $code = 1 }
    return $code
}

function Stop-Admin([string]$Text) {
    Add-LogLine "ERROR: $Text"
    exit 1
}

Add-LogLine ''
Add-LogLine "--- install-admin.ps1 as $env:USERDOMAIN\$env:USERNAME ---"

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Admin 'install-admin.ps1 needs an elevated PowerShell (Run as administrator).'
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$done = @()

$publicDesktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
function Get-Shortcuts {
    if (-not $publicDesktop -or -not (Test-Path -LiteralPath $publicDesktop)) { return }
    Get-ChildItem -LiteralPath $publicDesktop -File -ErrorAction SilentlyContinue |
        Where-Object { @('.lnk', '.url') -contains $_.Extension.ToLowerInvariant() } |
        ForEach-Object { $_.Name }
}
$shortcutsBefore = @(Get-Shortcuts)

$choco = Join-Path $env:ProgramData 'chocolatey\bin\choco.exe'
if (-not (Test-Path $choco)) {
    # Chocolatey's own installer, saved to a file and run from there.
    $installer = Join-Path $env:TEMP "chocolatey-install-$PID.ps1"
    $code = Invoke-Logged { Invoke-WebRequest -Uri 'https://community.chocolatey.org/install.ps1' -OutFile $installer -UseBasicParsing -ErrorAction Stop }
    if ($code -ne 0) { Stop-Admin 'Could not download the Chocolatey installer.' }
    $code = Invoke-Logged { & $installer }
    Remove-Item -LiteralPath $installer -ErrorAction SilentlyContinue
    if ($code -ne 0 -or -not (Test-Path $choco)) { Stop-Admin 'The Chocolatey installer failed.' }
    $done += 'Chocolatey'
}

# Start types before step 9 changed them, one service=StartType per line.
$serviceRecord = Join-Path $env:ProgramData 'dotfiles\services-before.txt'
$recorded = [ordered]@{}
if (Test-Path -LiteralPath $serviceRecord) {
    foreach ($line in Get-Content -LiteralPath $serviceRecord) {
        if ($line -match '^([^=]+)=(Automatic|Manual|Disabled)$') { $recorded[$Matches[1]] = $Matches[2] }
    }
}
if ($RestoreServices) {
    foreach ($name in @($recorded.Keys)) {
        if (-not (Get-Service -Name $name -ErrorAction SilentlyContinue)) { continue }
        $code = Invoke-Logged { Set-Service -Name $name -StartupType $recorded[$name] -ErrorAction Stop }
        if ($code -ne 0) { Stop-Admin "Could not restore $name." }
        if ($recorded[$name] -eq 'Automatic') { Start-Service -Name $name -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $serviceRecord -ErrorAction SilentlyContinue
    Add-LogLine "RESULT: restored $(@($recorded.Keys) -join ' ')"
    exit 0
}

# Before the packages, so a failing package can't skip it. Users who already have
# these apps keep them; install.ps1 removes them per user.
if ($RemoveExtras -or $RemoveOptional) {
    $names = @()
    if ($RemoveExtras) { $names += @($packageConfig.Remove) }
    if ($RemoveOptional) { $names += @($packageConfig.RemoveOptional) }
    $names = @($names | Where-Object { $_ -ne 'OneDrive' })
    $provisioned = @(Get-AppxProvisionedPackage -Online | Where-Object { $names -contains $_.DisplayName })
    $deprovisioned = 0
    foreach ($package in $provisioned) {
        $code = Invoke-Logged { Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null }
        if ($code -eq 0) { $deprovisioned++ } else { Add-LogLine "Could not stop provisioning $($package.DisplayName)." }
    }
    if ($deprovisioned -gt 0) { $done += "$deprovisioned Windows extras no longer provisioned for new users" }
}
if ($RemoveOptional) {
    # Start search without Bing web results, for every user (Windows 11 reads only the policy).
    $policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Explorer'
    if (-not (Test-Path $policy)) { New-Item -Path $policy -Force | Out-Null }
    if ((Get-ItemProperty -Path $policy -Name DisableSearchBoxSuggestions -ErrorAction SilentlyContinue).DisableSearchBoxSuggestions -ne 1) {
        New-ItemProperty -Path $policy -Name DisableSearchBoxSuggestions -Value 1 -PropertyType DWord -Force | Out-Null
        $done += 'no Bing results in Start search'
    }
}

if ($DisableServices) {
    $disabled = @()
    foreach ($name in @($packageConfig.DisableServices)) {
        $service = Get-CimInstance -ClassName Win32_Service -Filter "Name='$name'" -ErrorAction SilentlyContinue
        if (-not $service -or $service.StartMode -eq 'Disabled') { continue }
        # The first recorded start type wins, so a second run keeps the original.
        if (-not $recorded.Contains($name)) { $recorded[$name] = if ($service.StartMode -eq 'Auto') { 'Automatic' } else { 'Manual' } }
        New-Item -ItemType Directory -Path (Split-Path -Parent $serviceRecord) -Force | Out-Null
        Set-Content -LiteralPath $serviceRecord -Value @($recorded.Keys | ForEach-Object { "$_=$($recorded[$_])" }) -Encoding UTF8
        $code = Invoke-Logged {
            Stop-Service -Name $name -Force -ErrorAction SilentlyContinue
            Set-Service -Name $name -StartupType Disabled -ErrorAction Stop
        }
        if ($code -eq 0) { $disabled += $name } else { Add-LogLine "Could not disable $name." }
    }
    if ($disabled.Count -gt 0) { $done += "disabled $($disabled -join ' ')" }
}

$packages = $systemPackages
if ($Apps) { $packages += $appPackages }
# upgrade installs what's missing and updates what's outdated.
$code = 0
if ($packages.Count -gt 0) { $code = Invoke-Logged { & $choco upgrade $packages -y } }
# 1641 and 3010: done, a reboot is needed.
if (@(0, 1641, 3010) -notcontains $code) { Stop-Admin "choco upgrade failed (exit $code)." }
if ($Log) {
    $counted = Select-String -LiteralPath $Log -Pattern 'Chocolatey upgraded (\d+)/(\d+) packages' | Select-Object -Last 1
    if ($counted -and $counted.Matches[0].Groups[1].Value -ne '0') {
        $done += "$($counted.Matches[0].Groups[1].Value) of $($counted.Matches[0].Groups[2].Value) packages installed or upgraded"
    }
}
if ($code -ne 0) { $done += 'reboot needed' }

# Notepad++ in Notepad's place, only once Notepad++ is installed, so a machine is
# never left without an editor. The Store Notepad goes for every user. The old
# notepad.exe stays as a stub: Image File Execution Options sends every start of
# it (notepad, .txt files, Edit on a .bat, programs) to Notepad++. To undo: delete
# the Debugger value below and install Windows Notepad from the Store.
$notepadPlus = Join-Path $env:ProgramFiles 'Notepad++\notepad++.exe'
if ($packages -contains 'notepadplusplus' -and (Test-Path -LiteralPath $notepadPlus)) {
    $storeNotepad = 'Microsoft.WindowsNotepad'
    $removed = $false
    foreach ($package in @(Get-AppxPackage -AllUsers -Name $storeNotepad -ErrorAction SilentlyContinue)) {
        $code = Invoke-Logged { Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop }
        if ($code -eq 0) { $removed = $true } else { Add-LogLine 'Could not remove the Store Notepad.' }
    }
    foreach ($package in @(Get-AppxProvisionedPackage -Online | Where-Object { $_.DisplayName -eq $storeNotepad })) {
        $code = Invoke-Logged { Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop | Out-Null }
        if ($code -eq 0) { $removed = $true } else { Add-LogLine 'Could not stop provisioning the Store Notepad.' }
    }
    if ($removed) { $done += 'Store Notepad removed' }

    # Newer Windows installs the old notepad.exe as an optional feature, Notepad (system).
    if (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'notepad.exe'))) {
        $feature = Get-WindowsCapability -Online | Where-Object { $_.Name -like 'Microsoft.Windows.Notepad*' -and $_.State -ne 'Installed' } | Select-Object -First 1
        if ($feature) {
            $code = Invoke-Logged { Add-WindowsCapability -Online -Name $feature.Name -ErrorAction Stop | Out-Null }
            if ($code -ne 0) { Add-LogLine 'Could not add Notepad (system); notepad.exe is missing, so only Notepad++ itself opens it.' }
        }
    }

    $ifeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\notepad.exe'
    if (-not (Test-Path $ifeo)) { New-Item -Path $ifeo -Force | Out-Null }
    # The Store Notepad redirects notepad.exe through filter subkeys (UseFilter);
    # left behind, they would win over the Debugger value.
    if ($null -ne (Get-ItemProperty -Path $ifeo -Name UseFilter -ErrorAction SilentlyContinue)) {
        Remove-ItemProperty -Path $ifeo -Name UseFilter -Force
        Get-ChildItem -Path $ifeo | Remove-Item -Recurse -Force
    }
    $debugger = '"{0}" -notepadStyleCmdline -z' -f $notepadPlus
    if ((Get-ItemProperty -Path $ifeo -Name Debugger -ErrorAction SilentlyContinue).Debugger -ne $debugger) {
        New-ItemProperty -Path $ifeo -Name Debugger -Value $debugger -PropertyType String -Force | Out-Null
        $done += 'notepad.exe opens Notepad++'
    }
    # Windows 11 hides notepad.exe from Open with; with the redirect it is Notepad++ there.
    $openWith = 'HKLM:\SOFTWARE\Classes\Applications\notepad.exe'
    if ($null -ne (Get-ItemProperty -Path $openWith -Name NoOpenWith -ErrorAction SilentlyContinue)) {
        Remove-ItemProperty -Path $openWith -Name NoOpenWith -Force
    }
}

if (-not (Get-Module -ListAvailable -Name PSWindowsUpdate)) {
    $code = Invoke-Logged {
        Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Scope AllUsers -Force -ErrorAction Stop | Out-Null
        Install-Module -Name PSWindowsUpdate -Scope AllUsers -Force -ErrorAction Stop
    }
    if ($code -ne 0) { Stop-Admin 'Installing the PSWindowsUpdate module failed.' }
    $done += 'PSWindowsUpdate'
}

if ($ShortcutFolder) {
    $newShortcuts = @(Get-Shortcuts | Where-Object { $shortcutsBefore -notcontains $_ })
    if ($newShortcuts.Count -gt 0) {
        New-Item -ItemType Directory -Path $ShortcutFolder -Force | Out-Null
        $moved = 0
        foreach ($name in $newShortcuts) {
            # A newer copy of the same icon replaces the one already in the folder.
            $code = Invoke-Logged { Move-Item -LiteralPath (Join-Path $publicDesktop $name) -Destination (Join-Path $ShortcutFolder $name) -Force -ErrorAction Stop }
            if ($code -eq 0) { $moved++ } else { Add-LogLine "Could not move the desktop icon $name." }
        }
        if ($moved -gt 0) { $done += "$moved desktop icons moved to Applications" }
    }
}

if ($done.Count -eq 0) { Add-LogLine 'RESULT: all installed, up to date' } else { Add-LogLine "RESULT: $($done -join ', ')" }
exit 0
