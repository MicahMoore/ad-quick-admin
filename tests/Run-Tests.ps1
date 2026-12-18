# Self-contained tests - no test framework needed.
#
#   powershell -File .\tests\Run-Tests.ps1        (Windows PowerShell 5.1)
#   pwsh ./tests/Run-Tests.ps1                    (PowerShell 7)
#
# Nothing here touches a real directory. The app is started with stand-ins for
# Active Directory and for its dialogs (see $FakeSetup), its window is built but
# never shown, and the tests then press its buttons and read its controls.
#
# The first group of tests runs anywhere. The rest need Windows, because the
# window itself does; on other systems they are reported as skipped.
#
#   .\tests\Run-Tests.ps1 -Screenshots .\shots
#
# also shows the window (still with stand-in data) in a handful of states and
# saves a picture of each, drawn by Windows exactly as a person would see it.

param([string]$Screenshots)

$ErrorActionPreference = 'Stop'
$app = Join-Path (Split-Path -Parent $PSScriptRoot) 'AD-QuickAdmin.ps1'
$onWindows = ($env:OS -eq 'Windows_NT')

$script:Passed = 0
$script:Skipped = 0
$script:Failed = New-Object System.Collections.ArrayList

function Test([string]$Name, [scriptblock]$Body, [switch]$NeedsWindows) {
    if ($NeedsWindows -and -not $onWindows) { $script:Skipped++; Write-Host "  skip  $Name"; return }
    try { & $Body; $script:Passed++; Write-Host "  ok    $Name" }
    catch {
        [void]$script:Failed.Add($Name)
        Write-Host "  FAIL  $Name" -ForegroundColor Red
        Write-Host "        $($_.Exception.Message)" -ForegroundColor Red
        Write-Host ("        " + (($_.ScriptStackTrace -split "`n" | Select-Object -First 3) -join "`n        "))
    }
}
function Equal($Actual, $Expected, [string]$What = 'value') {
    $a = ($Actual | Out-String).Trim(); $e = ($Expected | Out-String).Trim()
    if ($a -cne $e) { throw "$What`n        expected: $e`n        actual:   $a" }
}
function True($Condition, [string]$What = 'condition') { if (-not $Condition) { throw "Expected true: $What" } }

# ---------------------------------------------------------------- the script --
$tokens = $null; $parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($app, [ref]$tokens, [ref]$parseErrors)
$source = [System.IO.File]::ReadAllText($app)
$xamlStart = $source.IndexOf("`$xaml = @'") + "`$xaml = @'".Length
$xamlText = $source.Substring($xamlStart, $source.IndexOf("`n'@", $xamlStart) - $xamlStart).Trim()
$codeAfterLayout = $source.Substring($source.IndexOf("`n'@", $xamlStart))

function Import-AppFunction([string[]]$Names) {
    # Returns the text of single functions from the app, so their logic can be
    # tested without starting it.
    foreach ($n in $Names) {
        $fn = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq $n }, $true) | Select-Object -First 1
        if (-not $fn) { throw "The app has no function called $n." }
        $fn.Extent.Text
    }
}

