# AD Quick Admin

A standalone PowerShell window for everyday Active Directory admin work, with a dark, terminal-style look.

![User Lookup](docs/users.png)

*The pictures on this page are mock-ups drawn from the app's layout and colours, with made-up data. They are not screenshots of it running.*

## What it does

- **User Lookup** - search by name, username or email; see whether the account is enabled, locked out, and when the password expires; unlock, enable or disable, reset the password, and toggle "must change password at next logon".
- **Attribute editor** - lists every attribute an account can have (tick "Show unset too" for the empty ones), marks the ones you are not allowed to change, and lets you edit the rest. It asks before writing.
- **Group Lookup** - search that matches words anywhere in a group's name; view and export members; collect groups from several searches and export one de-duplicated member list; add several people to a group at once.
- **Domain controller** - the title line shows which DC is answering and follows it if Windows switches to another. "change" lists every DC in the domain so you can pick one.
- **Password Generator**.

| | |
| --- | --- |
| ![Editing an attribute](docs/attribute-editor.png) | ![Choosing a domain controller](docs/dc-picker.png) |
| ![Group Lookup](docs/groups.png) | |

## Requirements

- Windows with PowerShell 5.1 or later.
- A domain-joined computer, or the `-Server` and `-PromptCredential` options.
- LDAP (port 389) to a domain controller. It talks plain LDAP, the same way AD Users and Computers does, so the ActiveDirectory module and RSAT are not needed. Password resets also use Kerberos (464) or SMB (445).
- An account with the rights to do what you ask of it. The app cannot do anything the directory would not let that account do.

## Run it

```powershell
powershell.exe -ExecutionPolicy Bypass -File .\AD-QuickAdmin.ps1
```

Options:

```powershell
.\AD-QuickAdmin.ps1 -Server dc01.example.com     # start on a specific domain controller
.\AD-QuickAdmin.ps1 -PromptCredential            # sign in with a different account
```

## Using it

- Press Enter in a search box to search.
- Ctrl-click or Shift-click selects several rows.
- Double-click adds a group to the combine list, adds a person to the pending list, or opens an attribute for editing.
- The line at the bottom reports what just happened; errors from the directory appear there in red.

## Status

Early. The current version - the dark theme, the domain controller picker and the attribute editor - has not yet been run on Windows. Expect rough edges, and try changes on a test account before using it on real ones.

**This tool changes real accounts.** Unlocks, password resets and attribute edits take effect in your directory as soon as you confirm them.
