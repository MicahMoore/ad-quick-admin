# AD Quick Admin

[![CI](https://github.com/MicahMoore/ad-quick-admin/actions/workflows/ci.yml/badge.svg)](https://github.com/MicahMoore/ad-quick-admin/actions/workflows/ci.yml)

A standalone PowerShell window for everyday Active Directory admin work, with a dark, terminal-style look.

![User Lookup](docs/users.png)

*The pictures on this page are of the real window, taken on Windows by the test suite, which shows it made-up data in place of a directory.*

## What it does

- **User Lookup** - search by name, username or email; see whether the account is enabled, locked out, and when the password expires; unlock, enable or disable, reset the password, and toggle "must change password at next logon". The Groups tab lists the account's groups, takes it out of them, and adds it to others.
- **Computer Lookup** - search by name, DNS name or description; see whether the computer account is enabled, its operating system, and roughly when it last logged on to the domain; enable or disable it; send it to Port Test. The Groups tab lists its groups, takes it out of them, and adds it to others.
- **Attribute editor** - on users and computers alike: lists every attribute an account can have (tick "Show unset too" for the empty ones), marks the ones you are not allowed to change, and lets you edit the rest. It asks before writing.
- **Group Lookup** - search that matches words anywhere in a group's name; view and export members; collect groups from several searches and export one de-duplicated member list; add several people or computers to a group at once; remove members.
- **Browse OUs** - the directory's containers as a tree, the way AD Users and Computers shows them, with the sub-containers, users, computers and groups of the selected one beside it. Drill down from either side, open an object on its own page, and pin the containers you use most.
- **Domain controller** - the title line shows which DC is answering and follows it if Windows switches to another. "change" lists every DC in the domain so you can pick one.
- **Port Test** - checks which TCP ports answer on one or more computers, all at once, like `Test-NetConnection` for a list.
- **Network Adapters** - shows how this computer's adapters are set up, and changes them with administrator rights: DHCP or a fixed address, mask, gateway and DNS servers, and switching an adapter off and on.
- **Password Generator**.

| | |
| --- | --- |
| ![Computer Lookup](docs/computers.png) | ![Group Lookup](docs/groups.png) |
| ![Editing an attribute](docs/attribute-editor.png) | ![Choosing a domain controller](docs/dc-picker.png) |
| ![Browse OUs](docs/browse-ous.png) | ![Port Test](docs/port-test.png) |
| ![Network Adapters](docs/network-adapters.png) | ![IP settings](docs/network-settings.png) |

## Get it

Download `ad-quick-admin-<version>.zip` from the [latest release](https://github.com/MicahMoore/ad-quick-admin/releases/latest) and unzip it, or clone the repository. The app is the single file `AD-QuickAdmin.ps1`.

### Unblock it

Windows marks files that came from the internet, and PowerShell may refuse to run a marked script ("... is not digitally signed" or "cannot be loaded"). If that happens, clear the mark:

1. Right-click `AD-QuickAdmin.ps1` and choose **Properties**.
2. On the **General** tab, tick **Unblock** at the bottom, then press **OK**. If there is no Unblock box, the file is not blocked.

Or, in PowerShell:

```powershell
Unblock-File .\AD-QuickAdmin.ps1
```

If you downloaded the zip, you can unblock the zip the same way *before* extracting it, and the files inside come out unblocked.

Starting the app with `-ExecutionPolicy Bypass`, as the commands below and the taskbar shortcut do, normally runs it either way. Unblocking matters when you run the script some other way, or when your organisation sets the execution policy by Group Policy: that overrides `Bypass`, and a blocked script then will not run until it is unblocked.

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

## Pin it to the taskbar

A shortcut lets you start the app like any other program, with no console window left open.

1. Right-click the desktop and choose **New > Shortcut**.
2. For the location, enter this on one line, with your own path to the script in the quotes:

   ```
   C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Tools\ad-quick-admin\AD-QuickAdmin.ps1"
   ```

3. Name it `AD Quick Admin` and finish.
4. Right-click the new shortcut and choose **Properties**. On the **Shortcut** tab:
   - Set **Start in** to `C:\Windows\System32\WindowsPowerShell\v1.0`.
   - Optional: press **Advanced...** and tick **Run as administrator** (see below).
   - Optional: press **Change Icon...** to give it something other than the PowerShell icon.
5. Right-click the shortcut and choose **Pin to taskbar**. On Windows 11 that may be under **Show more options**. The shortcut can stay on the desktop too.

What the options do:

| Option | Why it is there |
| --- | --- |
| `-NoProfile` | starts faster and ignores anything in your PowerShell profile |
| `-WindowStyle Hidden` | hides the console window, so only the app's own window shows (the console may flash briefly at start) |
| `-ExecutionPolicy Bypass` | lets this one script run without changing the machine's policy |
| `-File "..."` | the script to run; it must come last, and the path needs quotes if it has spaces |

**Run as administrator** is not needed by the app itself: what you can do in the directory depends on the account, not on local administrator rights. Tick it if your directory rights belong to a separate admin account - Windows then asks for that account when you start the app, and the app runs as it. The alternative is to leave it unticked and add `-PromptCredential` to the end of the target.

**Start in** can be any folder that exists; the app does not use it.

If nothing appears when you click the shortcut, the hidden console is hiding an error. Take `-WindowStyle Hidden` out of the target and put `-NoExit` in its place, start it again, and read the message. The usual causes are a wrong path to the script, missing quotes around it, or a script that is still [blocked](#unblock-it).

To use PowerShell 7 instead, replace the first part of the target with `"C:\Program Files\PowerShell\7\pwsh.exe"`.

## Using it

- Press Enter in a search box to search.
- Ctrl-click or Shift-click selects several rows.
- Double-click adds a group to the combine list, adds a person to the pending list, or opens an attribute for editing.
- Anything that changes the directory asks first, except unlocking and enabling an account.
- Drag the thin line between two panes to resize them: the sidebar, and the two halves of the User, Computer, Group and Browse OUs pages.
- The line at the bottom reports what just happened; errors from the directory appear there in red.

**This tool changes real accounts.** Unlocks, password resets, attribute edits and group changes take effect in your directory as soon as you confirm them.

### User Lookup

Search by name, username or email address. One match opens straight away; with several, pick one from the list.

- The coloured labels say whether the account is enabled, whether it is locked out, and when the password expires (or that it never does, or must be changed at next logon). Under them are the last logon, when the password was set, the bad-password count and the full distinguished name.
- **Unlock Account** is offered when the account is locked out.
- **Reset Password** opens a row with a suggested password. Use it or type your own (at least 8 characters), choose whether the user must change it at next logon, and press **Set Password**. **Copy** puts it on the clipboard.
- **Disable** / **Enable** switches the account off and on.
- **Require Change at Logon** sets or clears the "must change password at next logon" flag without resetting the password.
- **Attributes** lists what the directory holds for the account; see [Editing attributes](#editing-attributes).
- **Groups** lists its groups; see [Groups of a user or computer](#groups-of-a-user-or-computer).

### Computer Lookup

Search for part of a computer's name, the start of its DNS name, or a word from its description. The page works the way User Lookup does:

- The coloured labels say whether the account is enabled, how recently it logged on, and its operating system. The logon label comes from `lastLogonTimestamp`, which the directory refreshes only every 9 to 14 days, so it separates machines in use from stale ones and no more than that.
- **Disable** / **Enable** switches the computer account off and on. A disabled computer cannot log on to the domain.
- **Test Ports** opens Port Test with the computer filled in.
- **Attributes** is the same editor as on User Lookup.
- **Groups** works as described under [Groups of a user or computer](#groups-of-a-user-or-computer).

Computers can also be added from the group's side: on Group Lookup, the search under **Add Members** finds computers as well as people.

### Groups of a user or computer

The Groups tab on User Lookup and on Computer Lookup lists the groups the account is in.

- The **primary group** (normally Domain Users or Domain Computers) is listed first and marked. The directory keeps it apart from the other memberships, and it cannot be removed here.
- To take the account out of groups, select them and press **Remove from Selected**.
- To add it to groups, type part of a group's name in **Add to groups**, press **Find**, select the ones you want in the list that appears, and press **Add**.

### Editing attributes

| Kind of attribute | Editable |
| --- | --- |
| Text (title, department, description, mail ...) | Yes |
| Links to other objects, such as manager | Yes, as a distinguished name |
| TRUE / FALSE | Yes |
| Whole numbers, such as userAccountControl | Yes |
| Large numbers, such as accountExpires | Yes; for date-type ones you can type a date |
| Date-and-time attributes | No, view only |
| Binary data (photos, certificates, SIDs) | No, view only |

Attributes that hold several values take one per line. "Clear Value" removes the value entirely.

### Group Lookup

Search for part of a group's name. The search matches the words anywhere in the name and in any order, so `west folder` finds "Sales-West Region folder permissions".

- **Members** lists who is in the selected group, with account, email and whether each is a user, computer or group. Tick **Include nested members** to also list everyone who is in it through another group.
- **Export Members (CSV)** saves that list.
- **Remove Selected** takes the selected members out of the group. Only direct members can be removed, so untick "Include nested members" first.
- **Add Members** adds several people or computers at once: search, move the ones you want to the pending list with **>**, search again for more, then press **Add Pending to Group**.
- **Combine list** is for one export across several groups. Select groups in the results and press **Add Selected to Combine List** (or double-click a group); repeat with other searches; then **Export Combined CSV** writes one list with each member once.

### Browse OUs

The tree on the left starts at the domain. Press **+** to open a container; what is inside is read from the directory at that moment.

Selecting a container lists what is directly in it on the right: its sub-containers first, then its users, computers, groups and contacts, with disabled accounts marked. The filter box narrows that list by name, account, description or type.

- Double-click a **sub-container** (or select it and press **Open**) to go into it. The tree on the left follows. **Up** goes back to the container above.
- Double-click a **user, computer or group** to go to its page with it loaded.
- **Pin** keeps the container that is showing at the top of the left pane, under *Pinned*, for one-click access. Press **Unpin** to take it off again, or select it under Pinned and press Delete. Pins are remembered between sessions, per domain, in `%APPDATA%\AD-QuickAdmin\pinned-ous.json`.

Containers that AD Users and Computers hides unless "Advanced Features" is on are hidden here too. The page is for finding things; it does not move or create objects.

### Port Test

Type host names or IP addresses and ports, separated by commas or spaces; `3268-3269` is a range. The AD, Web and Remote access buttons fill in common sets. Each result is one of:

| Result | Meaning |
| --- | --- |
| open | something accepted the connection |
| closed | the computer answered and refused |
| no answer | nothing came back within three seconds: a firewall dropped it, or nothing is at that address |
| name not found | the host name could not be looked up |

It is a spot check, limited to 256 host-and-port pairs at a time, and it only tests TCP.

### Network Adapters

The table shows each adapter on the computer the app is running on: whether it is connected, its IPv4 address, gateway, DNS servers, whether those come from DHCP or were set by hand, and its MAC address. Adapters that are switched off are listed as disabled.

Select an adapter, then:

- **Change IP Settings** (or double-click) opens its IPv4 settings: automatic (DHCP) or a fixed address with mask and gateway, and automatic or typed-in DNS servers. **Apply** shows the exact `netsh` commands it is about to run and asks before running them.
- **Disable** / **Enable** switches the adapter off or on.

Both need administrator rights. If the app is already running as administrator (for example from a [shortcut](#pin-it-to-the-taskbar) with "Run as administrator" ticked) they apply straight away; otherwise Windows asks for approval, or for an administrator's name and password, when you apply.

**Why not just open Windows' own window?** Network Connections (`ncpa.cpl`) opens only for the account that is signed in to the desktop. Started as a separate administrator account, Windows refuses it with "You do not have permission to open the Network Connections folder". So the changes are made with `netsh`, which only needs administrator rights. **Open Network Connections** is still there for when the app is running as the signed-in account; it tells you when it is not.

Changing or disabling the adapter the computer is using can drop its connection, including the one to the domain controller.

## Development

```powershell
.\tests\Run-Tests.ps1
```

The tests need no framework and never touch a real directory. They start the app with stand-ins for Active Directory and for its dialogs, build its window without showing it, press its buttons and read its controls. A few checks (the script parses, the layout is well-formed, the value and port logic) also run on macOS and Linux; the rest need Windows and are reported as skipped elsewhere.

| Path | What it is |
| --- | --- |
| `AD-QuickAdmin.ps1` | the app |
| `tests/Run-Tests.ps1` | the test suite |
| `build/Build-Release.ps1` | builds the release zip and its notes into `dist/` |
| `.github/workflows/` | CI and the release workflow |

To see the window as Windows draws it, without a directory:

```powershell
.\tests\Run-Tests.ps1 -Screenshots .\shots
```

That also shows the window in a handful of states, with the same stand-in data, and saves a picture of each. The pictures on this page were made this way.

**CI.** Every push to `main` and every pull request runs the tests on Windows, with Windows PowerShell 5.1 and with PowerShell 7, and keeps the pictures with the run (the `screenshots` artifact).

**Releasing.** To cut a release:

1. Raise `$script:AppVersion` near the top of `AD-QuickAdmin.ps1`.
2. Add a `## <version>` section to `CHANGELOG.md`. It becomes the release notes.
3. Commit and push to `main`, then start the release in any of these ways:

   - On GitHub, open **Actions**, choose **Release**, press **Run workflow** and run it on `main`. This creates the tag for you.
   - On GitHub, open **Releases**, press **Draft a new release**, type a new tag such as `v1.1.0` and publish. The workflow attaches the zip and fills in the notes.
   - From a clone: `git tag v1.1.0` then `git push origin v1.1.0`.

The release workflow first checks that the version is new, then runs the tests, builds `ad-quick-admin-<version>.zip` and publishes it as a GitHub release. A version can be released only once: if the version hasn't been raised since the last release, the run fails at its first step and the existing release is left untouched.

## Status

- The tests build the real window on Windows and exercise every feature against stand-ins for the directory. That checks the app's own logic and layout; it does not check behaviour against a real Active Directory.
- Changing an adapter is tested up to the `netsh` commands it would run, and CI checks that `netsh` really runs and its output comes back. No test changes a real adapter, and none can see Windows' administrator prompt.
- Try changes on a test account first.

## License

[MIT](LICENSE). Use it, change it and share it freely; keep the copyright notice.