function Get-WindowControlNames {
    # The named controls of the window itself. Names inside templates belong to
    # the template (a button's border, a divider's line), not to the window.
    $names = @{}
    foreach ($node in ([xml]$xamlText).SelectNodes('//*[@*[local-name()="Name"]]')) {
        $inTemplate = $false
        for ($p = $node; $p -and $p.NodeType -eq 'Element'; $p = $p.ParentNode) {
            if ($p.LocalName -eq 'ControlTemplate' -or $p.LocalName -eq 'DataTemplate') { $inTemplate = $true }
        }
        if (-not $inTemplate) { $names[$node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')] = $true }
    }
    $names
}

Write-Host ''
Write-Host 'The script itself'
Test 'it parses without errors' {
    Equal $parseErrors.Count 0 (($parseErrors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) -join '; ')
}
Test 'it carries a version number the release workflow can read' {
    True ($source -match "(?m)^\`$script:AppVersion = '(\d+\.\d+\.\d+)'") 'a line like $script:AppVersion = ''1.2.3'''
}
Test 'the window layout is well-formed and has every control the code uses' {
    $names = Get-WindowControlNames
    $used = [regex]::Matches($codeAfterLayout, '\$ui\.([A-Za-z0-9]+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    $missing = @($used | Where-Object { -not $names.ContainsKey($_) })
    Equal ($missing -join ', ') '' 'controls the code uses but the layout lacks'
    $keys = [regex]::Matches($xamlText, 'x:Key="([^"]+)"') | ForEach-Object { $_.Groups[1].Value }
    $refs = [regex]::Matches($xamlText, '\{StaticResource ([A-Za-z]+)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
    Equal ((@($refs | Where-Object { $keys -notcontains $_ })) -join ', ') '' 'styles or colours that are used but not defined'
}
Test 'nothing organisation-specific is left in it' {
    True ($source -notmatch '(?i)\.local\b') 'no internal domain names (examples use example.com)'
}

Write-Host 'Logic that needs no window'
. ([scriptblock]::Create((Import-AppFunction 'ConvertTo-LdapSafe', 'ConvertTo-AttrValue', 'Format-LdapValue', 'New-RandomPassword') -join "`n"))
$script:FileTimeAttrs = @('pwdlastset', 'lastlogontimestamp', 'lastlogon', 'badpasswordtime', 'lockouttime', 'accountexpires', 'lastlogoff')

Test 'search text is escaped before it goes into an LDAP filter' {
    Equal (ConvertTo-LdapSafe 'a*(b)\c') 'a\2a\28b\29\5cc'
    Equal (ConvertTo-LdapSafe 'plain name') 'plain name'
}
Test 'typed attribute values are checked and converted' {
    $text = @{ Name = 'title'; Key = 'title'; Kind = 'text' }
    $bool = @{ Name = 'msNPAllowDialin'; Key = 'msnpallowdialin'; Kind = 'bool' }
    $int  = @{ Name = 'userAccountControl'; Key = 'useraccountcontrol'; Kind = 'int' }
    $big  = @{ Name = 'accountExpires'; Key = 'accountexpires'; Kind = 'large' }
    $num  = @{ Name = 'maxStorage'; Key = 'maxstorage'; Kind = 'large' }
    $refused = { param($edit, $line) try { [void](ConvertTo-AttrValue $edit $line); '' } catch { $_.Exception.Message } }

    Equal (ConvertTo-AttrValue $text 'Senior Analyst').Value 'Senior Analyst'
    True ((ConvertTo-AttrValue $bool 'true').Value -eq $true) 'true'
    True ((ConvertTo-AttrValue $bool 'FALSE').Value -eq $false) 'FALSE'
    Equal (ConvertTo-AttrValue $bool 'yes').Text 'TRUE'
    True ((& $refused $bool 'maybe') -like '*TRUE or FALSE*') 'a bad boolean is refused'
    Equal (ConvertTo-AttrValue $int '514').Value 514
    True ((ConvertTo-AttrValue $int '514').Value -is [int]) 'integers are stored as integers'
    True ((& $refused $int '5.5') -like '*whole number*') 'a fraction is refused'
    Equal (ConvertTo-AttrValue $big '0').Value 0
    Equal (ConvertTo-AttrValue $big '-1').Value -1
    True ((& $refused $num '12/31/2027') -like '*whole number*') 'dates are only read for date attributes'
    True ((& $refused $big 'next week') -like '*or a date*') 'the message for a date attribute mentions dates'
}
Test 'stored values are shown readably' {
    Equal (Format-LdapValue 'title' 'Analyst') 'Analyst'
    Equal (Format-LdapValue 'title' $null) ''
    Equal (Format-LdapValue 'accountexpires' ([long]0)) 'never / not set'
    Equal (Format-LdapValue 'accountexpires' ([long]9223372036854775807)) 'never / not set'
    $when = (Get-Date -Year 2027 -Month 6 -Day 15 -Hour 9 -Minute 30 -Second 0)
    Equal (Format-LdapValue 'pwdlastset' ([long]$when.ToFileTime())) $when.ToString('MMM d, yyyy h:mm tt')
    Equal (Format-LdapValue 'logoncount' ([long]42)) '42' 'a large number that is not a date stays a number'
    Equal (Format-LdapValue 'thumbnailphoto' ([byte[]](1, 2, 3))) '<binary, 3 bytes>'
    Equal (Format-LdapValue 'objectguid' ([guid]'8a1f4f0e-5d3c-4c3a-9b0a-0123456789ab').ToByteArray()) '8a1f4f0e-5d3c-4c3a-9b0a-0123456789ab'
}
Test 'generated passwords have the asked length and character classes' {
    foreach ($len in 8, 16, 40) {
        $p = New-RandomPassword -Length $len
        Equal $p.Length $len "length $len"
        True ($p -cmatch '[a-z]' -and $p -cmatch '[A-Z]' -and $p -match '\d' -and $p -match '[!@#$%^*\-_=+?]') "lower, upper, digit and symbol in '$p'"
        True ($p -cnotmatch '[lIO01o]') "no look-alike characters in '$p'"
    }
    $plain = New-RandomPassword -Length 30 -Symbols $false
    True ($plain -match '^[A-Za-z0-9]+$') "no symbols when they are turned off: '$plain'"
}

. ([scriptblock]::Create((Import-AppFunction 'Split-Dn', 'Get-DnParent', 'Get-DnName') -join "`n"))
Test 'directory paths are split on real separators, not on commas inside names' {
    $dn = 'CN=Rivera\, Jordan,OU=Staff\, Field,OU=Users,DC=example,DC=com'
    Equal ((Split-Dn $dn) -join ' | ') 'CN=Rivera\, Jordan | OU=Staff\, Field | OU=Users | DC=example | DC=com'
    Equal (Get-DnParent $dn) 'OU=Staff\, Field,OU=Users,DC=example,DC=com' 'the whole container path, commas and all'
    Equal (Get-DnName $dn) 'Rivera, Jordan' 'the name as a person reads it'
    Equal (Get-DnParent 'CN=Jordan Rivera,OU=Staff,DC=example,DC=com') 'OU=Staff,DC=example,DC=com'
    Equal (Get-DnName 'CN=R\+D Team,OU=Groups,DC=example,DC=com') 'R+D Team'
    Equal (Get-DnName 'CN=Back\\slash,DC=example,DC=com') 'Back\slash' 'an escaped backslash is one backslash'
    Equal (Get-DnParent 'DC=com') ''
    Equal (Get-DnName '') ''
}

. ([scriptblock]::Create((Import-AppFunction 'ConvertTo-HostList', 'ConvertTo-PortList', 'Resolve-PortHost', 'Test-TcpPorts') -join "`n"))
$script:PortCheckLimit = 256
$script:PortTimeoutMs = 3000

Test 'host and port lists are read from what is typed' {
    Equal ((ConvertTo-HostList ' dc01.example.com, 10.0.0.5  dc01.example.com;fileserver ') -join '|') 'dc01.example.com|10.0.0.5|fileserver'
    Equal ((ConvertTo-PortList '389, 636 3268-3270;389') -join ',') '389,636,3268,3269,3270'
    Equal (@(ConvertTo-PortList '   ')).Count 0
    $refused = { param($text) try { [void](ConvertTo-PortList $text); '' } catch { $_.Exception.Message } }
    True ((& $refused 'ldap') -like "*'ldap' is not a port*") 'words are refused'
    True ((& $refused '0') -like '*not a valid port*') 'port 0 is refused'
    True ((& $refused '70000') -like '*not a valid port*') 'ports above 65535 are refused'
    True ((& $refused '500-400') -like '*not a valid port*') 'a backwards range is refused'
    True ((& $refused '1-65535') -like '*too wide*') 'a whole-machine sweep is refused'
}
Test 'a listening port reads as open and a silent one does not' {
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $spare = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $listener.Start(); $spare.Start()
    $open = $listener.LocalEndpoint.Port
    $closed = $spare.LocalEndpoint.Port
    $spare.Stop()                                    # nothing listens there now
    try {
        $address = Resolve-PortHost '127.0.0.1'
        $started = Get-Date
        $results = @(Test-TcpPorts @(@{ Address = $address; Port = $open }, @{ Address = $address; Port = $closed }) 4000)
        Equal $results.Count 2
        Equal $results[0] 'open'
        True ($results[1] -like 'closed*' -or $results[1] -like 'no answer*') "the silent port is not open: $($results[1])"
        True (((Get-Date) - $started).TotalSeconds -lt 8) 'both are tried at once, within one timeout'
    } finally { $listener.Stop() }
}

. ([scriptblock]::Create((Import-AppFunction 'Get-ShortOs', 'Get-NetAdapterRows', 'Get-DisabledAdapters', 'Test-Ipv4', 'ConvertTo-SubnetMask', 'Get-NetshCommands', 'Get-NetshComplaint') -join "`n"))
Test 'operating system names are shortened for the results list' {
    Equal (Get-ShortOs 'Windows 11 Enterprise') 'Windows 11'
    Equal (Get-ShortOs 'Windows 10 Pro for Workstations') 'Windows 10'
    Equal (Get-ShortOs 'Windows Server 2022 Standard') 'Server 2022'
    Equal (Get-ShortOs 'Windows Server 2012 R2 Datacenter') 'Server 2012 R2'
    Equal (Get-ShortOs 'Ubuntu 24.04') 'Ubuntu 24.04' 'anything else is left alone'
    Equal (Get-ShortOs '') ''
}
Test 'this machine''s network adapters can be read' {
    $rows = @(Get-NetAdapterRows)
    True ($rows.Count -ge 1) 'at least one adapter that is not the loopback'
    foreach ($r in $rows) {
        True ([bool]$r.Name) 'every adapter has a name'
        True ($r.Status -cmatch '^[a-z ]+$') "status is a plain lower-case word: '$($r.Status)'"
        True ($r.Address -notmatch ':') "only IPv4 addresses are listed: '$($r.Address)'"
    }
    Equal ((($rows[0].PSObject.Properties | ForEach-Object { $_.Name }) | Sort-Object) -join ', ') 'Address, Device, Dns, DnsManual, Gateway, Mac, Name, Source, Status'
}
Test 'addresses and subnet masks are checked' {
    True (Test-Ipv4 '10.20.4.57') 'an ordinary address'
    True (-not (Test-Ipv4 '10.20.4')) 'three parts'
    True (-not (Test-Ipv4 '10.20.4.256')) 'a part above 255'
    True (-not (Test-Ipv4 '10.20.4.57; calc')) 'anything after the address'
    Equal (ConvertTo-SubnetMask '24') '255.255.255.0'
    Equal (ConvertTo-SubnetMask '/23') '255.255.254.0'
    Equal (ConvertTo-SubnetMask '32') '255.255.255.255'
    Equal (ConvertTo-SubnetMask ' 255.255.252.0 ') '255.255.252.0'
    $refused = { param($text) try { [void](ConvertTo-SubnetMask $text); '' } catch { $_.Exception.Message } }
    True ((& $refused '255.0.255.0') -like '*is not a subnet mask*') 'a mask with a hole in it'
    True ((& $refused '33') -like '*is not a subnet mask*') 'a prefix above 32'
    True ((& $refused 'wide') -like '*is not a subnet mask*') 'a word'
}
Test 'the netsh commands for a change are exactly what is needed, and no more' {
    $dhcp = [pscustomobject]@{ Name = 'Ethernet 2'; Source = 'DHCP'; Address = '10.20.4.57/24'; Gateway = '10.20.4.1'; Dns = '10.20.0.11, 10.20.0.12'; DnsManual = $false }
    $fixed = [pscustomobject]@{ Name = 'Ethernet 2'; Source = 'manual'; Address = '192.168.50.10/24'; Gateway = ''; Dns = '192.168.50.1'; DnsManual = $true }
    $auto = @{ Dhcp = $true; DnsAuto = $true }
    $static = @{ Dhcp = $false; Ip = '192.168.50.10'; Mask = '24'; Gateway = ''; DnsAuto = $false; Dns1 = '192.168.50.1'; Dns2 = '' }
    $refused = { param($a, $w) try { [void](Get-NetshCommands $a $w); '' } catch { $_.Exception.Message } }

    Equal (@(Get-NetshCommands $dhcp $auto)).Count 0 'automatic to automatic: nothing to do'
    Equal (@(Get-NetshCommands $fixed $static)).Count 0 'the same fixed settings: nothing to do'
    Equal ((Get-NetshCommands $dhcp $static) -join ' | ') 'interface ipv4 set address name="Ethernet 2" source=static address=192.168.50.10 mask=255.255.255.0 gateway=none | interface ipv4 set dnsservers name="Ethernet 2" source=static address=192.168.50.1 register=primary validate=no'
    Equal ((Get-NetshCommands $fixed $auto) -join ' | ') 'interface ipv4 set address name="Ethernet 2" source=dhcp | interface ipv4 set dnsservers name="Ethernet 2" source=dhcp'
    $two = @{ Dhcp = $false; Ip = '192.168.50.10'; Mask = '255.255.255.0'; Gateway = '192.168.50.1'; DnsAuto = $false; Dns1 = '192.168.50.1'; Dns2 = ' 9.9.9.9 ' }
    Equal ((Get-NetshCommands $fixed $two) -join ' | ') 'interface ipv4 set address name="Ethernet 2" source=static address=192.168.50.10 mask=255.255.255.0 gateway=192.168.50.1 | interface ipv4 set dnsservers name="Ethernet 2" source=static address=192.168.50.1 register=primary validate=no | interface ipv4 add dnsservers name="Ethernet 2" address=9.9.9.9 index=2 validate=no'
    # DHCP address with DNS servers typed in: only the DNS part changes
    Equal ((Get-NetshCommands $dhcp @{ Dhcp = $true; DnsAuto = $false; Dns1 = '9.9.9.9'; Dns2 = '' }) -join ' | ') 'interface ipv4 set dnsservers name="Ethernet 2" source=static address=9.9.9.9 register=primary validate=no'

    True ((& $refused $dhcp @{ Dhcp = $false; Ip = '10.20.4'; Mask = '24'; DnsAuto = $false; Dns1 = '9.9.9.9' }) -like '*is not an IPv4 address*') 'a bad address'
    True ((& $refused $dhcp @{ Dhcp = $false; Ip = '10.20.4.9'; Mask = '24'; Gateway = 'router'; DnsAuto = $false; Dns1 = '9.9.9.9' }) -like '*Leave the gateway empty*') 'a bad gateway'
    True ((& $refused $dhcp @{ Dhcp = $false; Ip = '10.20.4.9'; Mask = '24'; DnsAuto = $true }) -like '*A fixed address needs DNS servers*') 'fixed address with automatic DNS'
    True ((& $refused $dhcp @{ Dhcp = $true; DnsAuto = $false; Dns1 = ''; Dns2 = '' }) -like '*at least one DNS server*') 'no DNS server'
    True ((& $refused $dhcp @{ Dhcp = $true; DnsAuto = $false; Dns1 = '9.9.9.9 & calc' }) -like '*not an IPv4 address for a DNS server*') 'nothing but an address reaches the command line'
    $odd = [pscustomobject]@{ Name = 'Eth" & calc'; Source = 'DHCP'; DnsManual = $false }
    True ((& $refused $odd @{ Dhcp = $false; Ip = '10.0.0.5'; Mask = '24'; DnsAuto = $false; Dns1 = '9.9.9.9' }) -like '*characters this tool will not pass on to netsh*') 'an adapter name that could break out of the command'
}
Test 'what netsh prints is read as success or as a complaint' {
    Equal (Get-NetshComplaint "`r`n`r`n") ''
    Equal (Get-NetshComplaint "Ok.`r`n`r`n") ''
    Equal (Get-NetshComplaint "`r`nThe requested operation requires elevation (Run as administrator).`r`n`r`n") 'The requested operation requires elevation (Run as administrator).'
}
Test 'netsh really runs and its output comes back' -NeedsWindows {
    . ([scriptblock]::Create((Import-AppFunction 'Invoke-Netsh', 'Test-IsElevated', 'Start-AdminProcess') -join "`n"))
    if (-not (Test-IsElevated)) { Write-Host '        (not an administrator here: nothing run)'; return }
    $text = Invoke-Netsh @('interface ipv4 show interfaces', 'interface ipv4 show interfaces')
    True ($text -match 'Loopback') "the interface list came back: $text"
    Equal ([regex]::Matches($text, 'Loopback Pseudo')).Count 2 'once for each command'
}

# ------------------------------------------------- stand-ins for the directory --
# Small types shaped like the parts of System.DirectoryServices the app uses.
Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Collections.Generic;
namespace AdqaTest {
    // the values of one attribute
    public class Values : ArrayList {
        public object Value {
            get { if (Count == 0) return null; if (Count == 1) return this[0]; return ToArray(); }
            set {
                Clear();
                if (value == null) return;
                IEnumerable many = value as IEnumerable;
                if (many != null && !(value is string) && !(value is byte[])) { foreach (object x in many) base.Add(x); }
                else base.Add(value);
            }
        }
    }
    // the attributes of an entry or of a search result; names are not case-sensitive
    public class Props {
        Dictionary<string, Values> d = new Dictionary<string, Values>(StringComparer.OrdinalIgnoreCase);
        public Values this[string name] {
            get { Values v; if (!d.TryGetValue(name, out v)) { v = new Values(); d[name] = v; } return v; }
        }
        public bool Contains(string name) { Values v; return d.TryGetValue(name, out v) && v.Count > 0; }
        public ICollection PropertyNames {
            get { List<string> names = new List<string>(); foreach (KeyValuePair<string, Values> k in d) if (k.Value.Count > 0) names.Add(k.Key); return names; }
        }
    }
    // an entry that can be written to; it remembers what was done to it
    public class Entry {
        public string Path = "";
        public Props Properties = new Props();
        public int Commits = 0;
        public List<string> Calls = new List<string>();
        public bool FailCommit = false;
        public bool FailInvoke = false;
        public void CommitChanges() { if (FailCommit) throw new InvalidOperationException("The server is unwilling to process the request."); Commits++; }
        public void RefreshCache() { }
        public void RefreshCache(object names) { }
        public object Invoke(string method, object[] args) {
            if (FailInvoke) throw new InvalidOperationException("Access is denied.");
            Calls.Add(method + ":" + string.Join(",", args)); return null;
        }
        public void Dispose() { }
    }
}
'@

function New-Result([hashtable]$Values) {
    # one search result
    $p = New-Object AdqaTest.Props
    foreach ($k in $Values.Keys) { $p[$k.ToLowerInvariant()].Value = $Values[$k] }
    [pscustomobject]@{ Properties = $p }
}

function Find-Fake([string]$Filter, [string]$Base, [string]$Scope) {
    # Answers a search from the rules a test has set up; every search is logged.
    [void]$script:Fake.Searches.Add(@{ Filter = $Filter; Base = $Base; Scope = $Scope })
    foreach ($rule in $script:Fake.Rules) {
        if ($Filter -match $rule.Filter -and (-not $rule.Base -or $Base -match $rule.Base)) {
            if ($rule.Results -is [scriptblock]) { return @(& $rule.Results $Filter) }
            return @($rule.Results)
        }
    }
    return @()
}
function Rule([string]$Filter, $Results, [string]$Base) {
    [void]$script:Fake.Rules.Add(@{ Filter = $Filter; Base = $Base; Results = $Results })
}
function LastSearch { $script:Fake.Searches[$script:Fake.Searches.Count - 1] }

# Runs inside the app, straight after it has defined its own versions of these.
$FakeSetup = {
    function New-DirEntry {
        param([string]$Path)
        $f = $script:Fake
        if ($Path -eq 'RootDSE') {
            # which DC answers: the one named in the LDAP prefix, else whichever is "automatic"
            $dc = $f.AutoDc
            if ($script:LdapPrefix -match '^LDAP://([^/]+)/$') { $dc = $Matches[1] }
            if (-not $dc -or $f.Down -contains $dc -or -not $f.Dcs.ContainsKey($dc)) { throw 'The server is not operational.' }
            $e = New-Object AdqaTest.Entry
            $e.Properties['defaultNamingContext'].Value = 'DC=example,DC=com'
            $e.Properties['configurationNamingContext'].Value = 'CN=Configuration,DC=example,DC=com'
            $e.Properties['schemaNamingContext'].Value = 'CN=Schema,CN=Configuration,DC=example,DC=com'
            $e.Properties['dnsHostName'].Value = $dc
            $e.Properties['serverName'].Value = "CN=$(($dc -split '\.')[0].ToUpper()),CN=Servers,CN=$($f.Dcs[$dc]),CN=Sites,CN=Configuration,DC=example,DC=com"
            return $e
        }
        if (-not $f.Entries.ContainsKey($Path)) { $f.Entries[$Path] = New-Object AdqaTest.Entry; $f.Entries[$Path].Path = $Path }
        return $f.Entries[$Path]
    }
    function New-Searcher {
        param([string]$Filter, [string[]]$Props, [string]$Base = $script:DefaultNC, [string]$Scope = 'Subtree')
        $s = [pscustomobject]@{ Filter = $Filter; Base = $Base; SearchScope = $Scope; SizeLimit = 100; PageSize = 0 }
        Add-Member -InputObject $s -MemberType ScriptMethod -Name FindAll -Value { , @(Find-Fake $this.Filter $this.Base $this.SearchScope) }
        Add-Member -InputObject $s -MemberType ScriptMethod -Name FindOne -Value { $all = @(Find-Fake $this.Filter $this.Base $this.SearchScope); if ($all.Count) { $all[0] } else { $null } }
        $s
    }
    function Confirm-Action {
        param([string]$Text, [string]$Title = 'Confirm', [string]$Icon = 'Question')
        [void]$script:Fake.Confirms.Add($Text)
        [bool]$script:Fake.Answer
    }
    function Get-SavePath { param([string]$DefaultName) $script:Fake.SaveName = $DefaultName; $script:Fake.SavePath }
    function Set-ClipboardText { param([string]$Text) $script:Fake.Clipboard = $Text }
    function Start-Program {
        param([string]$File, [string]$Arguments)
        [void]$script:Fake.Started.Add("$File $Arguments")
        if ($script:Fake.StartError) { throw $script:Fake.StartError }
    }
    function Start-AdminProcess { param([string]$File, [string]$Arguments) throw 'A test tried to start something with administrator rights.' }
    function Get-PinFile { $script:Fake.PinFile }
    function Get-AppUser { $script:Fake.AppUser }
    function Get-DesktopUser { $script:Fake.DesktopUser }
    function Get-LocalAdapters { if ($null -ne $script:Fake.Adapters) { $script:Fake.Adapters } else { Get-NetAdapterRows } }
    function Invoke-Netsh {
        param([string[]]$Commands)
        foreach ($c in $Commands) { [void]$script:Fake.Netsh.Add($c) }
        if ($script:Fake.NetshError) { throw $script:Fake.NetshError }
        $script:Fake.NetshOutput
    }
}

$userDn = 'CN=Jordan Rivera,OU=Staff,DC=example,DC=com'
function Reset-Fake {
    if ($script:Fake -and $script:Fake.PinFile) { Remove-Item -LiteralPath $script:Fake.PinFile -ErrorAction SilentlyContinue }
    $script:Fake = @{
        PinFile = (Join-Path ([System.IO.Path]::GetTempPath()) ('adqa-pins-' + [guid]::NewGuid().ToString('N') + '.json'))
        Dcs = @{ 'dc01.example.com' = 'HQ'; 'dc02.example.com' = 'HQ'; 'dc03.example.com' = 'Branch' }
        AutoDc = 'dc02.example.com'; Down = @()
        Entries = @{}; Rules = (New-Object System.Collections.ArrayList); Searches = (New-Object System.Collections.ArrayList)
        Answer = $true; Confirms = (New-Object System.Collections.ArrayList)
        SavePath = $null; SaveName = $null; Clipboard = $null
        Started = (New-Object System.Collections.ArrayList); StartError = $null
        AppUser = 'EXAMPLE\jrivera'; DesktopUser = 'EXAMPLE\jrivera'
        Adapters = $null; Netsh = (New-Object System.Collections.ArrayList); NetshOutput = "`r`n"; NetshError = $null
    }
}
function Add-Jordan([hashtable]$With = @{}) {
    # A user to work on: enabled, locked out, password good until 2099.
    $values = @{
        distinguishedName = $userDn; sAMAccountName = 'jrivera'; displayName = 'Jordan Rivera'; name = 'Jordan Rivera'
        userPrincipalName = 'jrivera@example.com'; userAccountControl = 512; title = 'Facilities Coordinator'
        department = 'Facilities'; mail = 'jrivera@example.com'; badPwdCount = 5
        pwdLastSet = [long](Get-Date).AddDays(-30).ToFileTime(); lastLogonTimestamp = [long](Get-Date).AddDays(-1).ToFileTime()
        memberOf = @('CN=Facilities Management,OU=Groups,DC=example,DC=com', 'CN=VPN Users,OU=Groups,DC=example,DC=com')
        objectGUID = ([guid]'8a1f4f0e-5d3c-4c3a-9b0a-0123456789ab').ToByteArray()
        'msDS-User-Account-Control-Computed' = 16          # locked out
        'msDS-UserPasswordExpiryTimeComputed' = [long](Get-Date -Year 2099 -Month 1 -Day 1).ToFileTime()
    }
    foreach ($k in $With.Keys) { $values[$k] = $With[$k] }
    $script:Fake.Jordan = $values
    Rule 'sAMAccountName=jrivera\)\)$' { New-Result $script:Fake.Jordan }
    Rule '\(anr=riv' { New-Result @{ displayName = 'Jordan Rivera'; name = 'Jordan Rivera'; sAMAccountName = 'jrivera'; distinguishedName = $userDn } }
    # what the directory says the account may hold, and what we may write
    $entry = New-Object AdqaTest.Entry
    $entry.Path = $values.distinguishedName
    $entry.Properties['userAccountControl'].Value = $values.userAccountControl
    $entry.Properties['allowedAttributes'].Value = @('accountExpires', 'badPwdCount', 'cn', 'department', 'description', 'displayName', 'distinguishedName', 'lastLogonTimestamp', 'mail', 'manager', 'memberOf', 'msNPAllowDialin', 'name', 'objectGUID', 'otherTelephone', 'pwdLastSet', 'sAMAccountName', 'thumbnailPhoto', 'title', 'userAccountControl', 'userPrincipalName', 'whenCreated')
    $entry.Properties['allowedAttributesEffective'].Value = @('accountExpires', 'department', 'description', 'displayName', 'mail', 'manager', 'msNPAllowDialin', 'otherTelephone', 'pwdLastSet', 'sAMAccountName', 'thumbnailPhoto', 'title', 'userAccountControl', 'userPrincipalName', 'whenCreated')
    $script:Fake.Entries[$values.distinguishedName] = $entry
    # the schema, for the attributes the tests edit
    $schema = @{
        title = '2.5.5.12,1'; description = '2.5.5.12,0'; otherTelephone = '2.5.5.12,0'; manager = '2.5.5.1,1'
        msNPAllowDialin = '2.5.5.8,1'; userAccountControl = '2.5.5.9,1'; accountExpires = '2.5.5.16,1'
        thumbnailPhoto = '2.5.5.10,1'; whenCreated = '2.5.5.11,1'; sAMAccountName = '2.5.5.12,1'
    }
    foreach ($a in $schema.Keys) {
        $parts = $schema[$a] -split ','
        Rule "lDAPDisplayName=$a\)" (New-Result @{ attributeSyntax = $parts[0]; isSingleValued = ($parts[1] -eq '1') }) 'CN=Schema'
    }
    # reading one attribute of the account as stored
    Rule '^\(objectClass=\*\)$' { New-Result $script:Fake.Jordan } 'CN=Jordan Rivera'
}

$pcDn = 'CN=WS-0142,OU=Workstations,DC=example,DC=com'
$kioskDn = 'CN=Kiosk PCs,OU=Groups,DC=example,DC=com'
function Add-Computer([hashtable]$With = @{}) {
    # A computer to work on: enabled, last logged on three days ago.
    $values = @{
        distinguishedName = $pcDn; name = 'WS-0142'; cn = 'WS-0142'; sAMAccountName = 'WS-0142$'
        dNSHostName = 'ws-0142.example.com'; operatingSystem = 'Windows 11 Enterprise'; operatingSystemVersion = '10.0 (22631)'
        userAccountControl = 4096; description = 'Front desk'; location = 'HQ, floor 2'; managedBy = $userDn
        pwdLastSet = [long](Get-Date).AddDays(-12).ToFileTime(); lastLogonTimestamp = [long](Get-Date).AddDays(-3).ToFileTime()
        whenCreated = [datetime]'2024-03-05T14:00:00'
        memberOf = @($kioskDn, 'CN=Wired 802.1X,OU=Groups,DC=example,DC=com')
        objectGUID = ([guid]'5b2e7c10-9f44-4d0b-8a6e-0fedcba98765').ToByteArray()
    }
    foreach ($k in $With.Keys) { $values[$k] = $With[$k] }
    $script:Fake.Computer = $values
    Rule '^\(objectClass=computer\)$' { New-Result $script:Fake.Computer } 'CN=WS-0142'
    Rule 'objectCategory=computer\).*ws-01' { New-Result @{ name = 'WS-0142'; sAMAccountName = 'WS-0142$'; operatingSystem = 'Windows 11 Enterprise'; distinguishedName = $pcDn } }
    Rule 'objectCategory=computer\).*=\*?srv' @(
        (New-Result @{ name = 'SRV-FILE01'; operatingSystem = 'Windows Server 2022 Standard'; distinguishedName = 'CN=SRV-FILE01,OU=Servers,DC=example,DC=com' }),
        (New-Result @{ name = 'SRV-APP02'; operatingSystem = 'Windows Server 2019 Datacenter'; distinguishedName = 'CN=SRV-APP02,OU=Servers,DC=example,DC=com' }))
    $entry = New-Object AdqaTest.Entry
    $entry.Path = $pcDn
    $entry.Properties['userAccountControl'].Value = $values.userAccountControl
    $entry.Properties['allowedAttributes'].Value = @('cn', 'description', 'distinguishedName', 'dNSHostName', 'lastLogonTimestamp', 'location', 'managedBy', 'memberOf', 'name', 'objectGUID', 'operatingSystem', 'operatingSystemVersion', 'pwdLastSet', 'sAMAccountName', 'serialNumber', 'userAccountControl', 'whenCreated')
    $entry.Properties['allowedAttributesEffective'].Value = @('description', 'location', 'managedBy', 'serialNumber', 'userAccountControl')
    $script:Fake.Entries[$pcDn] = $entry
    Rule 'lDAPDisplayName=location\)' (New-Result @{ attributeSyntax = '2.5.5.12'; isSingleValued = $true }) 'CN=Schema'
    # reading one attribute of the computer as stored
    Rule '^\(objectClass=\*\)$' { New-Result $script:Fake.Computer } 'CN=WS-0142'
}

function Add-Groups {
    $script:Mgmt = @{ name = 'Facilities Management'; sAMAccountName = 'fac-mgmt'; description = 'Managers'; distinguishedName = 'CN=Facilities Management,OU=Groups,DC=example,DC=com' }
    $script:West = @{ name = 'Sales-West Region folder permissions'; sAMAccountName = 'sales-west'; distinguishedName = 'CN=Sales-West Region folder permissions,OU=Groups,DC=example,DC=com' }
    Rule 'objectCategory=group\).*management' (New-Result $script:Mgmt)
    Rule 'objectCategory=group\).*west' (New-Result $script:West)
    $person = { param($name, $sam) New-Result @{ displayName = $name; sAMAccountName = $sam; mail = "$sam@example.com"; objectClass = @('top', 'person', 'user'); distinguishedName = "CN=$name,OU=Staff,DC=example,DC=com" } }
    Rule 'memberOf=CN=Facilities Management' @((& $person 'Jordan Rivera' 'jrivera'), (& $person 'Dana Whitfield' 'dwhitfield'))
    Rule 'memberOf=CN=Sales-West' @((& $person 'Sam Okafor' 'sokafor'), (& $person 'Jordan Rivera' 'jrivera'),
        (New-Result @{ name = 'West Contractors'; sAMAccountName = 'west-contractors'; objectClass = @('top', 'group'); distinguishedName = 'CN=West Contractors,OU=Groups,DC=example,DC=com' }))
    Rule 'memberOf:1\.2\.840\.113556\.1\.4\.1941:=CN=Facilities' @((& $person 'Jordan Rivera' 'jrivera'), (& $person 'Dana Whitfield' 'dwhitfield'), (& $person 'Lena Brandt' 'lbrandt'))
    Rule '\(anr=whit' @((New-Result @{ displayName = 'Dana Whitfield'; sAMAccountName = 'dwhitfield'; distinguishedName = 'CN=Dana Whitfield,OU=Staff,DC=example,DC=com' }),
        (New-Result @{ displayName = 'Owen Whitaker'; sAMAccountName = 'owhitaker'; distinguishedName = 'CN=Owen Whitaker,OU=Staff,DC=example,DC=com' }))
}
function Add-PrimaryGroups {
    # Gives the user and the computer a SID and a primary group, as real accounts have.
    $bytes = { param($text) $sid = New-Object System.Security.Principal.SecurityIdentifier $text; $b = New-Object byte[] $sid.BinaryLength; $sid.GetBinaryForm($b, 0); , $b }
    $script:Fake.Jordan.objectSid = & $bytes 'S-1-5-21-1111-2222-3333-1104'
    $script:Fake.Jordan.primaryGroupID = 513
    $script:Fake.Computer.objectSid = & $bytes 'S-1-5-21-1111-2222-3333-2207'
    $script:Fake.Computer.primaryGroupID = 515
    Rule 'objectSid=S-1-5-21-1111-2222-3333-513\)' (New-Result @{ name = 'Domain Users'; distinguishedName = 'CN=Domain Users,CN=Users,DC=example,DC=com' })
    Rule 'objectSid=S-1-5-21-1111-2222-3333-515\)' (New-Result @{ name = 'Domain Computers'; distinguishedName = 'CN=Domain Computers,CN=Users,DC=example,DC=com' })
}

function Add-Adapters {
    # Three adapters: one in use on DHCP, one unplugged with a fixed address, one switched off.
    $script:Fake.Adapters = @(
        [pscustomobject]@{ Name = 'Ethernet'; Status = 'up'; Address = '10.20.4.57/24'; Gateway = '10.20.4.1'; Dns = '10.20.0.11, 10.20.0.12'; Source = 'DHCP'; Mac = '00-1B-44-11-3A-B7'; Device = 'Intel(R) Ethernet Connection I219-LM'; DnsManual = $false }
        [pscustomobject]@{ Name = 'Ethernet 2'; Status = 'not connected'; Address = '192.168.50.10/24'; Gateway = ''; Dns = '192.168.50.1'; Source = 'manual'; Mac = '00-E0-4C-68-02-9D'; Device = 'Realtek USB GbE Family Controller'; DnsManual = $true }
        [pscustomobject]@{ Name = 'Wi-Fi'; Status = 'disabled'; Address = ''; Gateway = ''; Dns = ''; Source = ''; Mac = '00-1B-44-11-3A-B8'; Device = 'Intel(R) Wi-Fi 6 AX201 160MHz'; DnsManual = $null }
    )
}
function Adapter([string]$Name) { $script:Fake.Adapters | Where-Object { $_.Name -eq $Name } }

function Add-Tree {
    # The top of a small directory: five containers under the domain, one of them with a child.
    $box = { param($name, $dn) New-Result @{ name = $name; distinguishedName = $dn } }
    Rule 'objectClass=organizationalUnit' @(
        (& $box 'Workstations' 'OU=Workstations,DC=example,DC=com'), (& $box 'Staff' 'OU=Staff,DC=example,DC=com'),
        (& $box 'Groups' 'OU=Groups,DC=example,DC=com'), (& $box 'Users' 'CN=Users,DC=example,DC=com'), (& $box 'Computers' 'CN=Computers,DC=example,DC=com')
    ) '^DC=example,DC=com$'
    Rule 'objectClass=organizationalUnit' @((& $box 'Field Staff' 'OU=Field Staff,OU=Staff,DC=example,DC=com')) '^OU=Staff,DC=example,DC=com$'
    $inside = 'objectCategory=person\)\(objectCategory=computer\)\(objectCategory=group'
    Rule $inside @(
        (New-Result @{ name = 'Jordan Rivera'; sAMAccountName = 'jrivera'; description = 'Facilities Coordinator'; objectClass = @('top', 'person', 'organizationalPerson', 'user'); userAccountControl = 512; distinguishedName = $userDn }),
        (New-Result @{ name = 'Dana Whitfield'; sAMAccountName = 'dwhitfield'; objectClass = @('top', 'person', 'organizationalPerson', 'user'); userAccountControl = 514; distinguishedName = 'CN=Dana Whitfield,OU=Staff,DC=example,DC=com' }),
        (New-Result @{ name = 'Northside Electric'; objectClass = @('top', 'person', 'organizationalPerson', 'contact'); description = 'Contractor'; distinguishedName = 'CN=Northside Electric,OU=Staff,DC=example,DC=com' })
    ) '^OU=Staff,DC=example,DC=com$'
    Rule $inside @(
        (New-Result @{ name = 'WS-0142'; sAMAccountName = 'WS-0142$'; description = 'Front desk'; objectClass = @('top', 'person', 'organizationalPerson', 'user', 'computer'); userAccountControl = 4096; distinguishedName = $pcDn })
    ) '^OU=Workstations,DC=example,DC=com$'
    Rule $inside @(
        (New-Result @{ name = 'Facilities Management'; sAMAccountName = 'fac-mgmt'; description = 'Managers'; objectClass = @('top', 'group'); distinguishedName = 'CN=Facilities Management,OU=Groups,DC=example,DC=com' }),
        (New-Result @{ name = 'Kiosk PCs'; sAMAccountName = 'kiosk-pcs'; objectClass = @('top', 'group'); distinguishedName = $kioskDn })
    ) '^OU=Groups,DC=example,DC=com$'
}
function Node([string]$Name) { $ui.TvOus.Items[0].Items | Where-Object { $_.Header -eq $Name } }

function Click($Button) {
    $Button.RaiseEvent((New-Object System.Windows.RoutedEventArgs ([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
}
function Tick($Box, [bool]$On) { $Box.IsChecked = $On; Click $Box }
function Rows($Grid) { @($Grid.ItemsSource) }
function Attr([string]$Name) { $script:AttrList | Where-Object { $_.Name -eq $Name } | Select-Object -First 1 }
function CompAttr([string]$Name) { $script:CompAttrList | Where-Object { $_.Name -eq $Name } | Select-Object -First 1 }
function Plain([string]$Text) { $Text -replace [string][char]0xA0, ' ' }      # non-breaking spaces as ordinary ones
function StatusColour { ('' + $ui.TxtStatus.Foreground).ToUpperInvariant() }
$Red = '#FFFF6B68'; $Green = '#FF8FD68F'

function AppTest([string]$Name, [scriptblock]$Body) {
    # Starts the app afresh, with the stand-ins, then runs the test inside it.
    $script:AppBody = $Body
    Test $Name -NeedsWindows {
        Reset-Fake
        Add-Jordan
        Add-Computer
        . $app -NoShow -TestSetup $FakeSetup
        True ($null -ne $Window) 'the window was built'
        . $script:AppBody
    }
}

Write-Host 'The window'
AppTest 'the layout loads, every control exists, and it starts on User Lookup' {
    $expected = Get-WindowControlNames
    True ($expected.Count -gt 80) "the layout names its controls ($($expected.Count) found)"
    foreach ($name in $expected.Keys) { True ($null -ne $ui[$name]) "control $name exists in the built window" }
    Equal $Window.Title "AD Quick Admin $($script:AppVersion)"
    Equal ('' + $ui.PanelUsers.Visibility) 'Visible'
    Equal ('' + $ui.PanelGroups.Visibility) 'Collapsed'
    Equal ('' + $ui.DcPicker.Visibility) 'Collapsed'
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'
    Equal $ui.TxtDomain.Text 'example.com'
    Equal $ui.TxtStatus.Text 'Ready. Connected to dc02.example.com.'
}
AppTest 'the panes are separated by dividers that can be dragged' {
    foreach ($name in 'SplitSide', 'SplitUsers', 'SplitComputers', 'SplitGroups', 'SplitTree') {
        True ($ui[$name] -is [System.Windows.Controls.GridSplitter]) "$name is a draggable divider"
        Equal ('' + $ui[$name].ResizeDirection) 'Columns'
        Equal ('' + $ui[$name].ResizeBehavior) 'PreviousAndNext'
    }
    # neither side of a divider can be squeezed away
    $columns = $ui.SplitSide.Parent.ColumnDefinitions
    True ($columns[0].MinWidth -ge 100 -and $columns[2].MinWidth -ge 300) 'the sidebar and the page keep a minimum width'
    $columns = $ui.SplitUsers.Parent.ColumnDefinitions
    True ($columns[0].MinWidth -ge 100 -and $columns[2].MinWidth -ge 300) 'so do the results list and the details'
    # resizing the sidebar is a matter of changing its column, which the divider does
    $ui.SplitSide.Parent.ColumnDefinitions[0].Width = New-Object System.Windows.GridLength 300
    Equal $ui.SplitSide.Parent.ColumnDefinitions[0].Width.Value 300
}
AppTest 'the sidebar switches pages' {
    $ui.NavGroups.IsChecked = $true
    Equal ('' + $ui.PanelGroups.Visibility) 'Visible'
    Equal ('' + $ui.PanelUsers.Visibility) 'Collapsed'
    $ui.NavPwGen.IsChecked = $true
    Equal ('' + $ui.PanelPwGen.Visibility) 'Visible'
    True ($ui.TxtGenOut.Text.Length -eq 16) 'the password page starts with a generated password'
    $ui.NavComputers.IsChecked = $true
    Equal ('' + $ui.PanelComputers.Visibility) 'Visible'
    Equal ('' + $ui.PanelPwGen.Visibility) 'Collapsed'
    $ui.NavNet.IsChecked = $true
    Equal ('' + $ui.PanelNet.Visibility) 'Visible'
    Equal ('' + $ui.PanelComputers.Visibility) 'Collapsed'
    $ui.NavTree.IsChecked = $true
    Equal ('' + $ui.PanelTree.Visibility) 'Visible'
    Equal ('' + $ui.PanelNet.Visibility) 'Collapsed'
    $ui.NavUsers.IsChecked = $true
    Equal ('' + $ui.PanelUsers.Visibility) 'Visible'
    Equal ('' + $ui.PanelNet.Visibility) 'Collapsed'
}

Write-Host 'User lookup'
AppTest 'a search lists matches and opens the only one' {
    $ui.TxtSearch.Text = 'riv(era'
    Click $ui.BtnSearch
    True ($script:Fake.Searches[0].Filter -like '*(anr=riv\28era)*') "the search text is escaped: $($script:Fake.Searches[0].Filter)"
    Equal $ui.TxtResultCount.Text 'Results (1)'
    Equal $ui.TxtDisplayName.Text 'Jordan Rivera'
    Equal ('' + $ui.DetailGrid.Visibility) 'Visible'
    Equal $ui.ChipEnabledText.Text 'Enabled'
    Equal $ui.ChipLockedText.Text 'LOCKED OUT'
    True ($ui.ChipPwdText.Text -like 'Password expires *') $ui.ChipPwdText.Text
    True ((Plain $ui.TxtMeta.Text) -like 'Last logon: *Password set: *Bad pwd count: 5') $ui.TxtMeta.Text
    True ($ui.TxtMeta.Text -match "Last$([char]0xA0)logon:.*\S {5}Password$([char]0xA0)set:") 'the line can wrap between facts but not inside one'
    Equal $ui.TxtDn.Text 'DN: CN=Jordan Rivera,OU=Staff,DC=example,DC=com' 'the whole distinguished name, the account''s own name included'
    True $ui.BtnUnlock.IsEnabled 'Unlock is offered for a locked account'
    Equal ((@($ui.LbGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Facilities Management, VPN Users'
    Equal $ui.TxtStatus.Text '1 result(s).'
}
AppTest 'the distinguished name is shown whole, even when names in it contain commas' {
    $script:Fake.Jordan.distinguishedName = 'CN=Rivera\, Jordan,OU=Staff\, Field Offices,OU=Users,DC=example,DC=com'
    $script:Fake.Jordan.memberOf = @('CN=Managers\, West,OU=Groups,DC=example,DC=com', 'CN=VPN Users,OU=Groups,DC=example,DC=com')
    Load-User 'jrivera'
    Equal $ui.TxtDn.Text 'DN: CN=Rivera\, Jordan,OU=Staff\, Field Offices,OU=Users,DC=example,DC=com' 'nothing is cut: not the name, not the OUs'
    Equal ((@($ui.LbGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ' / ') 'Managers, West / VPN Users'
    Equal ('' + $ui.TxtDn.TextWrapping) 'Wrap' 'a long path wraps instead of being cut off'
}
AppTest 'a search with no match says so' {
    $ui.TxtSearch.Text = 'nobody'
    Click $ui.BtnSearch
    Equal $ui.TxtResultCount.Text 'Results (0)'
    Equal $ui.TxtStatus.Text '0 result(s).'
    Equal ('' + $ui.DetailGrid.Visibility) 'Hidden'
}
AppTest 'Unlock clears the lockout' {
    Load-User 'jrivera'
    Click $ui.BtnUnlock
    $entry = $script:Fake.Entries[$userDn]
    Equal $entry.Properties['lockoutTime'].Value 0
    Equal $entry.Commits 1
    Equal (StatusColour) $Green
}
AppTest 'Disable asks first; Enable does not' {
    Load-User 'jrivera'
    $entry = $script:Fake.Entries[$userDn]
    Equal $ui.BtnToggleEnabled.Content 'Disable'
    $script:Fake.Answer = $false
    Click $ui.BtnToggleEnabled
    Equal $entry.Commits 0 'answering No changes nothing'
    True ($script:Fake.Confirms[0] -like "Disable account 'jrivera'*") $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    Click $ui.BtnToggleEnabled
    Equal $entry.Properties['userAccountControl'].Value 514 'the disabled bit is set'
    # the directory now reports it disabled
    $script:Fake.Jordan.userAccountControl = 514
    Load-User 'jrivera'
    Equal $ui.ChipEnabledText.Text 'Disabled'
    Equal $ui.BtnToggleEnabled.Content 'Enable'
    $before = $script:Fake.Confirms.Count
    Click $ui.BtnToggleEnabled
    Equal $entry.Properties['userAccountControl'].Value 512 'and cleared again'
    Equal $script:Fake.Confirms.Count $before 'enabling is not confirmed'
}
AppTest 'must-change-at-next-logon is set with pwdLastSet 0 and cleared with -1' {
    Load-User 'jrivera'
    $entry = $script:Fake.Entries[$userDn]
    Equal $ui.BtnToggleMustChange.Content 'Require Change at Logon'
    Click $ui.BtnToggleMustChange
    Equal $entry.Properties['pwdLastSet'].Value 0
    $script:Fake.Jordan.pwdLastSet = [long]0
    Load-User 'jrivera'
    Equal $ui.ChipPwdText.Text 'Must change password at next logon'
    Equal $ui.BtnToggleMustChange.Content 'Clear Must-Change Flag'
    Click $ui.BtnToggleMustChange
    Equal $entry.Properties['pwdLastSet'].Value -1
}
AppTest 'a password reset refuses short passwords, then sets it' {
    Load-User 'jrivera'
    $entry = $script:Fake.Entries[$userDn]
    Click $ui.BtnResetPwd
    Equal ('' + $ui.ResetArea.Visibility) 'Visible'
    True ($ui.TxtNewPwd.Text.Length -eq 16) 'a password is suggested'
    $ui.TxtNewPwd.Text = 'short'
    Click $ui.BtnSetPwd
    Equal $entry.Calls.Count 0 'nothing is sent for a short password'
    Equal (StatusColour) $Red
    $ui.TxtNewPwd.Text = 'Correct-Horse-9'
    Tick $ui.ChkMustChange $true
    Click $ui.BtnSetPwd
    Equal ($entry.Calls -join ' | ') 'SetPassword:Correct-Horse-9'
    Equal $entry.Properties['pwdLastSet'].Value 0 'and the user must change it at next logon'
    Click $ui.BtnCopyPwd
    Equal $script:Fake.Clipboard $ui.TxtNewPwd.Text
}
AppTest 'a write the directory refuses is reported, not swallowed' {
    Load-User 'jrivera'
    $script:Fake.Entries[$userDn].FailCommit = $true
    Click $ui.BtnUnlock
    Equal (StatusColour) $Red
    True ($ui.TxtStatus.Text -like '*unwilling to process*') $ui.TxtStatus.Text
}

AppTest 'the Groups tab takes the account out of the groups selected there' {
    Load-User 'jrivera'
    $vpn = 'CN=VPN Users,OU=Groups,DC=example,DC=com'
    Equal $ui.TxtUserGroupCount.Text '2 group(s)'
    True (-not $ui.BtnLeaveGroups.IsEnabled) 'nothing to remove until a group is selected'
    $ui.LbGroups.SelectedIndex = 1
    True $ui.BtnLeaveGroups.IsEnabled 'selecting a group offers Remove'
    $script:Fake.Answer = $false
    Click $ui.BtnLeaveGroups
    True (-not $script:Fake.Entries.ContainsKey($vpn)) 'answering No removes nothing'
    True ($script:Fake.Confirms[0] -like 'Remove jrivera from 1 group(s)?*VPN Users') $script:Fake.Confirms[0]

    $script:Fake.Answer = $true
    $script:Fake.Jordan.memberOf = @('CN=Facilities Management,OU=Groups,DC=example,DC=com')     # what the directory reports afterwards
    Click $ui.BtnLeaveGroups
    Equal ($script:Fake.Entries[$vpn].Calls -join ' | ') "Remove:LDAP://$userDn"
    Equal ((@($ui.LbGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Facilities Management' 'the list is re-read'
    Equal $ui.TxtStatus.Text 'jrivera removed from 1 group(s).'

    # a refusal from the directory is reported
    $ui.LbGroups.SelectedIndex = 0
    $fm = New-Object AdqaTest.Entry; $fm.FailInvoke = $true
    $script:Fake.Entries['CN=Facilities Management,OU=Groups,DC=example,DC=com'] = $fm
    Click $ui.BtnLeaveGroups
    Equal (StatusColour) $Red
    True ($ui.TxtStatus.Text -like 'jrivera removed from 0 group(s); 1 failed - Facilities Management:*Access is denied*') $ui.TxtStatus.Text
}
AppTest 'the Groups tab finds groups and adds the account to the ones selected' {
    Add-Groups
    Load-User 'jrivera'
    $west = $script:West.distinguishedName
    Equal ('' + $ui.LbUserGroupResults.Visibility) 'Collapsed' 'no list of results until there are some'
    True (-not $ui.BtnUserJoinGroups.IsEnabled) 'nothing to add to yet'
    $ui.TxtUserGroupSearch.Text = 'west'
    Click $ui.BtnUserGroupSearch
    Equal ('' + $ui.LbUserGroupResults.Visibility) 'Visible'
    Equal ((@($ui.LbUserGroupResults.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Sales-West Region folder permissions'
    True ($ui.TxtStatus.Text -like '1 group(s) found. Select the ones to add jrivera to*') $ui.TxtStatus.Text
    $ui.LbUserGroupResults.SelectedIndex = 0
    True $ui.BtnUserJoinGroups.IsEnabled 'selecting one offers Add'
    $script:Fake.Answer = $false
    Click $ui.BtnUserJoinGroups
    True (-not $script:Fake.Entries.ContainsKey($west)) 'answering No adds nothing'
    True ($script:Fake.Confirms[0] -like 'Add jrivera to 1 group(s)?*Sales-West Region folder permissions') $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    $script:Fake.Jordan.memberOf = @($script:Fake.Jordan.memberOf) + $west       # what the directory reports afterwards
    Click $ui.BtnUserJoinGroups
    Equal (@($script:Fake.Entries[$west].Properties['member']) -join ' | ') $userDn
    Equal $script:Fake.Entries[$west].Commits 1
    Equal ((@($ui.LbGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ' / ') 'Facilities Management / Sales-West Region folder permissions / VPN Users' 'the list is re-read'
    Equal $ui.TxtStatus.Text 'jrivera added to 1 group(s).'
    Equal $script:Fake.Entries[$pcDn].Commits 0 'the computer open on the other page is untouched'

    $ui.TxtUserGroupSearch.Text = 'no such group'
    Click $ui.BtnUserGroupSearch
    Equal ('' + $ui.LbUserGroupResults.Visibility) 'Collapsed' 'no results, no empty list'
    Equal $ui.TxtStatus.Text "No group matches 'no such group'."
}
AppTest 'the primary group is listed with the others, and is not removed by mistake' {
    Add-PrimaryGroups
    Load-User 'jrivera'
    Equal ((@($ui.LbGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ' / ') 'Domain Users  (primary group) / Facilities Management / VPN Users'
    Equal $ui.TxtUserGroupCount.Text '3 group(s)'
    True (@($script:Fake.Searches | Where-Object { $_.Filter -like '*(objectSid=S-1-5-21-1111-2222-3333-513)*' }).Count -ge 1) 'found from the domain part of the account''s SID and its primary group number'
    $ui.LbGroups.SelectedIndex = 0
    Click $ui.BtnLeaveGroups
    True ($ui.TxtStatus.Text -like "That is jrivera's primary group, which cannot be removed here*") $ui.TxtStatus.Text
    Equal $script:Fake.Confirms.Count 0 'it does not even ask'
    $ui.LbGroups.SelectAll()
    Click $ui.BtnLeaveGroups
    True ($script:Fake.Confirms[0] -like 'Remove jrivera from 2 group(s)?*Facilities Management, VPN Users') "selected along with others, only the others go: $($script:Fake.Confirms[0])"
    True (-not $script:Fake.Entries.ContainsKey('CN=Domain Users,CN=Users,DC=example,DC=com')) 'the primary group is left alone'

    Load-Computer $pcDn
    Equal ((@($ui.LbCompGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ' / ') 'Domain Computers  (primary group) / Kiosk PCs / Wired 802.1X'
    # a computer in no other group still shows the one it is in
    $script:Fake.Computer.Remove('memberOf')
    Load-Computer $pcDn
    Equal ((@($ui.LbCompGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ' / ') 'Domain Computers  (primary group)'
    Equal $ui.TxtCompGroupCount.Text '1 group(s)'
}

Write-Host 'Attribute editor'
AppTest 'the Attributes tab lists what is set, and everything when asked' {
    Load-User 'jrivera'
    $shown = Rows $ui.DgAttrs | ForEach-Object { $_.Name }
    True ($shown -contains 'title' -and $shown -contains 'sAMAccountName') 'set attributes are listed, spelled as the schema spells them'
    True ($shown -notcontains 'description') 'unset ones are hidden to begin with'
    Tick $ui.ChkAttrAll $true
    Equal (Rows $ui.DgAttrs | Where-Object { $_.Name -eq 'description' }).Value '<not set>'
    Equal (Attr 'badPwdCount').Access 'read-only' 'attributes this account may not write are marked'
    Equal (Attr 'title').Access ''
    Equal (Attr 'objectGUID').Value '8a1f4f0e-5d3c-4c3a-9b0a-0123456789ab'
    $ui.TxtAttrFilter.Text = 'facil'
    Equal ((Rows $ui.DgAttrs | ForEach-Object { $_.Name }) -join ', ') 'department, memberOf, title' 'the filter looks in names and values'
    Tick $ui.ChkAttrAll $false
    $ui.TxtAttrFilter.Text = 'desc'
    Equal (Rows $ui.DgAttrs).Count 0 'the filter respects the unset box'
}
AppTest 'editing a text attribute asks, writes it and reloads the account' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'title')
    Equal ('' + $ui.AttrEditor.Visibility) 'Visible'
    Equal $ui.TxtAttrEditName.Text 'title   on jrivera'
    Equal $ui.TxtAttrEditInfo.Text 'Text.  One value.'
    Equal $ui.TxtAttrEditValue.Text 'Facilities Coordinator'
    True ((LastSearch).Scope -eq 'Base' -and (LastSearch).Base -eq $userDn) 'the stored value is read from the account itself'

    $ui.TxtAttrEditValue.Text = '  Senior Facilities Coordinator  '
    $script:Fake.Answer = $false
    Click $ui.BtnAttrSave
    Equal $script:Fake.Entries[$userDn].Commits 0 'answering No writes nothing'
    Equal ('' + $ui.AttrEditor.Visibility) 'Visible' 'and the editor stays open'
    True ($script:Fake.Confirms[0] -like "Change title on jrivera?*From:  Facilities Coordinator*To:      Senior Facilities Coordinator") $script:Fake.Confirms[0]

    $script:Fake.Answer = $true
    $script:Fake.Jordan.title = 'Senior Facilities Coordinator'      # what the directory will report afterwards
    Click $ui.BtnAttrSave
    Equal $script:Fake.Entries[$userDn].Properties['title'].Value 'Senior Facilities Coordinator'
    Equal $script:Fake.Entries[$userDn].Commits 1
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'
    Equal (Attr 'title').Value 'Senior Facilities Coordinator' 'the table shows the new value'
    Equal $ui.TxtStatus.Text 'Changed title on jrivera.'
}
AppTest 'saving without a change writes nothing' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'title')
    Click $ui.BtnAttrSave
    Equal $script:Fake.Entries[$userDn].Commits 0
    Equal $script:Fake.Confirms.Count 0 'and does not ask'
    Equal $ui.TxtStatus.Text 'Nothing was changed.'
}
AppTest 'read-only, binary and date-time attributes are refused with a reason' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'badPwdCount')
    True ($ui.TxtStatus.Text -like 'badPwdCount is read-only*') $ui.TxtStatus.Text
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'
    Show-AttrEditor (Attr 'thumbnailPhoto')
    True ($ui.TxtStatus.Text -like '*binary data*') $ui.TxtStatus.Text
    Show-AttrEditor (Attr 'whenCreated')
    True ($ui.TxtStatus.Text -like '*date-and-time*') $ui.TxtStatus.Text
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'
    Equal $script:Fake.Entries[$userDn].Commits 0
}
AppTest 'values are checked: one line for single values, TRUE/FALSE, whole numbers' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'title')
    $ui.TxtAttrEditValue.Text = "One`r`nTwo"
    Click $ui.BtnAttrSave
    True ($ui.TxtStatus.Text -like '*holds one value*') $ui.TxtStatus.Text
    Click $ui.BtnAttrCancel
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'

    Show-AttrEditor (Attr 'msNPAllowDialin')
    Equal $ui.TxtAttrEditInfo.Text 'TRUE or FALSE.  One value.'
    $ui.TxtAttrEditValue.Text = 'perhaps'
    Click $ui.BtnAttrSave
    True ($ui.TxtStatus.Text -like '*TRUE or FALSE*') $ui.TxtStatus.Text
    $ui.TxtAttrEditValue.Text = 'true'
    Click $ui.BtnAttrSave
    True ($script:Fake.Entries[$userDn].Properties['msNPAllowDialin'].Value -eq $true) 'stored as a real boolean'

    Show-AttrEditor (Attr 'userAccountControl')
    Equal $ui.TxtAttrEditValue.Text '512'
    $ui.TxtAttrEditValue.Text = '66048'
    Click $ui.BtnAttrSave
    Equal $script:Fake.Entries[$userDn].Properties['userAccountControl'].Value 66048
    Equal $script:Fake.Entries[$userDn].Commits 2
}
AppTest 'several values go in one per line, and Clear Value removes them' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'otherTelephone')
    Equal $ui.TxtAttrEditInfo.Text 'Text.  Can hold several values: one per line.'
    Equal $ui.TxtAttrEditValue.Text ''
    $ui.TxtAttrEditValue.Text = "555-0101`r`n`r`n 555-0102 "
    Click $ui.BtnAttrSave
    Equal (@($script:Fake.Entries[$userDn].Properties['otherTelephone']) -join ' | ') '555-0101 | 555-0102'

    $script:Fake.Jordan.otherTelephone = @('555-0101', '555-0102')
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'otherTelephone')
    Equal $ui.TxtAttrEditValue.Text "555-0101`r`n555-0102"
    Click $ui.BtnAttrClear
    Equal $script:Fake.Entries[$userDn].Properties['otherTelephone'].Count 0 'cleared'
    True ($script:Fake.Confirms[$script:Fake.Confirms.Count - 1] -like '*To:      <not set>') 'the confirmation says it will be unset'
}
AppTest 'a date typed into a date attribute is stored as a 64-bit time' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'accountExpires')
    True ($ui.TxtAttrEditInfo.Text -like '*or a date such as*') $ui.TxtAttrEditInfo.Text
    $ui.TxtAttrEditValue.Text = '12/31/2027'
    Click $ui.BtnAttrSave
    $stored = $script:Fake.Entries[$userDn].Properties['accountExpires'].Value
    True ($null -ne $stored) "a value was stored (status: $($ui.TxtStatus.Text))"
    $get = [System.Reflection.BindingFlags]::GetProperty
    $high = [long]$stored.GetType().InvokeMember('HighPart', $get, $null, $stored, $null)
    $low  = [long]$stored.GetType().InvokeMember('LowPart',  $get, $null, $stored, $null)
    if ($low -lt 0) { $low += 4294967296 }
    Equal (($high -shl 32) + $low) ([datetime]'12/31/2027').ToFileTime() "the two halves make up the date (stored as $($stored.GetType().FullName); PowerShell sees HighPart '$($stored.HighPart)' LowPart '$($stored.LowPart)')"
}
AppTest 'changing the logon name reloads the account under its new name' {
    Load-User 'jrivera'
    Show-AttrEditor (Attr 'sAMAccountName')
    $ui.TxtAttrEditValue.Text = 'jordan.rivera'
    $script:Fake.Jordan.sAMAccountName = 'jordan.rivera'
    Rule 'sAMAccountName=jordan.rivera\)\)$' { New-Result $script:Fake.Jordan }
    Click $ui.BtnAttrSave
    Equal $script:CurrentSam 'jordan.rivera'
    Equal $ui.TxtStatus.Text 'Changed sAMAccountName on jordan.rivera.'
}

Write-Host 'Domain controller'
AppTest 'the title line names the DC and follows it when Windows switches' {
    Equal $ui.TxtDc.Text 'dc02.example.com'
    Equal $ui.TxtDcNote.Text '(site HQ, automatic)'
    $script:Fake.AutoDc = 'dc03.example.com'
    Load-User 'jrivera'                              # any finished action re-checks
    Equal $ui.TxtDc.Text 'dc03.example.com'
    True ($ui.TxtDcNote.Text -match '^\(site Branch, automatic, switched from dc02 at \d\d:\d\d\)$') $ui.TxtDcNote.Text
    $script:Fake.AutoDc = $null
    Load-User 'jrivera'
    Equal $ui.TxtDc.Text 'no domain controller is answering'
    Equal (('' + $ui.TxtDc.Foreground).ToUpperInvariant()) $Red
}
AppTest 'change lists every DC with its site; picking one pins the session to it' {
    Rule '8192' @((New-Result @{ dNSHostName = 'dc03.example.com' }), (New-Result @{ dNSHostName = 'dc01.example.com' }), (New-Result @{ dNSHostName = 'dc02.example.com' }))
    Rule 'objectClass=server' @(
        (New-Result @{ dNSHostName = 'dc01.example.com'; distinguishedName = 'CN=DC01,CN=Servers,CN=HQ,CN=Sites,CN=Configuration,DC=example,DC=com' }),
        (New-Result @{ dNSHostName = 'dc03.example.com'; distinguishedName = 'CN=DC03,CN=Servers,CN=Branch,CN=Sites,CN=Configuration,DC=example,DC=com' })
    ) 'CN=Sites'
    Click $ui.BtnDcChange
    Equal ('' + $ui.DcPicker.Visibility) 'Visible'
    Equal ((@($ui.LbDcs.ItemsSource) | ForEach-Object { "$($_.Name) [$($_.Note)]" }) -join ' / ') 'Automatic [let Windows choose, and switch if needed] / dc01.example.com [site HQ] / dc02.example.com [] / dc03.example.com [site Branch]'
    Equal $ui.LbDcs.SelectedIndex 0 'Automatic is selected while nothing is pinned'

    $ui.TxtDcFilter.Text = 'branch'
    Equal ((@($ui.LbDcs.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Automatic, dc03.example.com' 'the filter narrows the list but keeps Automatic'
    $ui.LbDcs.SelectedIndex = 1
    Click $ui.BtnDcUse
    Equal ('' + $ui.DcPicker.Visibility) 'Collapsed'
    Equal $script:LdapPrefix 'LDAP://dc03.example.com/'
    Equal $ui.TxtDc.Text 'dc03.example.com'
    Equal $ui.TxtDcNote.Text '(site Branch, chosen by you)'
    Equal $ui.TxtStatus.Text 'Now using dc03.example.com for this session.'

    # one that does not answer is refused and nothing changes
    $script:Fake.Down = @('dc01.example.com')
    Click $ui.BtnDcChange
    Equal $ui.LbDcs.SelectedIndex 3 'the pinned DC is selected when the list reopens'
    $ui.LbDcs.SelectedIndex = 1
    Click $ui.BtnDcUse
    Equal $script:LdapPrefix 'LDAP://dc03.example.com/'
    True ($ui.TxtStatus.Text -like 'dc01.example.com is not answering*') $ui.TxtStatus.Text
    Equal ('' + $ui.DcPicker.Visibility) 'Visible' 'the list stays open to pick another'

    # back to automatic
    $ui.LbDcs.SelectedIndex = 0
    Click $ui.BtnDcUse
    Equal $script:LdapPrefix 'LDAP://'
    Equal $ui.TxtDc.Text 'dc02.example.com'
    Equal $ui.TxtDcNote.Text '(site HQ, automatic)'
}
AppTest 'Cancel leaves the DC as it was' {
    Click $ui.BtnDcChange
    Click $ui.BtnDcCancel
    Equal ('' + $ui.DcPicker.Visibility) 'Collapsed'
    Equal $script:LdapPrefix 'LDAP://'
}

Write-Host 'Group lookup'
AppTest 'group search matches words anywhere in the name and shows members' {
    Add-Groups
    $ui.TxtGroupSearch.Text = 'west folder'
    Click $ui.BtnGroupSearch
    True ((LastSearch).Filter -like '*(cn=*west folder*)*' -or $script:Fake.Searches[0].Filter -like '*(cn=*west folder*)*') 'the whole phrase is tried'
    True ($script:Fake.Searches[0].Filter -like '*(&(cn=*west*)(cn=*folder*))*') "and each word separately: $($script:Fake.Searches[0].Filter)"
    Equal $ui.TxtGroupCount.Text 'Results (1)'
    Equal $ui.TxtGroupName.Text 'Sales-West Region folder permissions'
    Equal ((Rows $ui.DgMembers | ForEach-Object { "$($_.Name)/$($_.Type)" }) -join ', ') 'Jordan Rivera/user, Sam Okafor/user, West Contractors/group'
    Equal $ui.TxtMemberCount.Text '3 member(s)'
}
AppTest 'nested members can be included' {
    Add-Groups
    $ui.TxtGroupSearch.Text = 'management'
    Click $ui.BtnGroupSearch
    Equal $ui.TxtMemberCount.Text '2 member(s)'
    Tick $ui.ChkNested $true
    Equal $ui.TxtMemberCount.Text '3 member(s) (incl. nested)'
}
AppTest 'groups from several searches combine into one de-duplicated CSV' {
    Add-Groups
    $file = Join-Path ([System.IO.Path]::GetTempPath()) ("adqa-test-" + [guid]::NewGuid().ToString('N') + '.csv')
    try {
        $ui.TxtGroupSearch.Text = 'management'; Click $ui.BtnGroupSearch
        Click $ui.BtnAddToCombine
        $ui.TxtGroupSearch.Text = 'west'; Click $ui.BtnGroupSearch
        Click $ui.BtnAddToCombine
        Click $ui.BtnAddToCombine                      # adding the same group twice does nothing
        Equal $ui.TxtCombineCount.Text 'Combine list (2)'
        Equal $ui.BtnExportCombined.Content 'Export Combined CSV (2 groups)'
        $script:Fake.SavePath = $file
        Click $ui.BtnExportCombined
        Equal $script:Fake.SaveName 'combined-group-members.csv'
        $rows = @(Import-Csv $file)
        Equal (($rows | ForEach-Object { $_.Account }) -join ', ') 'dwhitfield, jrivera, sokafor, west-contractors' 'each member once, sorted by name'
        Equal (($rows[0].PSObject.Properties | ForEach-Object { $_.Name }) -join ', ') 'Name, Account, Email'
        Click $ui.BtnClearCombine
        Equal $ui.TxtCombineCount.Text 'Combine list (0)'
        True (-not $ui.BtnExportCombined.IsEnabled) 'nothing to export once cleared'
    } finally { Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue }
}
AppTest 'people gather in a pending list across searches and are added together' {
    Add-Groups
    Rule '\(anr=riv' (New-Result @{ displayName = 'Jordan Rivera'; sAMAccountName = 'jrivera'; distinguishedName = $userDn })
    $ui.TxtGroupSearch.Text = 'west'; Click $ui.BtnGroupSearch
    $groupDn = $script:West.distinguishedName

    $ui.TxtAddSearch.Text = 'whit'; Click $ui.BtnAddSearch
    Equal (@($ui.LbAddResults.ItemsSource)).Count 2
    $ui.LbAddResults.SelectAll()
    Click $ui.BtnAddToPending
    $ui.TxtAddSearch.Text = 'riv'; Click $ui.BtnAddSearch
    $ui.LbAddResults.SelectedIndex = 0
    Click $ui.BtnAddToPending
    Click $ui.BtnAddToPending                          # the same person twice counts once
    Equal $ui.TxtPendingCount.Text 'Pending to add (3)'
    Equal $ui.BtnAddMembers.Content 'Add Pending to Group (3)'

    $script:Fake.Answer = $false
    Click $ui.BtnAddMembers
    True (-not $script:Fake.Entries.ContainsKey($groupDn)) 'answering No adds nobody'
    $script:Fake.Answer = $true
    Click $ui.BtnAddMembers
    Equal (@($script:Fake.Entries[$groupDn].Properties['member']) -join ' | ') "CN=Dana Whitfield,OU=Staff,DC=example,DC=com | CN=Owen Whitaker,OU=Staff,DC=example,DC=com | $userDn"
    Equal $script:Fake.Entries[$groupDn].Commits 3
    Equal $ui.TxtPendingCount.Text 'Pending to add (0)'
    True (-not $ui.BtnAddMembers.IsEnabled) 'the button is off again'
}
AppTest 'computers can be found and added to a group as well as people' {
    Add-Groups
    $ui.TxtGroupSearch.Text = 'west'; Click $ui.BtnGroupSearch
    $ui.TxtAddSearch.Text = 'ws-01'; Click $ui.BtnAddSearch
    True ((LastSearch).Filter -like '*(|(&(objectCategory=person)(objectClass=user))(objectCategory=computer))*') "the search covers people and computers: $((LastSearch).Filter)"
    Equal ((@($ui.LbAddResults.ItemsSource) | ForEach-Object { "$($_.Name) $($_.Sam)" }) -join ', ') 'WS-0142 WS-0142$'
    $ui.LbAddResults.SelectedIndex = 0
    Click $ui.BtnAddToPending
    Click $ui.BtnAddMembers
    Equal (@($script:Fake.Entries[$script:West.distinguishedName].Properties['member']) -join ' | ') $pcDn
}

AppTest 'members can be removed from a group, but only direct ones' {
    Add-Groups
    $ui.TxtGroupSearch.Text = 'west'; Click $ui.BtnGroupSearch
    $groupDn = $script:West.distinguishedName
    True (-not $ui.BtnRemoveMembers.IsEnabled) 'nothing to remove until a member is selected'
    $sam = Rows $ui.DgMembers | Where-Object { $_.Account -eq 'sokafor' }
    $jordan = Rows $ui.DgMembers | Where-Object { $_.Account -eq 'jrivera' }
    # Selecting cells cannot be simulated: a grid that is never drawn does not track
    # them. So the removal itself is tested here, handed the members directly; the
    # step from a selection in the grid to this call is not covered.
    Tick $ui.ChkNested $true                             # reloads the list, nested members included
    Remove-SelectedMembers @($sam)
    True ($ui.TxtStatus.Text -like "Untick 'Include nested members' first*") $ui.TxtStatus.Text
    True (-not $script:Fake.Entries.ContainsKey($groupDn)) 'nothing is removed while nested members are showing'
    Tick $ui.ChkNested $false

    $script:Fake.Answer = $false
    Remove-SelectedMembers @($sam, $jordan)
    True (-not $script:Fake.Entries.ContainsKey($groupDn)) 'answering No removes nobody'
    True ($script:Fake.Confirms[0] -like "Remove 2 member(s) from 'Sales-West Region folder permissions'?*Sam Okafor, Jordan Rivera") $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    $script:LdapPrefix = 'LDAP://dc03.example.com/'       # as if a DC had been chosen
    Remove-SelectedMembers @($sam, $jordan)
    Equal ($script:Fake.Entries[$groupDn].Calls -join ' | ') "Remove:LDAP://dc03.example.com/CN=Sam Okafor,OU=Staff,DC=example,DC=com | Remove:LDAP://dc03.example.com/$userDn"
    Equal $ui.TxtStatus.Text '2 removed from Sales-West Region folder permissions.'
    $script:LdapPrefix = 'LDAP://'

    Remove-GroupMember -GroupDn $groupDn -MemberDn 'CN=Ops/Night Shift,OU=Staff,DC=example,DC=com'
    True ($script:Fake.Entries[$groupDn].Calls[2] -eq 'Remove:LDAP://CN=Ops\/Night Shift,OU=Staff,DC=example,DC=com') "a slash in a name is escaped: $($script:Fake.Entries[$groupDn].Calls[2])"
}

Write-Host 'Computer lookup'
AppTest 'a search lists computers and opens the only match' {
    $ui.NavComputers.IsChecked = $true
    $ui.TxtCompSearch.Text = 'ws-01(42$'
    Click $ui.BtnCompSearch
    True ($script:Fake.Searches[0].Filter -like '*(objectCategory=computer)*(cn=*ws-01\2842*)*') "escaped, and a trailing $ is dropped: $($script:Fake.Searches[0].Filter)"
    Equal $ui.TxtCompResultCount.Text 'Results (1)'
    Equal ((@($ui.LbCompResults.ItemsSource) | ForEach-Object { "$($_.Name) [$($_.Os)]" }) -join ', ') 'WS-0142 [Windows 11]'
    Equal ('' + $ui.CompDetail.Visibility) 'Visible'
    Equal $ui.TxtCompName.Text 'WS-0142'
    Equal $ui.TxtCompDns.Text 'ws-0142.example.com   |   WS-0142$'
    Equal $ui.ChipCompEnabledText.Text 'Enabled'
    Equal $ui.ChipCompSeenText.Text 'Active in the last two weeks'
    Equal $ui.ChipCompOsText.Text 'Windows 11 Enterprise  10.0 (22631)'
    True ((Plain $ui.TxtCompMeta.Text) -like 'Last logon: *Machine password set: *Created: Mar 5, 2024') $ui.TxtCompMeta.Text
    Equal (Plain $ui.TxtCompDesc.Text) 'Description: Front desk     Location: HQ, floor 2     Managed by: Jordan Rivera'
    Equal $ui.TxtCompDn.Text "DN: $pcDn"
    Equal ((@($ui.LbCompGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Kiosk PCs, Wired 802.1X'
    Equal $ui.TxtCompGroupCount.Text '2 group(s)'
    Equal $ui.TxtStatus.Text '1 computer(s) found.'
    True ((LastSearch).Scope -eq 'Base' -or ($script:Fake.Searches | Where-Object { $_.Base -eq $pcDn -and $_.Scope -eq 'Base' })) 'the computer is read by its own path'
}
AppTest 'several matches are listed and none is opened until one is picked' {
    $ui.TxtCompSearch.Text = 'srv'
    Click $ui.BtnCompSearch
    Equal ((@($ui.LbCompResults.ItemsSource) | ForEach-Object { "$($_.Name) [$($_.Os)]" }) -join ', ') 'SRV-APP02 [Server 2019], SRV-FILE01 [Server 2022]'
    Equal ('' + $ui.CompDetail.Visibility) 'Hidden'
    $ui.TxtCompSearch.Text = 'nothing-like-this'
    Click $ui.BtnCompSearch
    Equal $ui.TxtCompResultCount.Text 'Results (0)'
    Equal $ui.TxtStatus.Text '0 computer(s) found.'
}
AppTest 'a computer that has gone quiet, or never logged on, is flagged' {
    $script:Fake.Computer.lastLogonTimestamp = [long](Get-Date).AddDays(-40.5).ToFileTime()
    Load-Computer $pcDn
    Equal $ui.ChipCompSeenText.Text 'Last logon about 40 days ago'
    $script:Fake.Computer.lastLogonTimestamp = [long](Get-Date).AddDays(-200.5).ToFileTime()
    Load-Computer $pcDn
    Equal $ui.ChipCompSeenText.Text 'No logon for 200 days'
    $script:Fake.Computer.Remove('lastLogonTimestamp')
    $script:Fake.Computer.Remove('operatingSystem'); $script:Fake.Computer.Remove('operatingSystemVersion')
    $script:Fake.Computer.Remove('description'); $script:Fake.Computer.Remove('location'); $script:Fake.Computer.Remove('managedBy')
    Load-Computer $pcDn
    Equal $ui.ChipCompSeenText.Text 'Never logged on'
    Equal $ui.ChipCompOsText.Text 'Operating system not recorded'
    Equal ('' + $ui.TxtCompDesc.Visibility) 'Collapsed' 'no empty line where the description would be'
    True ((Plain $ui.TxtCompMeta.Text) -like 'Last logon: never*') $ui.TxtCompMeta.Text
}
AppTest 'Disable asks first; Enable does not' {
    Load-Computer $pcDn
    $entry = $script:Fake.Entries[$pcDn]
    Equal $ui.BtnCompToggleEnabled.Content 'Disable'
    $script:Fake.Answer = $false
    Click $ui.BtnCompToggleEnabled
    Equal $entry.Commits 0 'answering No changes nothing'
    True ($script:Fake.Confirms[0] -like "Disable computer account 'WS-0142'?*") $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    $script:Fake.Computer.userAccountControl = 4098              # what the directory reports afterwards
    Click $ui.BtnCompToggleEnabled
    Equal $entry.Properties['userAccountControl'].Value 4098 'the disabled bit is set'
    Equal $ui.ChipCompEnabledText.Text 'Disabled'
    Equal $ui.BtnCompToggleEnabled.Content 'Enable'
    Equal $ui.TxtStatus.Text 'WS-0142 disabled.'
    $before = $script:Fake.Confirms.Count
    $entry.Properties['userAccountControl'].Value = 4098
    Click $ui.BtnCompToggleEnabled
    Equal $entry.Properties['userAccountControl'].Value 4096 'and cleared again'
    Equal $script:Fake.Confirms.Count $before 'enabling is not confirmed'
    Equal $script:Fake.Entries[$userDn].Commits 0 'the user that happens to be loaded elsewhere is untouched'
}
AppTest 'the Attributes tab lists the computer''s attributes and edits them' {
    Load-User 'jrivera'                                  # a user is open on the other page throughout
    Load-Computer $pcDn
    $shown = Rows $ui.DgCompAttrs | ForEach-Object { $_.Name }
    True ($shown -contains 'operatingSystem' -and $shown -contains 'dNSHostName') 'set attributes are listed, spelled as the schema spells them'
    True ($shown -notcontains 'serialNumber') 'unset ones are hidden to begin with'
    Tick $ui.ChkCompAttrAll $true
    Equal (Rows $ui.DgCompAttrs | Where-Object { $_.Name -eq 'serialNumber' }).Value '<not set>'
    Equal (CompAttr 'operatingSystem').Access 'read-only'
    Equal (CompAttr 'location').Access ''
    $ui.TxtCompAttrFilter.Text = 'front'
    Equal ((Rows $ui.DgCompAttrs | ForEach-Object { $_.Name }) -join ', ') 'description' 'the filter looks in values too'
    True (@(Rows $ui.DgAttrs | Where-Object { $_.Name -eq 'title' }).Count -eq 1) 'the user page keeps its own table'

    Show-AttrEditor (CompAttr 'operatingSystem') 'Computer'
    True ($ui.TxtStatus.Text -like 'operatingSystem is read-only*') $ui.TxtStatus.Text
    Show-AttrEditor (CompAttr 'location') 'Computer'
    Equal ('' + $ui.AttrEditor.Visibility) 'Visible'
    Equal $ui.TxtAttrEditName.Text 'location   on WS-0142'
    Equal $ui.TxtAttrEditValue.Text 'HQ, floor 2'
    True ((LastSearch).Scope -eq 'Base' -and (LastSearch).Base -eq $pcDn) 'the stored value is read from the computer itself'
    $ui.TxtAttrEditValue.Text = 'HQ, floor 3'
    $script:Fake.Computer.location = 'HQ, floor 3'        # what the directory will report afterwards
    Click $ui.BtnAttrSave
    True ($script:Fake.Confirms[0] -like 'Change location on WS-0142?*From:  HQ, floor 2*To:      HQ, floor 3') $script:Fake.Confirms[0]
    Equal $script:Fake.Entries[$pcDn].Properties['location'].Value 'HQ, floor 3'
    Equal $script:Fake.Entries[$pcDn].Commits 1
    Equal $script:Fake.Entries[$userDn].Commits 0 'nothing is written to the user open on the other page'
    Equal ('' + $ui.AttrEditor.Visibility) 'Collapsed'
    Equal (CompAttr 'location').Value 'HQ, floor 3' 'the table shows the new value'
    Equal $ui.TxtStatus.Text 'Changed location on WS-0142.'

    # and the user page still edits the user
    Show-AttrEditor (Attr 'title')
    Equal $ui.TxtAttrEditName.Text 'title   on jrivera'
    $ui.TxtAttrEditValue.Text = 'Lead'
    Click $ui.BtnAttrSave
    Equal $script:Fake.Entries[$userDn].Properties['title'].Value 'Lead'
    Equal $script:Fake.Entries[$pcDn].Commits 1
}
AppTest 'the Groups tab takes the computer out of the groups selected there' {
    Load-Computer $pcDn
    True (-not $ui.BtnCompLeaveGroups.IsEnabled) 'nothing to remove until a group is selected'
    $ui.LbCompGroups.SelectedIndex = 0
    True $ui.BtnCompLeaveGroups.IsEnabled 'selecting a group offers Remove'
    $script:Fake.Answer = $false
    Click $ui.BtnCompLeaveGroups
    True (-not $script:Fake.Entries.ContainsKey($kioskDn)) 'answering No removes nothing'
    True ($script:Fake.Confirms[0] -like 'Remove WS-0142 from 1 group(s)?*Kiosk PCs') $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    $script:Fake.Computer.memberOf = @('CN=Wired 802.1X,OU=Groups,DC=example,DC=com')
    Click $ui.BtnCompLeaveGroups
    Equal ($script:Fake.Entries[$kioskDn].Calls -join ' | ') "Remove:LDAP://$pcDn"
    Equal ((@($ui.LbCompGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Wired 802.1X' 'the list is re-read'
    Equal $ui.TxtStatus.Text 'WS-0142 removed from 1 group(s).'

    # a refusal from the directory is reported
    $ui.LbCompGroups.SelectedIndex = 0
    $wired = New-Object AdqaTest.Entry; $wired.FailInvoke = $true
    $script:Fake.Entries['CN=Wired 802.1X,OU=Groups,DC=example,DC=com'] = $wired
    Click $ui.BtnCompLeaveGroups
    Equal (StatusColour) $Red
    True ($ui.TxtStatus.Text -like 'WS-0142 removed from 0 group(s); 1 failed - Wired 802.1X:*Access is denied*') $ui.TxtStatus.Text
}
AppTest 'the Groups tab finds groups and adds the computer to the ones selected' {
    Add-Groups
    Load-Computer $pcDn
    True (-not $ui.BtnCompJoinGroups.IsEnabled) 'nothing to add to until a group is found and selected'
    $ui.TxtCompGroupSearch.Text = 'management'
    Click $ui.BtnCompGroupSearch
    Equal ((@($ui.LbCompGroupResults.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Facilities Management'
    Equal ('' + $ui.LbCompGroupResults.Visibility) 'Visible'
    True (-not $ui.BtnCompJoinGroups.IsEnabled) 'found is not yet selected'
    $ui.LbCompGroupResults.SelectedIndex = 0
    True $ui.BtnCompJoinGroups.IsEnabled 'selecting one offers Add'
    $mgmt = $script:Mgmt.distinguishedName
    $script:Fake.Answer = $false
    Click $ui.BtnCompJoinGroups
    True (-not $script:Fake.Entries.ContainsKey($mgmt)) 'answering No adds nothing'
    True ($script:Fake.Confirms[0] -like 'Add WS-0142 to 1 group(s)?*Facilities Management') $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    $script:Fake.Computer.memberOf = @($kioskDn, $mgmt)        # what the directory reports afterwards
    Click $ui.BtnCompJoinGroups
    Equal (@($script:Fake.Entries[$mgmt].Properties['member']) -join ' | ') $pcDn
    Equal $script:Fake.Entries[$mgmt].Commits 1
    Equal ((@($ui.LbCompGroups.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Facilities Management, Kiosk PCs' 'the list is re-read'
    Equal $ui.TxtStatus.Text 'WS-0142 added to 1 group(s).'

    # a refusal (most often: already a member) is reported
    $script:Fake.Entries[$mgmt].FailCommit = $true
    $ui.LbCompGroupResults.SelectedIndex = 0
    Click $ui.BtnCompJoinGroups
    Equal (StatusColour) $Red
    True ($ui.TxtStatus.Text -like 'WS-0142 added to 0 group(s); 1 failed (it may already be a member) - Facilities Management:*') $ui.TxtStatus.Text
}
AppTest 'Test Ports carries the computer over to the Port Test page' {
    Load-Computer $pcDn
    Click $ui.BtnCompPorts
    Equal ('' + $ui.PanelPorts.Visibility) 'Visible'
    Equal ('' + $ui.PanelComputers.Visibility) 'Collapsed'
    True ([bool]$ui.NavPorts.IsChecked) 'the sidebar shows the page that is open'
    Equal $ui.TxtPortHosts.Text 'ws-0142.example.com'
    Equal $ui.TxtPortPorts.Text '135, 445, 3389, 5985'
    Equal $ui.TxtStatus.Text 'Port Test is filled in for ws-0142.example.com. Press Test.'
}

Write-Host 'Browse OUs'
AppTest 'the tree opens on the domain and lists its containers' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    Equal ('' + $ui.PanelTree.Visibility) 'Visible'
    Equal ('' + $ui.PanelUsers.Visibility) 'Collapsed'
    Equal $ui.TvOus.Items.Count 1
    $root = $ui.TvOus.Items[0]
    Equal $root.Header 'example.com'
    Equal $root.Tag 'DC=example,DC=com'
    True $root.IsExpanded 'the domain starts open'
    Equal (($root.Items | ForEach-Object { $_.Header }) -join ', ') 'Computers, Groups, Staff, Users, Workstations' 'its containers, in name order'
    $asked = $script:Fake.Searches | Where-Object { $_.Filter -like '*objectClass=organizationalUnit*' }
    Equal @($asked).Count 1 'the domain is read once'
    Equal $asked.Scope 'OneLevel' 'only what is directly inside'
    True ($asked.Filter -like '*(objectClass=container)*(!(showInAdvancedViewOnly=TRUE))*') "plain containers too, but not the advanced-view ones: $($asked.Filter)"
    Equal $ui.TxtOuName.Text 'Select a container on the left.'
    Equal $ui.TxtStatus.Text '5 container(s) under example.com.'
    # coming back to the page does not read it again
    $ui.NavUsers.IsChecked = $true
    $ui.NavTree.IsChecked = $true
    Equal @($script:Fake.Searches | Where-Object { $_.Filter -like '*objectClass=organizationalUnit*' }).Count 1
}
AppTest 'a container is read when it is opened, and only once' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    $staff = Node 'Staff'
    Equal $staff.Items.Count 1 'not read yet: one stand-in so it can be opened'
    True ($staff.Items[0] -is [string]) 'the stand-in is not a container'
    Expand-OuNode $staff
    Equal (($staff.Items | ForEach-Object { "$($_.Header) <$($_.Tag)>" }) -join ', ') 'Field Staff <OU=Field Staff,OU=Staff,DC=example,DC=com>'
    Equal (LastSearch).Base 'OU=Staff,DC=example,DC=com'
    $before = $script:Fake.Searches.Count
    Expand-OuNode $staff
    Equal $script:Fake.Searches.Count $before 'opening it again asks nothing'
    $groups = Node 'Groups'
    Expand-OuNode $groups
    Equal $groups.Items.Count 0 'a container with nothing inside loses its + sign'
}
AppTest 'selecting a container lists the users, computers and groups in it' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    Show-OuContents (Node 'Staff')
    Equal $ui.TxtOuName.Text 'Staff'
    Equal $ui.TxtOuDn.Text 'DN: OU=Staff,DC=example,DC=com'
    Equal ((Rows $ui.DgOu | ForEach-Object { "$($_.Name) [$($_.Type)] $($_.Account)" }) -join ' / ') 'Field Staff [OU]  / Dana Whitfield [user, disabled] dwhitfield / Jordan Rivera [user] jrivera / Northside Electric [contact] ' 'sub-containers first, then the objects'
    Equal $ui.TxtOuCount.Text '4 item(s)'
    Equal $ui.TxtStatus.Text '1 container(s) and 3 object(s) in Staff.'
    Equal (LastSearch).Scope 'OneLevel'
    Equal (LastSearch).Base 'OU=Staff,DC=example,DC=com'
    $ui.TxtOuFilter.Text = 'disabled'
    Equal ((Rows $ui.DgOu | ForEach-Object { $_.Name }) -join ', ') 'Dana Whitfield' 'the filter looks at the type too'
    Equal $ui.TxtOuCount.Text '1 of 4 item(s)'
    $ui.TxtOuFilter.Text = 'coordinator'
    Equal ((Rows $ui.DgOu | ForEach-Object { $_.Name }) -join ', ') 'Jordan Rivera' 'and at the description'

    Show-OuContents (Node 'Workstations')
    Equal $ui.TxtOuFilter.Text '' 'another container starts unfiltered'
    Equal ((Rows $ui.DgOu | ForEach-Object { "$($_.Name) [$($_.Type)]" }) -join ', ') 'WS-0142 [computer]'
    Show-OuContents (Node 'Users')
    Equal (Rows $ui.DgOu).Count 0
    Equal $ui.TxtStatus.Text '0 container(s) and 0 object(s) in Users.'
}
AppTest 'an object opens on the page for its kind' {
    Add-Tree
    Add-Groups
    $ui.NavTree.IsChecked = $true
    Show-OuContents (Node 'Staff')
    Open-DirectoryObject (Rows $ui.DgOu | Where-Object { $_.Name -eq 'Jordan Rivera' })
    Equal ('' + $ui.PanelUsers.Visibility) 'Visible'
    True ([bool]$ui.NavUsers.IsChecked) 'the sidebar follows'
    Equal $ui.TxtDisplayName.Text 'Jordan Rivera'
    Equal $script:CurrentDn $userDn

    Open-DirectoryObject (Rows $ui.DgOu | Where-Object { $_.Kind -eq 'contact' })
    True ($ui.TxtStatus.Text -like 'Northside Electric is a contact*') $ui.TxtStatus.Text
    Equal ('' + $ui.PanelUsers.Visibility) 'Visible' 'and nothing else changes'

    Show-OuContents (Node 'Workstations')
    Open-DirectoryObject (Rows $ui.DgOu | Where-Object { $_.Kind -eq 'computer' })
    Equal ('' + $ui.PanelComputers.Visibility) 'Visible'
    Equal $ui.TxtCompName.Text 'WS-0142'

    Show-OuContents (Node 'Groups')
    Open-DirectoryObject (Rows $ui.DgOu | Where-Object { $_.Name -eq 'Facilities Management' })
    Equal ('' + $ui.PanelGroups.Visibility) 'Visible'
    Equal $ui.TxtGroupName.Text 'Facilities Management'
    Equal $ui.TxtMemberCount.Text '2 member(s)'
    Equal ('' + $ui.PanelTree.Visibility) 'Collapsed'
    Equal (($ui.TvOus.Items[0].Items | ForEach-Object { $_.Header }) -join ', ') 'Computers, Groups, Staff, Users, Workstations' 'the tree is still there to come back to'
}
AppTest 'a sub-container opens from the list, and Up goes back' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    $staff = Node 'Staff'
    True (-not $ui.BtnOuUp.IsEnabled) 'nowhere to go up to before anything is open'
    Show-OuContents $staff
    $row = Rows $ui.DgOu | Where-Object { $_.Kind -eq 'container' }
    Equal "$($row.Name) <$($row.Dn)>" 'Field Staff <OU=Field Staff,OU=Staff,DC=example,DC=com>'
    Open-DirectoryObject $row
    Equal ('' + $ui.PanelTree.Visibility) 'Visible' 'going into a container stays on this page'
    Equal $ui.TxtOuName.Text 'Field Staff'
    Equal $ui.TxtOuDn.Text 'DN: OU=Field Staff,OU=Staff,DC=example,DC=com'
    Equal $ui.TxtStatus.Text '0 container(s) and 0 object(s) in Field Staff.'
    True $staff.IsExpanded 'the tree opens to show where that is'
    True $staff.Items[0].IsSelected 'and marks it'
    True $ui.BtnOuUp.IsEnabled 'Up is offered'
    Click $ui.BtnOuUp
    Equal $ui.TxtOuName.Text 'Staff'
    Click $ui.BtnOuUp
    Equal $ui.TxtOuName.Text 'example.com' 'up again reaches the domain'
    Equal ((Rows $ui.DgOu | ForEach-Object { "$($_.Name) [$($_.Type)]" }) -join ', ') 'Computers [container], Groups [OU], Staff [OU], Users [container], Workstations [OU]' 'which lists its containers'
    True (-not $ui.BtnOuUp.IsEnabled) 'and there is nothing above the domain'
}
AppTest 'containers can be pinned, and the pins are remembered' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    Equal ('' + $ui.PinArea.Visibility) 'Collapsed' 'no Pinned heading while nothing is pinned'
    True (-not $ui.BtnOuPin.IsEnabled) 'nothing to pin until a container is open'
    Show-OuContents (Node 'Workstations')
    Equal $ui.BtnOuPin.Content 'Pin'
    Click $ui.BtnOuPin
    Equal ('' + $ui.PinArea.Visibility) 'Visible'
    Equal $ui.BtnOuPin.Content 'Unpin'
    Equal $ui.TxtStatus.Text 'Workstations pinned. It stays at the top of the left pane.'
    $staff = Node 'Staff'
    Show-OuContents $staff
    Equal $ui.BtnOuPin.Content 'Pin' 'the button follows the container that is open'
    Open-DirectoryObject (Rows $ui.DgOu | Where-Object { $_.Kind -eq 'container' })
    Click $ui.BtnOuPin
    Equal ((@($ui.LbPins.ItemsSource) | ForEach-Object { "$($_.Name) in $($_.Where)" }) -join ', ') 'Workstations in example.com, Field Staff in Staff'
    Equal $ui.LbPins.SelectedIndex 1 'the pin that is open is marked'

    # what was written, and that another domain's pins in the same file are left alone
    $saved = @((ConvertFrom-Json ([System.IO.File]::ReadAllText($script:Fake.PinFile))) | ForEach-Object { $_ })
    Equal (($saved | ForEach-Object { "$($_.Domain): $($_.Dn)" }) -join ' | ') 'example.com: OU=Workstations,DC=example,DC=com | example.com: OU=Field Staff,OU=Staff,DC=example,DC=com'
    $other = [pscustomobject]@{ Domain = 'lab.example.net'; Name = 'Servers'; Dn = 'OU=Servers,DC=lab,DC=example,DC=net' }
    [System.IO.File]::WriteAllText($script:Fake.PinFile, (ConvertTo-Json -InputObject @(@($other) + $saved) -Depth 3))

    # a fresh start: the tree is read again, the pins come back from the file
    Click $ui.BtnTreeReload
    Equal ((@($ui.LbPins.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Workstations, Field Staff' 'only this domain''s pins are shown'
    Equal $ui.LbPins.SelectedIndex -1
    $ui.LbPins.SelectedIndex = 1                       # clicking a pin goes there
    Equal $ui.TxtOuName.Text 'Field Staff'
    Equal $ui.TxtOuDn.Text 'DN: OU=Field Staff,OU=Staff,DC=example,DC=com'
    True (Node 'Staff').IsExpanded 'the tree is opened down to it'
    Equal $ui.BtnOuPin.Content 'Unpin'
    Click $ui.BtnOuPin
    Equal ((@($ui.LbPins.ItemsSource) | ForEach-Object { $_.Name }) -join ', ') 'Workstations'
    Equal $ui.TxtStatus.Text 'Field Staff unpinned.'
    Remove-Pin (@($ui.LbPins.ItemsSource))[0]          # what the Delete key does
    Equal ('' + $ui.PinArea.Visibility) 'Collapsed' 'the heading goes when the last pin does'
    $left = @((ConvertFrom-Json ([System.IO.File]::ReadAllText($script:Fake.PinFile))) | ForEach-Object { $_ })
    Equal (($left | ForEach-Object { $_.Domain }) -join ', ') 'lab.example.net' 'the other domain''s pin is still in the file'
}
AppTest 'a pin the tree cannot reach still opens, and a broken pin file is ignored' {
    Add-Tree
    [System.IO.File]::WriteAllText($script:Fake.PinFile, '[{"Domain":"example.com","Name":"Lab PCs","Dn":"OU=Lab PCs,OU=Hidden,DC=example,DC=com"}]')
    Rule 'objectCategory=person\)\(objectCategory=computer\)\(objectCategory=group' (New-Result @{ name = 'LAB-01'; sAMAccountName = 'LAB-01$'; objectClass = @('top', 'person', 'user', 'computer'); userAccountControl = 4096; distinguishedName = 'CN=LAB-01,OU=Lab PCs,OU=Hidden,DC=example,DC=com' }) '^OU=Lab PCs,OU=Hidden,DC=example,DC=com$'
    $ui.NavTree.IsChecked = $true
    Equal ((@($ui.LbPins.ItemsSource) | ForEach-Object { "$($_.Name) in $($_.Where)" }) -join ', ') 'Lab PCs in Hidden'
    $ui.LbPins.SelectedIndex = 0
    Equal $ui.TxtOuName.Text 'Lab PCs' 'its contents are listed even though the tree has no Hidden to open'
    Equal ((Rows $ui.DgOu | ForEach-Object { $_.Name }) -join ', ') 'LAB-01'
    True (-not $ui.BtnOuUp.IsEnabled) 'with no place in the tree there is no Up'

    [System.IO.File]::WriteAllText($script:Fake.PinFile, 'not json at all {')
    Click $ui.BtnTreeReload
    Equal ('' + $ui.PinArea.Visibility) 'Collapsed' 'a file that cannot be read means no pins, not an error'
    Equal $ui.TxtStatus.Text '5 container(s) under example.com.'
}
AppTest 'Reload reads the tree afresh' {
    Add-Tree
    $ui.NavTree.IsChecked = $true
    Show-OuContents (Node 'Staff')
    Click $ui.BtnTreeReload
    Equal @($script:Fake.Searches | Where-Object { $_.Filter -like '*objectClass=organizationalUnit*' -and $_.Base -eq 'DC=example,DC=com' }).Count 2
    Equal $ui.TxtOuName.Text 'Select a container on the left.'
    Equal (Rows $ui.DgOu).Count 0
}

Write-Host 'Network adapters'
AppTest 'the page lists this machine''s adapters' {
    $ui.NavNet.IsChecked = $true
    Equal ('' + $ui.PanelNet.Visibility) 'Visible'
    $rows = @(Rows $ui.DgNet)       # @(): a machine with one adapter gives one row, not a list
    True ($rows.Count -ge 1) 'the machine running the tests has an adapter'
    True ([bool]$rows[0].Name) 'with a name'
    Equal $ui.TxtStatus.Text "$($rows.Count) adapter(s) on this computer."
    True ($ui.TxtNetNote.Text -like '*administrator*') $ui.TxtNetNote.Text
    True (-not $ui.BtnNetEdit.IsEnabled -and -not $ui.BtnNetToggle.IsEnabled) 'nothing to change until an adapter is selected'
    Equal $script:Fake.Netsh.Count 0 'looking at the page changes nothing'
}
AppTest 'IP settings open with what the adapter has now' {
    Add-Adapters
    $ui.NavNet.IsChecked = $true
    Equal ((Rows $ui.DgNet | ForEach-Object { "$($_.Name) $($_.Status)" }) -join ', ') 'Ethernet up, Ethernet 2 not connected, Wi-Fi disabled'
    Show-NetEditor (Adapter 'Ethernet')
    Equal ('' + $ui.NetEditor.Visibility) 'Visible'
    Equal $ui.TxtNetEditName.Text 'IP settings   of Ethernet'
    True ([bool]$ui.ChkNetDhcp.IsChecked -and [bool]$ui.ChkNetDnsAuto.IsChecked) 'automatic address and DNS are ticked'
    Equal "$($ui.TxtNetIp.Text) $($ui.TxtNetMask.Text) $($ui.TxtNetGw.Text) $($ui.TxtNetDns1.Text) $($ui.TxtNetDns2.Text)" '10.20.4.57 255.255.255.0 10.20.4.1 10.20.0.11 10.20.0.12'
    True (-not $ui.TxtNetIp.IsEnabled -and -not $ui.TxtNetDns1.IsEnabled) 'the boxes are greyed out while it is automatic'
    Click $ui.BtnNetApply
    Equal $script:Fake.Netsh.Count 0 'applying without a change runs nothing'
    Equal $ui.TxtStatus.Text 'Nothing was changed.'
    Equal ('' + $ui.NetEditor.Visibility) 'Collapsed'

    Show-NetEditor (Adapter 'Ethernet 2')
    True (-not [bool]$ui.ChkNetDhcp.IsChecked -and -not [bool]$ui.ChkNetDnsAuto.IsChecked) 'a fixed address shows as fixed'
    Equal "$($ui.TxtNetIp.Text) $($ui.TxtNetMask.Text) [$($ui.TxtNetGw.Text)] $($ui.TxtNetDns1.Text) [$($ui.TxtNetDns2.Text)]" '192.168.50.10 255.255.255.0 [] 192.168.50.1 []'
    True ($ui.TxtNetIp.IsEnabled -and $ui.TxtNetDns1.IsEnabled) 'and its boxes can be typed in'
    True (-not $ui.ChkNetDnsAuto.IsEnabled) 'automatic DNS is not offered with a fixed address'
    Click $ui.BtnNetCancel
    Equal ('' + $ui.NetEditor.Visibility) 'Collapsed'

    Show-NetEditor (Adapter 'Wi-Fi')
    Equal $ui.TxtStatus.Text 'Wi-Fi is disabled. Enable it first.'
    Equal ('' + $ui.NetEditor.Visibility) 'Collapsed'
}
AppTest 'a fixed address is checked, confirmed, then set with netsh' {
    Add-Adapters
    $ui.NavNet.IsChecked = $true
    Show-NetEditor (Adapter 'Ethernet')
    Tick $ui.ChkNetDhcp $false
    True ($ui.TxtNetIp.IsEnabled -and $ui.TxtNetDns1.IsEnabled) 'unticking DHCP opens the boxes, DNS included'
    $ui.TxtNetIp.Text = '10.20.4'
    Click $ui.BtnNetApply
    True ($ui.TxtStatus.Text -like "'10.20.4' is not an IPv4 address*") $ui.TxtStatus.Text
    Equal $script:Fake.Netsh.Count 0 'nothing runs for a bad address'
    Equal ('' + $ui.NetEditor.Visibility) 'Visible' 'and the editor stays open'

    $ui.TxtNetIp.Text = '10.20.4.99'; $ui.TxtNetMask.Text = '23'; $ui.TxtNetGw.Text = '10.20.4.1'
    $ui.TxtNetDns1.Text = '10.20.0.11'; $ui.TxtNetDns2.Text = ''
    $script:Fake.Answer = $false
    Click $ui.BtnNetApply
    Equal $script:Fake.Netsh.Count 0 'answering No runs nothing'
    $asked = $script:Fake.Confirms[0]
    True ($asked -like "Change the IPv4 settings of 'Ethernet'?*netsh interface ipv4 set address name=`"Ethernet`" source=static address=10.20.4.99 mask=255.255.254.0 gateway=10.20.4.1*netsh interface ipv4 set dnsservers*") "the question shows the exact commands: $asked"
    True ($asked -like '*the connection may drop*') 'and warns that a connected adapter may drop'

    $script:Fake.Answer = $true
    Click $ui.BtnNetApply
    Equal ($script:Fake.Netsh -join ' | ') 'interface ipv4 set address name="Ethernet" source=static address=10.20.4.99 mask=255.255.254.0 gateway=10.20.4.1 | interface ipv4 set dnsservers name="Ethernet" source=static address=10.20.0.11 register=primary validate=no'
    Equal $ui.TxtStatus.Text 'IPv4 settings of Ethernet changed.'
    Equal (StatusColour) $Green
    Equal ('' + $ui.NetEditor.Visibility) 'Collapsed'
}
AppTest 'going back to automatic, and what netsh says when it refuses' {
    Add-Adapters
    $ui.NavNet.IsChecked = $true
    Show-NetEditor (Adapter 'Ethernet 2')
    Tick $ui.ChkNetDhcp $true
    True $ui.ChkNetDnsAuto.IsEnabled 'automatic DNS is offered again'
    Tick $ui.ChkNetDnsAuto $true
    $script:Fake.NetshOutput = "`r`nThe requested operation requires elevation (Run as administrator).`r`n`r`n"
    Click $ui.BtnNetApply
    Equal ($script:Fake.Netsh -join ' | ') 'interface ipv4 set address name="Ethernet 2" source=dhcp | interface ipv4 set dnsservers name="Ethernet 2" source=dhcp'
    Equal $ui.TxtStatus.Text 'netsh reported: The requested operation requires elevation (Run as administrator).'
    Equal (StatusColour) $Red
    Equal ('' + $ui.NetEditor.Visibility) 'Visible' 'the editor stays open so it can be tried again'
    True ($script:Fake.Confirms[0] -notlike '*may drop*') 'no warning for an adapter that is not connected'

    # the administrator prompt answered No
    $script:Fake.NetshError = New-Object System.ComponentModel.Win32Exception 1223
    Click $ui.BtnNetApply
    Equal $ui.TxtStatus.Text 'Nothing was changed: the administrator prompt was cancelled.'
    $script:Fake.NetshError = $null; $script:Fake.NetshOutput = "Ok.`r`n"
    Click $ui.BtnNetApply
    Equal $ui.TxtStatus.Text 'IPv4 settings of Ethernet 2 changed.'
}
AppTest 'an adapter is disabled after a question, and enabled without one' {
    Add-Adapters
    $ui.NavNet.IsChecked = $true
    $script:Fake.Answer = $false
    Switch-Adapter (Adapter 'Ethernet')
    Equal $script:Fake.Netsh.Count 0 'answering No runs nothing'
    True ($script:Fake.Confirms[0] -like "Disable 'Ethernet'?*the network connection will be lost*") $script:Fake.Confirms[0]
    $script:Fake.Answer = $true
    Switch-Adapter (Adapter 'Ethernet')
    Equal $script:Fake.Netsh[0] 'interface set interface name="Ethernet" admin=disabled'
    Equal $ui.TxtStatus.Text 'Ethernet disabled.'
    $before = $script:Fake.Confirms.Count
    Switch-Adapter (Adapter 'Wi-Fi')
    Equal $script:Fake.Netsh[1] 'interface set interface name="Wi-Fi" admin=enabled'
    Equal $script:Fake.Confirms.Count $before 'enabling is not confirmed'
    Equal $ui.TxtStatus.Text 'Wi-Fi enabled.'
}
AppTest 'Network Connections is opened the ordinary way, and not at all as another account' {
    $ui.NavNet.IsChecked = $true
    Click $ui.BtnNetOpen
    Equal $script:Fake.Started.Count 1
    True ($script:Fake.Started[0] -like '*\System32\control.exe ncpa.cpl') $script:Fake.Started[0]
    True ($ui.TxtStatus.Text -like 'Network Connections opened.*') $ui.TxtStatus.Text

    # running as a separate administrator account: Windows would refuse, so it is not tried
    $script:Fake.AppUser = 'EXAMPLE\adm.jrivera'
    Click $ui.BtnNetOpen
    Equal $script:Fake.Started.Count 1 'nothing is started'
    True ($ui.TxtStatus.Text -like 'Windows opens Network Connections only for the account signed in to this PC (EXAMPLE\jrivera), and this app is running as EXAMPLE\adm.jrivera.*') $ui.TxtStatus.Text
    Equal (StatusColour) $Red
    # when the signed-in account cannot be told, it is simply tried
    $script:Fake.DesktopUser = ''
    Click $ui.BtnNetOpen
    Equal $script:Fake.Started.Count 2
}

Write-Host 'Port test'
AppTest 'the page fills in a sensible start and the presets work' {
    $ui.NavPorts.IsChecked = $true
    Equal ('' + $ui.PanelPorts.Visibility) 'Visible'
    Equal ('' + $ui.PanelUsers.Visibility) 'Collapsed'
    Equal $ui.TxtPortHosts.Text 'dc02.example.com' 'it starts with the domain controller in use'
    Equal $ui.TxtPortPorts.Text '53, 88, 135, 389, 445, 464, 636, 3268, 3269'
    Click $ui.BtnPortsWeb
    Equal $ui.TxtPortPorts.Text '80, 443'
    Click $ui.BtnPortsRemote
    Equal $ui.TxtPortPorts.Text '22, 3389, 5985, 5986'
    Click $ui.BtnPortsAd
    Equal $ui.TxtPortPorts.Text '53, 88, 135, 389, 445, 464, 636, 3268, 3269'
}
AppTest 'bad input is explained and nothing is tested' {
    $ui.TxtPortHosts.Text = ''; $ui.TxtPortPorts.Text = '389'
    Click $ui.BtnPortTest
    Equal $ui.TxtStatus.Text 'Enter at least one host name or IP address.'
    $ui.TxtPortHosts.Text = 'dc01.example.com'; $ui.TxtPortPorts.Text = 'ldap'
    Click $ui.BtnPortTest
    True ($ui.TxtStatus.Text -like "Port test failed: 'ldap' is not a port*") $ui.TxtStatus.Text
    $ui.TxtPortPorts.Text = '1-200'
    $ui.TxtPortHosts.Text = 'a b c'
    Click $ui.BtnPortTest
    True ($ui.TxtStatus.Text -like 'That is 600 checks; the limit is 256*') $ui.TxtStatus.Text
    Equal (Rows $ui.DgPorts).Count 0
}
AppTest 'a real test against this machine: open, not open, and a name that does not exist' {
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $spare = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $listener.Start(); $spare.Start()
    $open = $listener.LocalEndpoint.Port; $closed = $spare.LocalEndpoint.Port
    $spare.Stop()
    try {
        $script:PortTimeoutMs = 4000
        $ui.TxtPortHosts.Text = '127.0.0.1, no-such-host.invalid'
        $ui.TxtPortPorts.Text = "$open, $closed"
        Click $ui.BtnPortTest
        $rows = Rows $ui.DgPorts
        Equal (($rows | ForEach-Object { "$($_.Host):$($_.Port)" }) -join ' ') "127.0.0.1:$open 127.0.0.1:$closed no-such-host.invalid:$open no-such-host.invalid:$closed"
        Equal $rows[0].Result 'open'
        Equal $rows[0].Address '127.0.0.1'
        True ($rows[1].Result -like 'closed*' -or $rows[1].Result -like 'no answer*') "the silent port: $($rows[1].Result)"
        Equal $rows[2].Result 'name not found'
        Equal $rows[3].Result 'name not found'
        Equal $ui.TxtStatus.Text '1 of 4 open.'
    } finally { $listener.Stop() }
}

# ------------------------------------------------------------- screenshots --
if ($Screenshots) {
    Write-Host 'Screenshots (the real window, drawn by Windows, with stand-in data)'
    if ($onWindows -and -not (Test-Path -LiteralPath $Screenshots)) { New-Item -ItemType Directory -Path $Screenshots -Force | Out-Null }

    function Save-Screen([string]$Name) {
        # let the window finish laying itself out and drawing
        $Window.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::ApplicationIdle, [action] { })
        $root = $Window.Content
        $w = [int][Math]::Ceiling($root.ActualWidth); $h = [int][Math]::Ceiling($root.ActualHeight)
        if ($w -lt 100 -or $h -lt 100) { throw "The window has no size to draw ($w x $h)." }
        $bitmap = New-Object System.Windows.Media.Imaging.RenderTargetBitmap (($w * 2), ($h * 2), 192, 192, [System.Windows.Media.PixelFormats]::Pbgra32)
        # the window's own background first, then everything in it
        $back = New-Object System.Windows.Media.DrawingVisual
        $pen = $back.RenderOpen()
        $pen.DrawRectangle($Window.Background, $null, (New-Object System.Windows.Rect 0, 0, $w, $h))
        $pen.Close()
        $bitmap.Render($back)
        $bitmap.Render($root)
        $png = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $png.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bitmap))
        $file = [System.IO.File]::Create((Join-Path $Screenshots "$Name.png"))
        try { $png.Save($file) } finally { $file.Close() }
    }

    function Shot([string]$Name, [scriptblock]$Arrange, [int]$Width = 0, [int]$Height = 0) {
        $script:ShotName = $Name; $script:ShotBody = $Arrange; $script:ShotWidth = $Width; $script:ShotHeight = $Height
        Test "picture: $Name" -NeedsWindows {
            Reset-Fake
            # a long path, so the DN line has to wrap
            Add-Jordan @{ distinguishedName = 'CN=Jordan Rivera,OU=Field Staff,OU=Users,OU=Head Office,OU=Regions,DC=example,DC=com' }
            Add-Groups
            Add-Computer
            Add-PrimaryGroups
            . $app -NoShow -TestSetup $FakeSetup
            $ui.TxtWhoAmI.Text = 'Signed in as EXAMPLE\your.name'
            if ($script:ShotWidth) { $Window.Width = $script:ShotWidth }
            if ($script:ShotHeight) { $Window.Height = $script:ShotHeight }
            $Window.ShowActivated = $false
            $Window.Show()
            try { . $script:ShotBody; Save-Screen $script:ShotName }
            finally { $Window.Close() }
        }
    }

    Shot 'users' { $ui.TxtSearch.Text = 'riv'; Click $ui.BtnSearch }
    Shot 'users-groups' {
        $ui.TxtSearch.Text = 'riv'; Click $ui.BtnSearch
        $ui.TabsUser.SelectedIndex = 1
        $ui.TxtUserGroupSearch.Text = 'west'; Click $ui.BtnUserGroupSearch
        $ui.LbUserGroupResults.SelectedIndex = 0
    }
    Shot 'users-narrow' {
        # the hard case for the DN line: a name with a comma in it, in the smallest window
        $script:Fake.Jordan.distinguishedName = 'CN=Rivera\, Jordan,OU=Field Staff,OU=Users,OU=Head Office,OU=Regions,DC=corp,DC=example,DC=com'
        $script:Fake.Jordan.displayName = 'Rivera, Jordan'
        Load-User 'jrivera'
    } -Width 900
    Shot 'attribute-editor' {
        Load-User 'jrivera'
        Tick $ui.ChkAttrAll $true
        Show-AttrEditor (Attr 'title')
        $ui.TxtAttrEditValue.Text = 'Senior Facilities Coordinator'
    }
    Shot 'dc-picker' {
        Load-User 'jrivera'
        Rule '8192' @((New-Result @{ dNSHostName = 'dc01.example.com' }), (New-Result @{ dNSHostName = 'dc02.example.com' }), (New-Result @{ dNSHostName = 'dc03.example.com' }))
        Rule 'objectClass=server' @(
            (New-Result @{ dNSHostName = 'dc01.example.com'; distinguishedName = 'CN=DC01,CN=Servers,CN=HQ,CN=Sites,CN=Configuration,DC=example,DC=com' }),
            (New-Result @{ dNSHostName = 'dc02.example.com'; distinguishedName = 'CN=DC02,CN=Servers,CN=HQ,CN=Sites,CN=Configuration,DC=example,DC=com' }),
            (New-Result @{ dNSHostName = 'dc03.example.com'; distinguishedName = 'CN=DC03,CN=Servers,CN=Branch,CN=Sites,CN=Configuration,DC=example,DC=com' })
        ) 'CN=Sites'
        Click $ui.BtnDcChange
    }
    Shot 'groups' {
        $ui.NavGroups.IsChecked = $true
        $ui.TxtGroupSearch.Text = 'management'; Click $ui.BtnGroupSearch; Click $ui.BtnAddToCombine
        $ui.TxtGroupSearch.Text = 'west'; Click $ui.BtnGroupSearch; Click $ui.BtnAddToCombine
    }
    Shot 'computers' {
        $ui.NavComputers.IsChecked = $true
        $ui.TxtCompSearch.Text = 'ws-01'; Click $ui.BtnCompSearch
    }
    Shot 'computers-groups' {
        $ui.NavComputers.IsChecked = $true
        $ui.TxtCompSearch.Text = 'ws-01'; Click $ui.BtnCompSearch
        $ui.TabsComp.SelectedIndex = 1
        $ui.TxtCompGroupSearch.Text = 'management'; Click $ui.BtnCompGroupSearch
        $ui.LbCompGroupResults.SelectedIndex = 0
    }
    Shot 'computers-narrow' {
        # the smallest window, on the Groups tab: the list of groups must still be there
        $ui.NavComputers.IsChecked = $true
        $ui.TxtCompSearch.Text = 'ws-01'; Click $ui.BtnCompSearch
        $ui.TabsComp.SelectedIndex = 1
        $ui.TxtCompGroupSearch.Text = 'management'; Click $ui.BtnCompGroupSearch
        $Window.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::ApplicationIdle, [action] { })
        True ($ui.LbCompGroups.ActualHeight -ge 70) "the list of groups keeps its room: $($ui.LbCompGroups.ActualHeight)"
    } -Width 900 -Height 600
    Shot 'network-adapters' {
        Add-Adapters                       # stand-ins, so the picture does not show the test machine's own addresses
        $ui.NavNet.IsChecked = $true
        # the window is really drawn here, so a row can be selected the way a click would
        $ui.DgNet.SelectedIndex = 0
        True $ui.BtnNetEdit.IsEnabled 'selecting an adapter offers Change IP Settings'
        Equal $ui.BtnNetToggle.Content 'Disable'
        $ui.DgNet.SelectedIndex = 2
        Equal $ui.BtnNetToggle.Content 'Enable' 'a disabled adapter offers Enable'
        $ui.DgNet.SelectedIndex = 0
    }
    Shot 'network-settings' {
        Add-Adapters
        $ui.NavNet.IsChecked = $true
        $ui.DgNet.SelectedIndex = 1
        Click $ui.BtnNetEdit
        Equal $ui.TxtNetEditName.Text 'IP settings   of Ethernet 2' 'the button opens the selected adapter'
    }
    Shot 'browse-ous' {
        Add-Tree
        [System.IO.File]::WriteAllText($script:Fake.PinFile, '[{"Domain":"example.com","Name":"Workstations","Dn":"OU=Workstations,DC=example,DC=com"},{"Domain":"example.com","Name":"Field Staff","Dn":"OU=Field Staff,OU=Staff,DC=example,DC=com"}]')
        $ui.NavTree.IsChecked = $true
        $idle = { $Window.Dispatcher.Invoke([System.Windows.Threading.DispatcherPriority]::ApplicationIdle, [action] { }) }
        & $idle
        # drawn for real: opening and selecting happen the way clicks make them happen
        $staff = Node 'Staff'
        $staff.IsExpanded = $true
        Equal (($staff.Items | ForEach-Object { $_.Header }) -join ', ') 'Field Staff' 'opening a container reads what is inside it'
        $staff.IsSelected = $true
        & $idle
        Equal $ui.TxtOuName.Text 'Staff' 'selecting a container lists its contents'
        Equal (Rows $ui.DgOu).Count 4
        $before = $script:Fake.Searches.Count
        $ui.DgOu.SelectedIndex = 0
        True $ui.BtnOuOpen.IsEnabled 'selecting a row offers Open'
        Click $ui.BtnOuOpen                               # a sub-container: go into it
        & $idle
        Equal $ui.TxtOuName.Text 'Field Staff' 'Open on a sub-container goes into it'
        Equal $ui.LbPins.SelectedIndex 1 'and its pin is marked'
        Equal ($script:Fake.Searches.Count - $before) 2 'read once, not again when the tree selection follows'
        Click $ui.BtnOuUp
        & $idle
        Equal $ui.TxtOuName.Text 'Staff'
        True $staff.IsSelected 'the tree follows Up'
        $ui.DgOu.SelectedIndex = 2
    }
    Shot 'port-test' {
        $ui.NavPorts.IsChecked = $true
        $ui.TxtPortHosts.Text = 'dc02.example.com, fileserver01, 10.20.0.15'
        $ui.TxtPortPorts.Text = '389, 636, 445'
        $row = { param($h, $a, $p, $r) [pscustomobject]@{ Host = $h; Address = $a; Port = $p; Result = $r } }
        $ui.DgPorts.ItemsSource = @(
            (& $row 'dc02.example.com' '10.20.0.11' 389 'open'), (& $row 'dc02.example.com' '10.20.0.11' 636 'open'), (& $row 'dc02.example.com' '10.20.0.11' 445 'open'),
            (& $row 'fileserver01' '10.20.0.40' 389 'closed (it answered and refused)'), (& $row 'fileserver01' '10.20.0.40' 636 'closed (it answered and refused)'), (& $row 'fileserver01' '10.20.0.40' 445 'open'),
            (& $row '10.20.0.15' '10.20.0.15' 389 'no answer (a firewall, or nothing there)'), (& $row '10.20.0.15' '10.20.0.15' 636 'no answer (a firewall, or nothing there)'), (& $row '10.20.0.15' '10.20.0.15' 445 'no answer (a firewall, or nothing there)')
        )
        Set-Status '4 of 9 open.' 'ok'
    }
}

Write-Host ''
$summary = "$($script:Passed) passed"
if ($script:Skipped) { $summary += ", $($script:Skipped) skipped (they need Windows)" }
if ($script:Failed.Count) {
    Write-Host "$summary, $($script:Failed.Count) failed" -ForegroundColor Red
    exit 1
}
Write-Host $summary -ForegroundColor Green
