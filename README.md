# Multi-Account Switcher for Claude Code

A simple tool to manage and switch between multiple Claude Code accounts on macOS, Linux, WSL, and Windows.

## Features

- **Multi-account management**: Add, remove, and list Claude Code accounts
- **Quick switching**: Switch between accounts with simple commands
- **Cross-platform**: Works on macOS, Linux, WSL, and native Windows (PowerShell)
- **Secure storage**: Uses system keychain (macOS), Windows Credential Manager (Windows), or protected files (Linux/WSL)
- **Settings preservation**: Only switches authentication - your themes, settings, and preferences remain unchanged

## Installation

### macOS / Linux / WSL

```bash
curl -O https://raw.githubusercontent.com/ming86/cc-account-switcher/main/ccswitch.sh
chmod +x ccswitch.sh
```

### Windows (PowerShell)

```powershell
Invoke-WebRequest -Uri https://raw.githubusercontent.com/ming86/cc-account-switcher/main/ccswitch.ps1 -OutFile ccswitch.ps1
```

First-run only — allow unsigned local scripts to execute (current user, one-time):

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

Or bypass per-invocation without changing your policy:

```powershell
powershell -ExecutionPolicy Bypass -File .\ccswitch.ps1 --list
```

## Usage

### Basic Commands (macOS / Linux / WSL)

```bash
# Add current account to managed accounts
./ccswitch.sh --add-account

# List all managed accounts
./ccswitch.sh --list

# Switch to next account in sequence
./ccswitch.sh --switch

# Switch to specific account by number or email
./ccswitch.sh --switch-to 2
./ccswitch.sh --switch-to user2@example.com

# Remove an account
./ccswitch.sh --remove-account user2@example.com

# Show help
./ccswitch.sh --help
```

### Basic Commands (Windows / PowerShell)

```powershell
.\ccswitch.ps1 --add-account
.\ccswitch.ps1 --list
.\ccswitch.ps1 --switch
.\ccswitch.ps1 --switch-to 2
.\ccswitch.ps1 --switch-to user2@example.com
.\ccswitch.ps1 --remove-account user2@example.com
.\ccswitch.ps1 --help
```

### First Time Setup

1. **Log into Claude Code** with your first account (make sure you're actively logged in)
2. Run the `--add-account` command to add it to managed accounts
3. **Log out** and log into Claude Code with your second account
4. Run `--add-account` again
5. Now you can switch between accounts with `--switch`
6. **Important**: After each switch, restart Claude Code to use the new authentication

> **What gets switched:** Only your authentication credentials change. Your themes, settings, preferences, and chat history remain exactly the same.

## Requirements

### macOS / Linux / WSL

- Bash 4.4+
- `jq` (JSON processor)

**Install `jq`:**

```bash
# macOS
brew install jq
# Ubuntu/Debian
sudo apt install jq
```

### Windows

- Windows 10 / 11 with PowerShell 5.1+ (built-in) or PowerShell 7+
- No external dependencies — JSON parsing is native, credentials go through Windows Credential Manager

## How It Works

The switcher stores account authentication data separately:

- **macOS**: Credentials in Keychain, OAuth info in `~/.claude-switch-backup/`
- **Linux/WSL**: Both credentials and OAuth info in `~/.claude-switch-backup/` with restricted permissions
- **Windows**: Credentials in Windows Credential Manager (target prefix `Claude Code-Account-`), OAuth info in `%USERPROFILE%\.claude-switch-backup\` with ACLs restricted to the current user

When switching accounts, it:

1. Backs up the current account's authentication data
2. Restores the target account's authentication data
3. Updates Claude Code's authentication files

## Troubleshooting

### If a switch fails

- Check that you have accounts added (`--list`)
- Verify Claude Code is closed before switching
- Try switching back to your original account

### If you can't add an account

- Make sure you're logged into Claude Code first
- Bash version: check that `jq` is installed; PowerShell version: no extra deps needed
- Verify you have write permissions to your home / user profile directory

### If Claude Code doesn't recognize the new account

- Make sure you restarted Claude Code after switching
- Check the current account (`--list` → look for `(active)`)

### Windows-specific

- **`running scripts is disabled on this system`** → run `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned` once, or launch with `powershell -ExecutionPolicy Bypass -File .\ccswitch.ps1 ...`
- **Verify stored credentials**: `cmdkey /list | Select-String "Claude Code"` should show `Claude Code-credentials` plus one `Claude Code-Account-<n>-<email>` per managed account

## Cleanup/Uninstall

To stop using this tool and remove all data:

**macOS / Linux / WSL:**

1. Note your current active account: `./ccswitch.sh --list`
2. Remove the backup directory: `rm -rf ~/.claude-switch-backup`
3. Delete the script: `rm ccswitch.sh`

**Windows:**

1. Note your current active account: `.\ccswitch.ps1 --list`
2. Remove all managed credentials from Credential Manager:
   ```powershell
   cmdkey /list | Select-String "Claude Code-Account-" | ForEach-Object {
       $t = ($_ -split 'Target: ')[1].Trim()
       cmdkey /delete:$t
   }
   ```
3. Remove the backup directory: `Remove-Item -Recurse -Force "$env:USERPROFILE\.claude-switch-backup"`
4. Delete the script: `Remove-Item .\ccswitch.ps1`

Your current Claude Code login will remain active.

## Security Notes

- **macOS**: credentials stored in Keychain; backup files with 600 permissions
- **Linux/WSL**: credentials and backup files with 600 permissions
- **Windows**: credentials stored in Windows Credential Manager (per-user, DPAPI-protected); backup files have inheritance disabled and are ACL-restricted to the current user SID
- The tool requires Claude Code to be closed during account switches

## License

MIT License - see LICENSE file for details
