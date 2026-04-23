#Requires -Version 5.1
<#
.SYNOPSIS
    Multi-Account Switcher for Claude Code (Windows / PowerShell port).

.DESCRIPTION
    Port of ccswitch.sh for native Windows. Stores per-account credentials in
    Windows Credential Manager (target: "Claude Code-Account-<num>-<email>")
    and per-account configs in %USERPROFILE%\.claude-switch-backup\configs.

.EXAMPLE
    .\ccswitch.ps1 --add-account
    .\ccswitch.ps1 --list
    .\ccswitch.ps1 --switch
    .\ccswitch.ps1 --switch-to 2
    .\ccswitch.ps1 --switch-to user@example.com
    .\ccswitch.ps1 --remove-account user@example.com
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = '',

    [Parameter(Position = 1, ValueFromRemainingArguments = $true)]
    [string[]]$Rest
)

$ErrorActionPreference = 'Stop'

# -----------------------------------------------------------------------------
# Configuration
# -----------------------------------------------------------------------------
$script:BackupDir    = Join-Path $env:USERPROFILE '.claude-switch-backup'
$script:SequenceFile = Join-Path $script:BackupDir 'sequence.json'
$script:ClaudeCredTarget = 'Claude Code-credentials'

# -----------------------------------------------------------------------------
# Windows Credential Manager (P/Invoke)
# -----------------------------------------------------------------------------
if (-not ('CCSwitch.CredMan' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace CCSwitch {
    public class CredMan {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct CREDENTIAL {
            public UInt32 Flags;
            public UInt32 Type;
            public IntPtr TargetName;
            public IntPtr Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public UInt32 CredentialBlobSize;
            public IntPtr CredentialBlob;
            public UInt32 Persist;
            public UInt32 AttributeCount;
            public IntPtr Attributes;
            public IntPtr TargetAlias;
            public IntPtr UserName;
        }

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredReadW(string target, UInt32 type, UInt32 reservedFlag, out IntPtr credentialPtr);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredWriteW([In] ref CREDENTIAL userCredential, [In] UInt32 flags);

        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CredDeleteW(string target, UInt32 type, UInt32 reservedFlag);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool CredFree([In] IntPtr cred);

        private const UInt32 CRED_TYPE_GENERIC = 1;
        private const UInt32 CRED_PERSIST_LOCAL_MACHINE = 2;
        private const int ERROR_NOT_FOUND = 1168;

        public static string Read(string target) {
            IntPtr credPtr;
            if (!CredReadW(target, CRED_TYPE_GENERIC, 0, out credPtr)) {
                int err = Marshal.GetLastWin32Error();
                if (err == ERROR_NOT_FOUND) return null;
                throw new System.ComponentModel.Win32Exception(err);
            }
            try {
                CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(credPtr, typeof(CREDENTIAL));
                if (c.CredentialBlobSize == 0) return string.Empty;
                byte[] buf = new byte[c.CredentialBlobSize];
                Marshal.Copy(c.CredentialBlob, buf, 0, (int)c.CredentialBlobSize);
                // Claude Code / keytar stores secrets as UTF-16LE bytes.
                return Encoding.Unicode.GetString(buf);
            } finally {
                CredFree(credPtr);
            }
        }

        public static void Write(string target, string userName, string secret) {
            if (secret == null) secret = string.Empty;
            byte[] blob = Encoding.Unicode.GetBytes(secret);

            CREDENTIAL c = new CREDENTIAL();
            c.Type = CRED_TYPE_GENERIC;
            c.Persist = CRED_PERSIST_LOCAL_MACHINE;
            c.TargetName = Marshal.StringToCoTaskMemUni(target);
            c.UserName   = Marshal.StringToCoTaskMemUni(string.IsNullOrEmpty(userName) ? Environment.UserName : userName);
            c.CredentialBlobSize = (UInt32)blob.Length;
            c.CredentialBlob = Marshal.AllocCoTaskMem(blob.Length);
            Marshal.Copy(blob, 0, c.CredentialBlob, blob.Length);

            try {
                if (!CredWriteW(ref c, 0)) {
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                }
            } finally {
                Marshal.FreeCoTaskMem(c.TargetName);
                Marshal.FreeCoTaskMem(c.UserName);
                Marshal.FreeCoTaskMem(c.CredentialBlob);
            }
        }

        public static bool Delete(string target) {
            if (!CredDeleteW(target, CRED_TYPE_GENERIC, 0)) {
                int err = Marshal.GetLastWin32Error();
                if (err == ERROR_NOT_FOUND) return false;
                throw new System.ComponentModel.Win32Exception(err);
            }
            return true;
        }
    }
}
'@
}

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
function Get-UtcNow { (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

function Write-Err { param([string]$Message) Write-Host "Error: $Message" -ForegroundColor Red }

function ConvertTo-HashtableDeep {
    param([Parameter(ValueFromPipeline = $true)] $InputObject)
    process {
        if ($null -eq $InputObject) { return $null }
        if ($InputObject -is [string] -or $InputObject.GetType().IsPrimitive -or $InputObject -is [bool]) {
            return $InputObject
        }
        if ($InputObject -is [System.Collections.IList]) {
            $list = New-Object System.Collections.ArrayList
            foreach ($i in $InputObject) { [void]$list.Add((ConvertTo-HashtableDeep $i)) }
            return ,$list.ToArray()
        }
        if ($InputObject -is [psobject]) {
            $h = [ordered]@{}
            foreach ($p in $InputObject.PSObject.Properties) {
                $h[$p.Name] = ConvertTo-HashtableDeep $p.Value
            }
            return $h
        }
        return $InputObject
    }
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return $raw | ConvertFrom-Json | ConvertTo-HashtableDeep
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $json = $Object | ConvertTo-Json -Depth 100
    # Validate roundtrip
    try { $null = $json | ConvertFrom-Json } catch { throw "Generated invalid JSON for $Path" }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
    Protect-File -Path $Path
}

function Protect-File {
    # Windows equivalent of chmod 600: remove inheritance, grant only current user Full Control.
    param([string]$Path)
    try {
        $acl = New-Object System.Security.AccessControl.FileSecurity
        $acl.SetAccessRuleProtection($true, $false)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().User,
            'FullControl', 'Allow')
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $Path -AclObject $acl
    } catch {
        # Non-fatal: %USERPROFILE% is already user-restricted by default.
        Write-Verbose "Protect-File skipped for ${Path}: $_"
    }
}

function Test-EmailFormat {
    param([string]$Email)
    return $Email -match '^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$'
}

# -----------------------------------------------------------------------------
# Claude Code integration
# -----------------------------------------------------------------------------
function Get-ClaudeConfigPath {
    $primary  = Join-Path $env:USERPROFILE '.claude\.claude.json'
    $fallback = Join-Path $env:USERPROFILE '.claude.json'

    if (Test-Path -LiteralPath $primary) {
        try {
            $obj = Get-Content -LiteralPath $primary -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($obj.PSObject.Properties.Name -contains 'oauthAccount') { return $primary }
        } catch { }
    }
    return $fallback
}

function Get-CurrentAccountEmail {
    $path = Get-ClaudeConfigPath
    if (-not (Test-Path -LiteralPath $path)) { return 'none' }
    try {
        $obj = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch { return 'none' }
    if ($null -eq $obj.oauthAccount) { return 'none' }
    $email = $obj.oauthAccount.emailAddress
    if ([string]::IsNullOrEmpty($email)) { return 'none' }
    return $email
}

function Read-Credentials {
    return [CCSwitch.CredMan]::Read($script:ClaudeCredTarget)
}

function Write-Credentials {
    param([string]$Credentials)
    [CCSwitch.CredMan]::Write($script:ClaudeCredTarget, $env:USERNAME, $Credentials)
}

function Get-AccountCredTarget {
    param([string]$AccountNum, [string]$Email)
    return "Claude Code-Account-$AccountNum-$Email"
}

function Read-AccountCredentials {
    param([string]$AccountNum, [string]$Email)
    return [CCSwitch.CredMan]::Read((Get-AccountCredTarget $AccountNum $Email))
}

function Write-AccountCredentials {
    param([string]$AccountNum, [string]$Email, [string]$Credentials)
    [CCSwitch.CredMan]::Write((Get-AccountCredTarget $AccountNum $Email), $env:USERNAME, $Credentials)
}

function Remove-AccountCredentials {
    param([string]$AccountNum, [string]$Email)
    try { [void][CCSwitch.CredMan]::Delete((Get-AccountCredTarget $AccountNum $Email)) } catch { }
}

function Get-AccountConfigFile {
    param([string]$AccountNum, [string]$Email)
    return Join-Path $script:BackupDir "configs\.claude-config-$AccountNum-$Email.json"
}

function Read-AccountConfig {
    param([string]$AccountNum, [string]$Email)
    $f = Get-AccountConfigFile $AccountNum $Email
    if (Test-Path -LiteralPath $f) { return Get-Content -LiteralPath $f -Raw -Encoding UTF8 }
    return $null
}

function Write-AccountConfig {
    param([string]$AccountNum, [string]$Email, [string]$ConfigJson)
    $f = Get-AccountConfigFile $AccountNum $Email
    $dir = Split-Path -Parent $f
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($f, $ConfigJson, [System.Text.UTF8Encoding]::new($false))
    Protect-File -Path $f
}

# -----------------------------------------------------------------------------
# Sequence file management
# -----------------------------------------------------------------------------
function Initialize-Directories {
    New-Item -ItemType Directory -Force -Path $script:BackupDir                     | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $script:BackupDir 'configs')     | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $script:BackupDir 'credentials') | Out-Null
}

function Initialize-SequenceFile {
    if (Test-Path -LiteralPath $script:SequenceFile) { return }
    $init = [ordered]@{
        activeAccountNumber = $null
        lastUpdated         = Get-UtcNow
        sequence            = @()
        accounts            = [ordered]@{}
    }
    Write-JsonFile -Path $script:SequenceFile -Object $init
}

function Get-Sequence { return Read-JsonFile -Path $script:SequenceFile }

function Save-Sequence {
    param($Seq)
    $Seq.lastUpdated = Get-UtcNow
    Write-JsonFile -Path $script:SequenceFile -Object $Seq
}

function Get-NextAccountNumber {
    param($Seq)
    if ($null -eq $Seq -or $Seq.accounts.Count -eq 0) { return 1 }
    $max = 0
    foreach ($k in $Seq.accounts.Keys) {
        $n = [int]$k
        if ($n -gt $max) { $max = $n }
    }
    return $max + 1
}

function Test-AccountExistsByEmail {
    param($Seq, [string]$Email)
    if ($null -eq $Seq) { return $false }
    foreach ($k in $Seq.accounts.Keys) {
        if ($Seq.accounts[$k].email -eq $Email) { return $true }
    }
    return $false
}

function Resolve-AccountNumber {
    # Returns account number string for a numeric-or-email identifier, or $null.
    param($Seq, [string]$Identifier)
    if ($Identifier -match '^\d+$') { return $Identifier }
    if ($null -eq $Seq) { return $null }
    foreach ($k in $Seq.accounts.Keys) {
        if ($Seq.accounts[$k].email -eq $Identifier) { return $k }
    }
    return $null
}

# -----------------------------------------------------------------------------
# Commands
# -----------------------------------------------------------------------------
function Invoke-AddAccount {
    Initialize-Directories
    Initialize-SequenceFile

    $currentEmail = Get-CurrentAccountEmail
    if ($currentEmail -eq 'none') {
        Write-Err 'No active Claude account found. Please log in first.'
        exit 1
    }

    $seq = Get-Sequence
    if (Test-AccountExistsByEmail $seq $currentEmail) {
        Write-Host "Account $currentEmail is already managed."
        return
    }

    $accountNum = [string](Get-NextAccountNumber $seq)

    $currentCreds = Read-Credentials
    if ([string]::IsNullOrEmpty($currentCreds)) {
        Write-Err 'No credentials found for current account'
        exit 1
    }
    $configPath   = Get-ClaudeConfigPath
    $currentConfig = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8

    $configObj = $currentConfig | ConvertFrom-Json
    $accountUuid = $configObj.oauthAccount.accountUuid

    Write-AccountCredentials $accountNum $currentEmail $currentCreds
    Write-AccountConfig      $accountNum $currentEmail $currentConfig

    $seq.accounts[$accountNum] = [ordered]@{
        email = $currentEmail
        uuid  = $accountUuid
        added = Get-UtcNow
    }
    $seq.sequence = @($seq.sequence) + [int]$accountNum
    $seq.activeAccountNumber = [int]$accountNum
    Save-Sequence $seq

    Write-Host "Added Account $accountNum: $currentEmail"
}

function Invoke-RemoveAccount {
    param([string[]]$Args)
    if (-not $Args -or $Args.Count -eq 0) {
        Write-Host "Usage: ccswitch.ps1 --remove-account <account_number|email>"
        exit 1
    }
    $identifier = $Args[0]

    if (-not (Test-Path -LiteralPath $script:SequenceFile)) {
        Write-Err 'No accounts are managed yet'
        exit 1
    }

    $seq = Get-Sequence

    if ($identifier -notmatch '^\d+$') {
        if (-not (Test-EmailFormat $identifier)) {
            Write-Err "Invalid email format: $identifier"
            exit 1
        }
    }

    $accountNum = Resolve-AccountNumber $seq $identifier
    if ([string]::IsNullOrEmpty($accountNum) -or -not $seq.accounts.Contains($accountNum)) {
        Write-Err "No account found matching: $identifier"
        exit 1
    }

    $email = $seq.accounts[$accountNum].email

    if ("$($seq.activeAccountNumber)" -eq $accountNum) {
        Write-Host "Warning: Account-$accountNum ($email) is currently active" -ForegroundColor Yellow
    }

    $confirm = Read-Host "Are you sure you want to permanently remove Account-$accountNum ($email)? [y/N]"
    if ($confirm -notin @('y', 'Y')) {
        Write-Host 'Cancelled'
        return
    }

    Remove-AccountCredentials $accountNum $email
    $cfgFile = Get-AccountConfigFile $accountNum $email
    if (Test-Path -LiteralPath $cfgFile) { Remove-Item -LiteralPath $cfgFile -Force }

    $seq.accounts.Remove($accountNum)
    $seq.sequence = @($seq.sequence | Where-Object { "$_" -ne $accountNum })
    Save-Sequence $seq

    Write-Host "Account-$accountNum ($email) has been removed"
}

function Invoke-FirstRunSetup {
    $currentEmail = Get-CurrentAccountEmail
    if ($currentEmail -eq 'none') {
        Write-Host 'No active Claude account found. Please log in first.'
        return $false
    }
    $resp = Read-Host "No managed accounts found. Add current account ($currentEmail) to managed list? [Y/n]"
    if ($resp -in @('n', 'N')) {
        Write-Host "Setup cancelled. You can run 'ccswitch.ps1 --add-account' later."
        return $false
    }
    Invoke-AddAccount
    return $true
}

function Invoke-List {
    if (-not (Test-Path -LiteralPath $script:SequenceFile)) {
        Write-Host 'No accounts are managed yet.'
        [void](Invoke-FirstRunSetup)
        return
    }

    $seq = Get-Sequence
    $currentEmail = Get-CurrentAccountEmail
    $activeNum = $null
    if ($currentEmail -ne 'none') {
        foreach ($k in $seq.accounts.Keys) {
            if ($seq.accounts[$k].email -eq $currentEmail) { $activeNum = $k; break }
        }
    }

    Write-Host 'Accounts:'
    foreach ($n in $seq.sequence) {
        $key = "$n"
        if (-not $seq.accounts.Contains($key)) { continue }
        $suffix = if ($key -eq $activeNum) { ' (active)' } else { '' }
        Write-Host ("  {0}: {1}{2}" -f $key, $seq.accounts[$key].email, $suffix)
    }
}

function Invoke-Switch {
    if (-not (Test-Path -LiteralPath $script:SequenceFile)) {
        Write-Err 'No accounts are managed yet'
        exit 1
    }
    $currentEmail = Get-CurrentAccountEmail
    if ($currentEmail -eq 'none') {
        Write-Err 'No active Claude account found'
        exit 1
    }
    $seq = Get-Sequence
    if (-not (Test-AccountExistsByEmail $seq $currentEmail)) {
        Write-Host "Notice: Active account '$currentEmail' was not managed."
        Invoke-AddAccount
        $seq = Get-Sequence
        $num = $seq.activeAccountNumber
        Write-Host "It has been automatically added as Account-$num."
        Write-Host "Please run '.\ccswitch.ps1 --switch' again to switch to the next account."
        return
    }

    $active = "$($seq.activeAccountNumber)"
    $sequence = @($seq.sequence | ForEach-Object { "$_" })
    $idx = [array]::IndexOf($sequence, $active)
    if ($idx -lt 0) { $idx = 0 }
    $nextIdx = ($idx + 1) % $sequence.Count
    Invoke-PerformSwitch -TargetAccount $sequence[$nextIdx]
}

function Invoke-SwitchTo {
    param([string[]]$Args)
    if (-not $Args -or $Args.Count -eq 0) {
        Write-Host 'Usage: ccswitch.ps1 --switch-to <account_number|email>'
        exit 1
    }
    $identifier = $Args[0]
    if (-not (Test-Path -LiteralPath $script:SequenceFile)) {
        Write-Err 'No accounts are managed yet'
        exit 1
    }
    $seq = Get-Sequence
    if ($identifier -notmatch '^\d+$') {
        if (-not (Test-EmailFormat $identifier)) {
            Write-Err "Invalid email format: $identifier"
            exit 1
        }
    }
    $target = Resolve-AccountNumber $seq $identifier
    if ([string]::IsNullOrEmpty($target) -or -not $seq.accounts.Contains($target)) {
        Write-Err "No account found matching: $identifier"
        exit 1
    }
    Invoke-PerformSwitch -TargetAccount $target
}

function Invoke-PerformSwitch {
    param([string]$TargetAccount)

    $seq = Get-Sequence
    $currentAccount = "$($seq.activeAccountNumber)"
    $targetEmail    = $seq.accounts[$TargetAccount].email
    $currentEmail   = Get-CurrentAccountEmail

    # Step 1: Backup current account
    $currentCreds  = Read-Credentials
    $configPath    = Get-ClaudeConfigPath
    $currentConfig = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8

    if (-not [string]::IsNullOrEmpty($currentAccount) -and $seq.accounts.Contains($currentAccount)) {
        Write-AccountCredentials $currentAccount $currentEmail $currentCreds
        Write-AccountConfig      $currentAccount $currentEmail $currentConfig
    }

    # Step 2: Retrieve target
    $targetCreds  = Read-AccountCredentials $TargetAccount $targetEmail
    $targetConfig = Read-AccountConfig      $TargetAccount $targetEmail
    if ([string]::IsNullOrEmpty($targetCreds) -or [string]::IsNullOrEmpty($targetConfig)) {
        Write-Err "Missing backup data for Account-$TargetAccount"
        exit 1
    }

    # Step 3: Activate target
    Write-Credentials $targetCreds

    $targetObj = $targetConfig | ConvertFrom-Json
    $oauth     = $targetObj.oauthAccount
    if ($null -eq $oauth) {
        Write-Err 'Invalid oauthAccount in backup'
        exit 1
    }

    $currentObj = $currentConfig | ConvertFrom-Json
    if ($currentObj.PSObject.Properties.Name -contains 'oauthAccount') {
        $currentObj.oauthAccount = $oauth
    } else {
        $currentObj | Add-Member -MemberType NoteProperty -Name oauthAccount -Value $oauth
    }
    $merged = $currentObj | ConvertTo-Json -Depth 100
    $tmp = "$configPath.tmp"
    [System.IO.File]::WriteAllText($tmp, $merged, [System.Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $configPath -Force
    Protect-File -Path $configPath

    # Step 4: Update state
    $seq.activeAccountNumber = [int]$TargetAccount
    Save-Sequence $seq

    Write-Host "Switched to Account-$TargetAccount ($targetEmail)"
    Invoke-List
    Write-Host ''
    Write-Host 'Please restart Claude Code to use the new authentication.'
    Write-Host ''
}

# -----------------------------------------------------------------------------
# Usage & dispatch
# -----------------------------------------------------------------------------
function Show-Usage {
    @"
Multi-Account Switcher for Claude Code (Windows)
Usage: .\ccswitch.ps1 [COMMAND]

Commands:
  --add-account                    Add current account to managed accounts
  --remove-account <num|email>     Remove account by number or email
  --list                           List all managed accounts
  --switch                         Rotate to next account in sequence
  --switch-to <num|email>          Switch to specific account number or email
  --help                           Show this help message

Examples:
  .\ccswitch.ps1 --add-account
  .\ccswitch.ps1 --list
  .\ccswitch.ps1 --switch
  .\ccswitch.ps1 --switch-to 2
  .\ccswitch.ps1 --switch-to user@example.com
  .\ccswitch.ps1 --remove-account user@example.com
"@ | Write-Host
}

switch ($Command) {
    '--add-account'     { Invoke-AddAccount }
    '--remove-account'  { Invoke-RemoveAccount -Args $Rest }
    '--list'            { Invoke-List }
    '--switch'          { Invoke-Switch }
    '--switch-to'       { Invoke-SwitchTo -Args $Rest }
    '--help'            { Show-Usage }
    '-h'                { Show-Usage }
    '/?'                { Show-Usage }
    ''                  { Show-Usage }
    default {
        Write-Err "Unknown command '$Command'"
        Show-Usage
        exit 1
    }
}
