#requires -Version 5.1
<#
.SYNOPSIS
    AD Quick Admin - a WPF GUI for everyday sysadmin tasks, with a dark terminal-style theme.
    Pure-LDAP edition: uses .NET DirectoryServices (ADSI) over port 389,
    the same protocol as AD Users and Computers. No RSAT / ADWS (9389) required.

.DESCRIPTION
    Features:
      - Search AD users (name, username, or email)          [LDAP 389]
      - Account status: enabled/disabled, locked, pwd expiry [LDAP 389]
      - Unlock, enable/disable accounts                      [LDAP 389]
      - Reset passwords + random password generator          [Kerberos 464 / SMB 445]
      - Browse every attribute of an account (filterable) and edit
        it, as in the Attribute Editor; group membership      [LDAP 389]
      - Remove members from a group, or an account from its groups [LDAP 389]
      - Port Test: check which TCP ports answer on other computers
      - Shows which domain controller is answering, follows it when Windows
        switches to another, and lets you pick a specific one   [title line]

.USAGE
    powershell.exe -ExecutionPolicy Bypass -File .\AD-QuickAdmin.ps1
    Optional: -Server dc01.example.com  -PromptCredential
#>

param(
    [string]$Server,            # pin to a specific DC (optional)
    [switch]$PromptCredential,  # prompt for alternate AD credentials at launch

    # For the automated tests (tests/Run-Tests.ps1): a script block run once the
    # helpers below exist, so it can swap in stand-ins for the directory and the
    # dialogs; and a switch to build the window without showing it.
    [scriptblock]$TestSetup,
    [switch]$NoShow
)

$script:AppVersion = '1.0.0'    # the release workflow reads this line

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
Add-Type -AssemblyName System.DirectoryServices

# ------------------------------ credentials / LDAP plumbing ------------------------------
$script:ADCred   = $null   # PSCredential
$script:LdapUser = $null
$script:LdapPass = $null
if ($PromptCredential) {
    $script:ADCred = Get-Credential -Message 'Enter AD admin credentials'
    if (-not $script:ADCred) { return }
    $script:LdapUser = $script:ADCred.UserName
    $script:LdapPass = $script:ADCred.GetNetworkCredential().Password
}

$script:LdapPrefix = if ($Server) { "LDAP://$Server/" } else { 'LDAP://' }

function New-DirEntry {
    param([string]$Path)  # DN or 'RootDSE'
    $full = $script:LdapPrefix + $Path
    if ($script:LdapUser) {
        [System.DirectoryServices.DirectoryEntry]::new($full, $script:LdapUser, $script:LdapPass)
    } else {
        [System.DirectoryServices.DirectoryEntry]::new($full)
    }
}

function New-Searcher {
    # Every directory search goes through here. -Base is where to search (the
    # domain by default); -Scope Base reads just that one object.
    param([string]$Filter, [string[]]$Props, [string]$Base = $script:DefaultNC, [string]$Scope = 'Subtree')
    $s = [System.DirectoryServices.DirectorySearcher]::new((New-DirEntry $Base))
    $s.Filter = $Filter
    $s.SearchScope = $Scope
    $s.SizeLimit = 100
    if ($Props) { [void]$s.PropertiesToLoad.AddRange($Props) }
    $s
}

# ------------------------------------------------ dialogs and the clipboard --
# Kept in one place each, so the tests can answer for a person.
function Confirm-Action {
    param([string]$Text, [string]$Title = 'Confirm', [string]$Icon = 'Question')
    ([System.Windows.MessageBox]::Show($Text, $Title, 'YesNo', $Icon) -eq 'Yes')
}

function Get-SavePath {
    # Asks where to save a CSV file. Returns the path, or nothing if cancelled.
    param([string]$DefaultName)
    $dlg = [Microsoft.Win32.SaveFileDialog]::new()
    $dlg.Filter   = 'CSV files (*.csv)|*.csv'
    $dlg.FileName = $DefaultName
    if ($dlg.ShowDialog() -eq $true) { return $dlg.FileName }
}

function Set-ClipboardText { param([string]$Text) [System.Windows.Clipboard]::SetText($Text) }

function Start-Program {
    # Starts a program the ordinary way, as the account this app is running as.
    param([string]$File, [string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $true
    [void][System.Diagnostics.Process]::Start($psi)
}

function Start-AdminProcess {
    # Starts a program with administrator rights, out of sight, and waits for it
    # to finish. Windows asks for approval (or for an administrator's name and
    # password) unless this app already has those rights.
    param([string]$File, [string]$Arguments)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $File
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $true
    $psi.Verb = 'runas'
    $psi.WindowStyle = 'Hidden'
    $started = [System.Diagnostics.Process]::Start($psi)
    if ($started) { $started.WaitForExit() }
}

function Get-AppUser {
    # The account this app is running as, as DOMAIN\name.
    try { [System.Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "$env:USERDOMAIN\$env:USERNAME" }
}

function Get-DesktopUser {
    # The account signed in to this Windows session (the owner of its desktop),
    # as DOMAIN\name, or '' when that cannot be told.
    try {
        $session = [System.Diagnostics.Process]::GetCurrentProcess().SessionId
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)) {
            if ($p.SessionId -ne $session) { continue }
            $owner = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
            if ($owner.User) { return "$($owner.Domain)\$($owner.User)" }
        }
    } catch { }
    ''
}

function Get-DisabledAdapters {
    # Network adapters that are switched off. The ordinary adapter list leaves
    # them out, so they are asked for separately. Returns Name, Device, Mac.
    try {
        @(Get-NetAdapter -ErrorAction Stop | Where-Object { "$($_.Status)" -eq 'Disabled' } | ForEach-Object {
            [pscustomobject]@{ Name = [string]$_.Name; Device = [string]$_.InterfaceDescription; Mac = [string]$_.MacAddress }
        })
    } catch { @() }
}

function Get-PinFile {
    # Where the pinned OUs are remembered between sessions: a small file in the
    # user's own settings folder.
    Join-Path $env:APPDATA 'AD-QuickAdmin\pinned-ous.json'
}

function Get-LocalAdapters { Get-NetAdapterRows }      # this computer's adapters (see Get-NetAdapterRows)

function Invoke-Netsh {
    # Runs netsh with administrator rights, once for each line of arguments, and
    # returns everything it printed. When this app already has those rights the
    # commands run directly; otherwise Windows asks once and runs them all.
    param([string[]]$Commands)
    $netsh = Join-Path $env:SystemRoot 'System32\netsh.exe'
    if (Test-IsElevated) {
        $text = ''
        foreach ($c in $Commands) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $netsh
            $psi.Arguments = $c
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $run = [System.Diagnostics.Process]::Start($psi)
            $text += $run.StandardOutput.ReadToEnd() + $run.StandardError.ReadToEnd()
            $run.WaitForExit()
        }
        return $text
    }
    # Not an administrator: the commands go on one command line, fixed at the
    # moment Windows asks for approval, and their output comes back in a file.
    $out = Join-Path ([System.IO.Path]::GetTempPath()) ('adqa-' + [guid]::NewGuid().ToString('N') + '.out')
    $chain = (@($Commands) | ForEach-Object { "`"$netsh`" $_ >> `"$out`" 2>&1" }) -join ' & '
    try {
        Start-AdminProcess -File (Join-Path $env:SystemRoot 'System32\cmd.exe') -Arguments "/c `"$chain`""
        if (Test-Path -LiteralPath $out) { return [System.IO.File]::ReadAllText($out) }
        ''
    }
    finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
}

function Test-IsElevated {
    # Whether this app is itself running with administrator rights.
    try {
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        (New-Object System.Security.Principal.WindowsPrincipal $me).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { $false }
}

function Show-StartupError {
    # Something stopped the app from starting. Under test there is nobody to
    # press OK, so the message becomes an error instead of a dialog.
    param([string]$Text)
    if ($NoShow) { throw $Text }
    [System.Windows.MessageBox]::Show($Text, 'AD Quick Admin', 'OK', 'Error') | Out-Null
}

if ($TestSetup) { . $TestSetup }

# fail fast if no DC is reachable over LDAP
try {
    $rootDse = New-DirEntry 'RootDSE'
    $script:DefaultNC = [string]$rootDse.Properties['defaultNamingContext'].Value
    $script:DnsRoot   = (($script:DefaultNC -replace 'DC=','') -split ',') -join '.'
    $script:ConfigNC  = [string]$rootDse.Properties['configurationNamingContext'].Value
    $script:SchemaNC  = [string]$rootDse.Properties['schemaNamingContext'].Value

    # Which domain controller is in use is shown in the title line (see Update-DcLabel).
    # Without a choice Windows picks one, and may move to another if it stops answering.
    $script:DcChosen = [bool]$Server      # a DC was named: with -Server, or later with "change"
    $script:DcName   = ''
    $script:DcSite   = ''
    $script:DcSwitch = ''                 # "switched from <dc> at <time>", once that has happened
}
catch {
    Show-StartupError ("Cannot reach a domain controller over LDAP (389).`n`n$($_.Exception.Message)`n`n" +
        "Try relaunching with:  -Server dc01.example.com  and/or  -PromptCredential")
    return
}

# --------------------------------------------------------------------- XAML --
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AD Quick Admin" Height="760" Width="1160" MinHeight="600" MinWidth="940"
        WindowStartupLocation="CenterScreen"
        Background="#14161B" Foreground="#D8DBE2"
        FontFamily="JetBrains Mono, Cascadia Mono, Cascadia Code, Consolas, Courier New" FontSize="13"
        UseLayoutRounding="True" SnapsToDevicePixels="True">

  <Window.Resources>

    <!-- palette: a dark terminal look. Text is light grey, anything secondary is dim,
         headings are cyan, and the selected row is drawn in reverse video. -->
    <SolidColorBrush x:Key="Bg"      Color="#14161B"/>
    <SolidColorBrush x:Key="BgDeep"  Color="#0E0F13"/>
    <SolidColorBrush x:Key="BgAlt"   Color="#181B21"/>
    <SolidColorBrush x:Key="Rule"    Color="#2A2E38"/>
    <SolidColorBrush x:Key="Text"    Color="#D8DBE2"/>
    <SolidColorBrush x:Key="Dim"     Color="#6F7787"/>
    <SolidColorBrush x:Key="Dark"    Color="#14161B"/>
    <SolidColorBrush x:Key="Cyan"    Color="#56C8D8"/>
    <SolidColorBrush x:Key="Blue"    Color="#7AA8F7"/>
    <SolidColorBrush x:Key="Yellow"  Color="#E5C07B"/>
    <SolidColorBrush x:Key="Red"     Color="#FF6B68"/>
    <SolidColorBrush x:Key="Green"   Color="#8FD68F"/>
    <!-- names the earlier version used -->
    <SolidColorBrush x:Key="Accent"      Color="#56C8D8"/>
    <SolidColorBrush x:Key="Sidebar"     Color="#14161B"/>
    <SolidColorBrush x:Key="TextMuted"   Color="#6F7787"/>
    <SolidColorBrush x:Key="CardBorder"  Color="#2A2E38"/>

    <!-- sidebar entry: plain text; the current page is a reverse-video bar -->
    <Style x:Key="NavItem" TargetType="RadioButton">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="bd" Padding="16,4" Background="Transparent">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter Property="Foreground" Value="{StaticResource Cyan}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource Text}"/>
                <Setter Property="Foreground" Value="{StaticResource Dark}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- buttons: flat, outlined in their own colour; they fill in on hover -->
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource Cyan}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Cyan}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Padding" Value="12,5"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"
                    Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background"
                        Value="{Binding BorderBrush, RelativeSource={RelativeSource TemplatedParent}}"/>
                <Setter Property="Foreground" Value="{StaticResource Dark}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="BtnGhost" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Rule}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1"
                    Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource Text}"/>
                <Setter TargetName="bd" Property="BorderBrush" Value="{StaticResource Text}"/>
                <Setter Property="Foreground" Value="{StaticResource Dark}"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="bd" Property="Opacity" Value="0.4"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="BtnSuccess" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Foreground" Value="{StaticResource Green}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Green}"/>
    </Style>
    <Style x:Key="BtnDanger" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Foreground" Value="{StaticResource Red}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Red}"/>
    </Style>

    <!-- text input: a dark well with a thin rule; the rule turns cyan while typing -->
    <Style x:Key="Input" TargetType="TextBox">
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="Background" Value="{StaticResource BgDeep}"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="CaretBrush" Value="{StaticResource Text}"/>
      <Setter Property="SelectionBrush" Value="{StaticResource Cyan}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Rule}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"
                            VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="{StaticResource Cyan}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- the same input, several lines tall: text starts at the top -->
    <Style x:Key="InputMulti" TargetType="TextBox" BasedOn="{StaticResource Input}">
      <Setter Property="VerticalContentAlignment" Value="Top"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TextBox">
            <Border x:Name="bd" Background="{TemplateBinding Background}"
                    BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}">
              <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsKeyboardFocused" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="{StaticResource Cyan}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- list rows: one line each; the selected row is reverse video -->
    <Style x:Key="ListRow" TargetType="ListBoxItem">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ListBoxItem">
            <Border x:Name="bd" Padding="8,3" Background="Transparent">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource BgAlt}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource Text}"/>
                <Setter Property="Foreground" Value="{StaticResource Dark}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ListBoxItem" BasedOn="{StaticResource ListRow}"/>

    <Style TargetType="ListBox">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderThickness" Value="0"/>
    </Style>

    <!-- panes: no boxes, just a dim rule between neighbours -->
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderBrush" Value="{StaticResource Rule}"/>
      <Setter Property="BorderThickness" Value="0"/>
    </Style>
    <Style x:Key="CardLeft" TargetType="Border" BasedOn="{StaticResource Card}">
      <Setter Property="BorderThickness" Value="0,0,1,0"/>
    </Style>
    <Style x:Key="Well" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource BgDeep}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Rule}"/>
      <Setter Property="BorderThickness" Value="1"/>
    </Style>

    <!-- the divider between two panes: drag it to resize them. It looks like the
         thin rule it replaces, and turns cyan under the mouse. -->
    <Style x:Key="PaneSplitter" TargetType="GridSplitter">
      <Setter Property="Width" Value="9"/>
      <Setter Property="HorizontalAlignment" Value="Center"/>
      <Setter Property="VerticalAlignment" Value="Stretch"/>
      <Setter Property="ResizeDirection" Value="Columns"/>
      <Setter Property="ResizeBehavior" Value="PreviousAndNext"/>
      <Setter Property="Cursor" Value="SizeWE"/>
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="GridSplitter">
            <Border Background="Transparent">
              <Border x:Name="line" Width="1" HorizontalAlignment="Center" Background="{StaticResource Rule}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="line" Property="Background" Value="{StaticResource Cyan}"/>
              </Trigger>
              <Trigger Property="IsDragging" Value="True">
                <Setter TargetName="line" Property="Background" Value="{StaticResource Cyan}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- headings inside a pane, and the small dim captions -->
    <Style x:Key="Heading" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Cyan}"/>
      <Setter Property="FontWeight" Value="Bold"/>
    </Style>
    <Style x:Key="Caption" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Dim}"/>
    </Style>

    <!-- check boxes are drawn the way the markdown writes them: [ ] and [x] -->
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <TextBlock x:Name="box" Text="[ ]" Foreground="{StaticResource Dim}"
                         Margin="0,0,8,0" VerticalAlignment="Center"/>
              <ContentPresenter VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="box" Property="Text" Value="[x]"/>
                <Setter TargetName="box" Property="Foreground" Value="{StaticResource Cyan}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- tabs: plain words; the current one is cyan with a rule under it -->
    <Style TargetType="TabControl">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="0"/>
    </Style>
    <Style TargetType="TabItem">
      <Setter Property="Foreground" Value="{StaticResource Dim}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TabItem">
            <Border x:Name="bd" BorderThickness="0,0,0,1" BorderBrush="Transparent"
                    Padding="0,4" Margin="0,0,22,0" Background="Transparent">
              <ContentPresenter ContentSource="Header"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter Property="Foreground" Value="{StaticResource Text}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="BorderBrush" Value="{StaticResource Cyan}"/>
                <Setter Property="Foreground" Value="{StaticResource Cyan}"/>
                <Setter Property="FontWeight" Value="Bold"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- tables -->
    <Style TargetType="DataGrid">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="RowBackground" Value="Transparent"/>
      <Setter Property="AlternatingRowBackground" Value="{StaticResource BgAlt}"/>
      <Setter Property="GridLinesVisibility" Value="None"/>
      <Setter Property="HeadersVisibility" Value="Column"/>
      <Setter Property="RowHeight" Value="24"/>
    </Style>
    <Style TargetType="DataGridColumnHeader">
      <Setter Property="Background" Value="{StaticResource Bg}"/>
      <Setter Property="Foreground" Value="{StaticResource Dim}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Rule}"/>
      <Setter Property="BorderThickness" Value="0,0,0,1"/>
      <Setter Property="Padding" Value="4,4,4,5"/>
    </Style>
    <Style TargetType="DataGridCell">
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
      <Style.Triggers>
        <Trigger Property="IsSelected" Value="True">
          <Setter Property="Background" Value="{StaticResource Text}"/>
          <Setter Property="Foreground" Value="{StaticResource Dark}"/>
        </Trigger>
      </Style.Triggers>
    </Style>

    <!-- table cells whose text may not fit: cut with "..." and shown whole on hover -->
    <Style x:Key="CellName" TargetType="TextBlock">
      <Setter Property="Margin" Value="2,0"/>
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
      <Setter Property="ToolTip" Value="{Binding Name}"/>
      <Style.Triggers>
        <Trigger Property="Text" Value="">
          <Setter Property="ToolTip" Value="{x:Null}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style x:Key="CellValue" TargetType="TextBlock">
      <Setter Property="Margin" Value="2,0"/>
      <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
      <Setter Property="ToolTip" Value="{Binding Value}"/>
      <Style.Triggers>
        <Trigger Property="Text" Value="">
          <Setter Property="ToolTip" Value="{x:Null}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="{StaticResource BgDeep}"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Dim}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,5"/>
      <Setter Property="ContentTemplate">
        <Setter.Value>
          <DataTemplate>
            <TextBlock Text="{Binding}" TextWrapping="Wrap" MaxWidth="560"/>
          </DataTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- the tree of containers: plain rows, + and - to open and close, reverse video for the selected one -->
    <Style TargetType="TreeView">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderThickness" Value="0"/>
    </Style>
    <Style TargetType="TreeViewItem">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="TreeViewItem">
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="18"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
              </Grid.RowDefinitions>
              <ToggleButton x:Name="Expander" ClickMode="Press" Focusable="False"
                            IsChecked="{Binding IsExpanded, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton">
                    <Border Background="Transparent" Width="18">
                      <TextBlock x:Name="mark" Text="+" Foreground="{StaticResource Dim}"
                                 HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsChecked" Value="True">
                        <Setter TargetName="mark" Property="Text" Value="-"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <Border x:Name="bd" Grid.Column="1" Padding="6,2" Background="Transparent" HorizontalAlignment="Left">
                <ContentPresenter x:Name="PART_Header" ContentSource="Header"/>
              </Border>
              <ItemsPresenter x:Name="ItemsHost" Grid.Row="1" Grid.Column="1" Visibility="Collapsed"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsExpanded" Value="True">
                <Setter TargetName="ItemsHost" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="HasItems" Value="False">
                <Setter TargetName="Expander" Property="Visibility" Value="Hidden"/>
              </Trigger>
              <Trigger SourceName="bd" Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource BgAlt}"/>
              </Trigger>
              <Trigger Property="IsSelected" Value="True">
                <Setter TargetName="bd" Property="Background" Value="{StaticResource Text}"/>
                <Setter Property="Foreground" Value="{StaticResource Dark}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <!-- slim dark scroll bars -->
    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb">
            <Border Background="{StaticResource Rule}"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ScrollPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton">
            <Border Background="Transparent"/>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Width" Value="8"/>
      <Setter Property="MinWidth" Value="8"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="{TemplateBinding Background}">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton>
                  <RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageUpCommand"/>
                </Track.DecreaseRepeatButton>
                <Track.Thumb>
                  <Thumb Style="{StaticResource ScrollThumb}"/>
                </Track.Thumb>
                <Track.IncreaseRepeatButton>
                  <RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageDownCommand"/>
                </Track.IncreaseRepeatButton>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="8"/>
          <Setter Property="MinHeight" Value="8"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Grid Background="{TemplateBinding Background}">
                  <Track x:Name="PART_Track" IsDirectionReversed="False">
                    <Track.DecreaseRepeatButton>
                      <RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageLeftCommand"/>
                    </Track.DecreaseRepeatButton>
                    <Track.Thumb>
                      <Thumb Style="{StaticResource ScrollThumb}"/>
                    </Track.Thumb>
                    <Track.IncreaseRepeatButton>
                      <RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageRightCommand"/>
                    </Track.IncreaseRepeatButton>
                  </Track>
                </Grid>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>

  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="1"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- TITLE LINE: name and domain on the left, who you are on the right -->
    <DockPanel Grid.Row="0" Margin="16,10,16,9">
      <TextBlock DockPanel.Dock="Right" x:Name="TxtWhoAmI" Text="" Foreground="{StaticResource Dim}"
                 TextTrimming="CharacterEllipsis"/>
      <TextBlock DockPanel.Dock="Left" Text="AD Quick Admin" FontWeight="Bold"/>
      <TextBlock DockPanel.Dock="Left" x:Name="TxtDomain" Text="" Foreground="{StaticResource Dim}"
                 Margin="18,0,0,0"/>
      <!-- the domain controller this session is talking to -->
      <TextBlock DockPanel.Dock="Left" Text="connected to" Foreground="{StaticResource Dim}" Margin="22,0,8,0"/>
      <TextBlock DockPanel.Dock="Left" x:Name="TxtDc" Text="" Foreground="{StaticResource Cyan}"/>
      <Button DockPanel.Dock="Left" x:Name="BtnDcChange" Style="{StaticResource BtnGhost}" Content="change"
              Padding="6,0" Margin="10,0,0,0" FontSize="12"/>
      <TextBlock x:Name="TxtDcNote" Text="" Foreground="{StaticResource Dim}" Margin="8,0,18,0"
                 TextTrimming="CharacterEllipsis"/>
    </DockPanel>
    <Border Grid.Row="1" Background="{StaticResource Rule}"/>

    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="226" MinWidth="150" MaxWidth="460"/>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*" MinWidth="500"/>
      </Grid.ColumnDefinitions>

      <!-- SIDEBAR -->
      <StackPanel Grid.Column="0" Margin="0,12,0,12">
        <RadioButton x:Name="NavUsers" Style="{StaticResource NavItem}" IsChecked="True" Content="User Lookup"/>
        <RadioButton x:Name="NavComputers" Style="{StaticResource NavItem}" Content="Computer Lookup"/>
        <RadioButton x:Name="NavGroups" Style="{StaticResource NavItem}" Content="Group Lookup"/>
        <RadioButton x:Name="NavTree" Style="{StaticResource NavItem}" Content="Browse OUs"/>
        <!-- a labelled rule, like the zones in a terminal sidebar -->
        <DockPanel Margin="16,16,0,6">
          <Border DockPanel.Dock="Left" Width="16" Height="1" Background="{StaticResource Dim}"
                  VerticalAlignment="Center"/>
          <TextBlock DockPanel.Dock="Left" Text="Tools" Foreground="{StaticResource Dim}" Margin="8,0,8,0"/>
          <Border Height="1" Background="{StaticResource Dim}" VerticalAlignment="Center"/>
        </DockPanel>
        <RadioButton x:Name="NavPorts" Style="{StaticResource NavItem}" Content="Port Test"/>
        <RadioButton x:Name="NavNet" Style="{StaticResource NavItem}" Content="Network Adapters"/>
        <RadioButton x:Name="NavPwGen" Style="{StaticResource NavItem}" Content="Password Generator"/>
      </StackPanel>
      <GridSplitter x:Name="SplitSide" Grid.Column="1" Style="{StaticResource PaneSplitter}"/>

      <!-- USERS PANEL -->
      <Grid x:Name="PanelUsers" Grid.Column="2" Margin="18,12,18,10">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <DockPanel Grid.Row="0" Margin="0,0,0,12">
          <Button x:Name="BtnSearch" DockPanel.Dock="Right" Style="{StaticResource Btn}"
                  Content="Search" Margin="10,0,0,0" Width="110"/>
          <TextBlock DockPanel.Dock="Left" Text="Search:" FontWeight="Bold" VerticalAlignment="Center"
                     Margin="0,0,10,0"/>
          <TextBox x:Name="TxtSearch" Style="{StaticResource Input}"/>
        </DockPanel>

        <Grid Grid.Row="1">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="280" MinWidth="160"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*" MinWidth="360"/>
          </Grid.ColumnDefinitions>
          <GridSplitter x:Name="SplitUsers" Grid.Column="1" Style="{StaticResource PaneSplitter}" Margin="6,0"/>

          <!-- results -->
          <Border Grid.Column="0" Style="{StaticResource Card}">
            <DockPanel>
              <TextBlock DockPanel.Dock="Top" x:Name="TxtResultCount" Text="Results"
                         Style="{StaticResource Heading}" Margin="0,0,0,6"/>
              <ListBox x:Name="LbResults" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                       HorizontalContentAlignment="Stretch"
                       ItemContainerStyle="{StaticResource ListRow}">
                <ListBox.ItemTemplate>
                  <DataTemplate>
                    <DockPanel>
                      <TextBlock DockPanel.Dock="Right" Text="{Binding Sam}" Foreground="#6F7787"
                                 Margin="10,0,0,0"/>
                      <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                    </DockPanel>
                  </DataTemplate>
                </ListBox.ItemTemplate>
              </ListBox>
            </DockPanel>
          </Border>

          <!-- detail -->
          <Border Grid.Column="2" Style="{StaticResource Card}">
            <Grid x:Name="DetailGrid" Visibility="Hidden">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>

              <StackPanel Grid.Row="0">
                <TextBlock x:Name="TxtDisplayName" Text="" FontSize="15" FontWeight="Bold"/>
                <TextBlock x:Name="TxtUpn" Text="" Foreground="{StaticResource Dim}" Margin="0,2,0,0"/>
              </StackPanel>

              <WrapPanel Grid.Row="1" Margin="0,10,0,0">
                <Border x:Name="ChipEnabled" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipEnabledText" TextWrapping="Wrap"/>
                </Border>
                <Border x:Name="ChipLocked" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipLockedText" TextWrapping="Wrap"/>
                </Border>
                <Border x:Name="ChipPwd" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipPwdText" TextWrapping="Wrap"/>
                </Border>
              </WrapPanel>
              <StackPanel Grid.Row="2" Margin="0,6,0,0">
                <TextBlock x:Name="TxtMeta" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"/>
                <!-- the full distinguished name, on its own line and wrapping, so it is never cut short -->
                <TextBlock x:Name="TxtDn" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"
                           Margin="0,2,0,0"/>
              </StackPanel>

              <WrapPanel Grid.Row="3" Margin="0,12,0,0">
                <Button x:Name="BtnUnlock"  Style="{StaticResource BtnSuccess}" Content="Unlock Account" Margin="0,0,8,6"/>
                <Button x:Name="BtnResetPwd" Style="{StaticResource Btn}" Content="Reset Password" Margin="0,0,8,6"/>
                <Button x:Name="BtnToggleEnabled" Style="{StaticResource BtnGhost}" Content="Disable" Margin="0,0,8,6"/>
                <Button x:Name="BtnToggleMustChange" Style="{StaticResource BtnGhost}" Content="Require Change at Logon" Margin="0,0,8,6"/>
                <Button x:Name="BtnRefresh" Style="{StaticResource BtnGhost}" Content="Refresh" Margin="0,0,8,6"/>
              </WrapPanel>

              <Border Grid.Row="4" x:Name="ResetArea" Style="{StaticResource Well}"
                      Padding="12" Margin="0,4,0,4" Visibility="Collapsed">
                <StackPanel>
                  <DockPanel>
                    <Button x:Name="BtnSetPwd" DockPanel.Dock="Right" Style="{StaticResource BtnDanger}"
                            Content="Set Password" Margin="8,0,0,0"/>
                    <Button x:Name="BtnCopyPwd" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                            Content="Copy" Margin="8,0,0,0"/>
                    <Button x:Name="BtnGenPwd" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                            Content="Generate" Margin="8,0,0,0"/>
                    <TextBox x:Name="TxtNewPwd" Style="{StaticResource Input}"/>
                  </DockPanel>
                  <CheckBox x:Name="ChkMustChange" Content="User must change password at next logon"
                            IsChecked="True" Margin="2,10,0,0"/>
                </StackPanel>
              </Border>

              <TabControl x:Name="TabsUser" Grid.Row="5" Margin="0,8,0,0">
                <TabItem Header="Attributes">
                  <DockPanel Margin="0,10,0,0">
                    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
                      <Button x:Name="BtnAttrEdit" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                              Content="Edit" Margin="12,0,0,0" IsEnabled="False"/>
                      <CheckBox x:Name="ChkAttrAll" DockPanel.Dock="Right" Content="Show unset too"
                                VerticalAlignment="Center" Margin="14,0,0,0"/>
                      <TextBlock DockPanel.Dock="Left" Text="Filter:" Foreground="{StaticResource Dim}"
                                 VerticalAlignment="Center" Margin="0,0,10,0"/>
                      <TextBox x:Name="TxtAttrFilter" Style="{StaticResource Input}"/>
                    </DockPanel>
                    <DataGrid x:Name="DgAttrs" AutoGenerateColumns="False" IsReadOnly="True"
                              CanUserAddRows="False" FontSize="12" SelectionUnit="Cell">
                      <DataGrid.Columns>
                        <DataGridTextColumn Header="Attribute" Binding="{Binding Name}" Width="2*" MinWidth="110"
                                            ElementStyle="{StaticResource CellName}"/>
                        <DataGridTextColumn Header="Value" Binding="{Binding Value}" Width="3*" MinWidth="110"
                                            ElementStyle="{StaticResource CellValue}"/>
                        <DataGridTextColumn Header="" Binding="{Binding Access}" Width="80"/>
                      </DataGrid.Columns>
                    </DataGrid>
                  </DockPanel>
                </TabItem>
                <TabItem Header="Groups">
                  <!-- the list keeps a minimum height, so the box underneath can never squeeze it away -->
                  <Grid Margin="0,10,0,0">
                    <Grid.RowDefinitions>
                      <RowDefinition Height="Auto"/>
                      <RowDefinition Height="*" MinHeight="72"/>
                      <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <DockPanel Grid.Row="0" Margin="0,0,0,8" LastChildFill="False">
                      <Button x:Name="BtnLeaveGroups" DockPanel.Dock="Right" Style="{StaticResource BtnDanger}"
                              Content="Remove from Selected" IsEnabled="False"/>
                      <TextBlock x:Name="TxtUserGroupCount" DockPanel.Dock="Left" Text="" VerticalAlignment="Center"
                                 Foreground="{StaticResource Dim}"/>
                    </DockPanel>
                    <ListBox Grid.Row="1" x:Name="LbGroups" FontSize="12" SelectionMode="Extended" DisplayMemberPath="Name"
                             ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
                    <!-- add to groups: find them, select them, add. The results appear once there are some. -->
                    <Border Grid.Row="2" Style="{StaticResource Well}" Padding="10" Margin="0,8,0,0">
                      <StackPanel>
                        <DockPanel>
                          <Button x:Name="BtnUserJoinGroups" DockPanel.Dock="Right" Style="{StaticResource Btn}"
                                  Content="Add" Margin="8,0,0,0" IsEnabled="False"/>
                          <Button x:Name="BtnUserGroupSearch" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                                  Content="Find" Margin="8,0,0,0"/>
                          <TextBlock DockPanel.Dock="Left" Text="Add to groups:" Style="{StaticResource Heading}"
                                     VerticalAlignment="Center" Margin="0,0,10,0"/>
                          <TextBox x:Name="TxtUserGroupSearch" Style="{StaticResource Input}"/>
                        </DockPanel>
                        <ListBox x:Name="LbUserGroupResults" MaxHeight="92" Margin="0,8,0,0" FontSize="12"
                                 SelectionMode="Extended" DisplayMemberPath="Name" Visibility="Collapsed"
                                 ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
                      </StackPanel>
                    </Border>
                  </Grid>
                </TabItem>
              </TabControl>
            </Grid>
          </Border>
        </Grid>
      </Grid>

      <!-- COMPUTERS PANEL: the same shape as User Lookup -->
      <Grid x:Name="PanelComputers" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <DockPanel Grid.Row="0" Margin="0,0,0,12">
          <Button x:Name="BtnCompSearch" DockPanel.Dock="Right" Style="{StaticResource Btn}"
                  Content="Search" Margin="10,0,0,0" Width="110"/>
          <TextBlock DockPanel.Dock="Left" Text="Search:" FontWeight="Bold" VerticalAlignment="Center"
                     Margin="0,0,10,0"/>
          <TextBox x:Name="TxtCompSearch" Style="{StaticResource Input}"/>
        </DockPanel>

        <Grid Grid.Row="1">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="280" MinWidth="160"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*" MinWidth="360"/>
          </Grid.ColumnDefinitions>
          <GridSplitter x:Name="SplitComputers" Grid.Column="1" Style="{StaticResource PaneSplitter}" Margin="6,0"/>

          <!-- results -->
          <Border Grid.Column="0" Style="{StaticResource Card}">
            <DockPanel>
              <TextBlock DockPanel.Dock="Top" x:Name="TxtCompResultCount" Text="Results"
                         Style="{StaticResource Heading}" Margin="0,0,0,6"/>
              <ListBox x:Name="LbCompResults" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                       HorizontalContentAlignment="Stretch"
                       ItemContainerStyle="{StaticResource ListRow}">
                <ListBox.ItemTemplate>
                  <DataTemplate>
                    <DockPanel>
                      <TextBlock DockPanel.Dock="Right" Text="{Binding Os}" Foreground="#6F7787"
                                 Margin="10,0,0,0"/>
                      <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                    </DockPanel>
                  </DataTemplate>
                </ListBox.ItemTemplate>
              </ListBox>
            </DockPanel>
          </Border>

          <!-- detail -->
          <Border Grid.Column="2" Style="{StaticResource Card}">
            <Grid x:Name="CompDetail" Visibility="Hidden">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>

              <StackPanel Grid.Row="0">
                <TextBlock x:Name="TxtCompName" Text="" FontSize="15" FontWeight="Bold"/>
                <TextBlock x:Name="TxtCompDns" Text="" Foreground="{StaticResource Dim}" Margin="0,2,0,0"
                           TextWrapping="Wrap"/>
              </StackPanel>

              <WrapPanel Grid.Row="1" Margin="0,10,0,0">
                <Border x:Name="ChipCompEnabled" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipCompEnabledText" TextWrapping="Wrap"/>
                </Border>
                <Border x:Name="ChipCompSeen" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipCompSeenText" TextWrapping="Wrap"/>
                </Border>
                <Border x:Name="ChipCompOs" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipCompOsText" TextWrapping="Wrap"/>
                </Border>
              </WrapPanel>
              <StackPanel Grid.Row="2" Margin="0,6,0,0">
                <TextBlock x:Name="TxtCompMeta" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"/>
                <TextBlock x:Name="TxtCompDesc" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"
                           Margin="0,2,0,0"/>
                <TextBlock x:Name="TxtCompDn" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"
                           Margin="0,2,0,0"/>
              </StackPanel>

              <WrapPanel Grid.Row="3" Margin="0,12,0,0">
                <Button x:Name="BtnCompToggleEnabled" Style="{StaticResource BtnGhost}" Content="Disable" Margin="0,0,8,6"/>
                <Button x:Name="BtnCompPorts" Style="{StaticResource BtnGhost}" Content="Test Ports" Margin="0,0,8,6"/>
                <Button x:Name="BtnCompRefresh" Style="{StaticResource BtnGhost}" Content="Refresh" Margin="0,0,8,6"/>
              </WrapPanel>

              <TabControl x:Name="TabsComp" Grid.Row="4" Margin="0,8,0,0">
                <TabItem Header="Attributes">
                  <DockPanel Margin="0,10,0,0">
                    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8">
                      <Button x:Name="BtnCompAttrEdit" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                              Content="Edit" Margin="12,0,0,0" IsEnabled="False"/>
                      <CheckBox x:Name="ChkCompAttrAll" DockPanel.Dock="Right" Content="Show unset too"
                                VerticalAlignment="Center" Margin="14,0,0,0"/>
                      <TextBlock DockPanel.Dock="Left" Text="Filter:" Foreground="{StaticResource Dim}"
                                 VerticalAlignment="Center" Margin="0,0,10,0"/>
                      <TextBox x:Name="TxtCompAttrFilter" Style="{StaticResource Input}"/>
                    </DockPanel>
                    <DataGrid x:Name="DgCompAttrs" AutoGenerateColumns="False" IsReadOnly="True"
                              CanUserAddRows="False" FontSize="12" SelectionUnit="Cell">
                      <DataGrid.Columns>
                        <DataGridTextColumn Header="Attribute" Binding="{Binding Name}" Width="2*" MinWidth="110"
                                            ElementStyle="{StaticResource CellName}"/>
                        <DataGridTextColumn Header="Value" Binding="{Binding Value}" Width="3*" MinWidth="110"
                                            ElementStyle="{StaticResource CellValue}"/>
                        <DataGridTextColumn Header="" Binding="{Binding Access}" Width="80"/>
                      </DataGrid.Columns>
                    </DataGrid>
                  </DockPanel>
                </TabItem>
                <TabItem Header="Groups">
                  <!-- the list keeps a minimum height, so the box underneath can never squeeze it away -->
                  <Grid Margin="0,10,0,0">
                    <Grid.RowDefinitions>
                      <RowDefinition Height="Auto"/>
                      <RowDefinition Height="*" MinHeight="72"/>
                      <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>
                    <DockPanel Grid.Row="0" Margin="0,0,0,8" LastChildFill="False">
                      <Button x:Name="BtnCompLeaveGroups" DockPanel.Dock="Right" Style="{StaticResource BtnDanger}"
                              Content="Remove from Selected" IsEnabled="False"/>
                      <TextBlock x:Name="TxtCompGroupCount" DockPanel.Dock="Left" Text="" VerticalAlignment="Center"
                                 Foreground="{StaticResource Dim}"/>
                    </DockPanel>
                    <ListBox Grid.Row="1" x:Name="LbCompGroups" FontSize="12" SelectionMode="Extended" DisplayMemberPath="Name"
                             ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
                    <!-- add to groups: find them, select them, add. The results appear once there are some. -->
                    <Border Grid.Row="2" Style="{StaticResource Well}" Padding="10" Margin="0,8,0,0">
                      <StackPanel>
                        <DockPanel>
                          <Button x:Name="BtnCompJoinGroups" DockPanel.Dock="Right" Style="{StaticResource Btn}"
                                  Content="Add" Margin="8,0,0,0" IsEnabled="False"/>
                          <Button x:Name="BtnCompGroupSearch" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                                  Content="Find" Margin="8,0,0,0"/>
                          <TextBlock DockPanel.Dock="Left" Text="Add to groups:" Style="{StaticResource Heading}"
                                     VerticalAlignment="Center" Margin="0,0,10,0"/>
                          <TextBox x:Name="TxtCompGroupSearch" Style="{StaticResource Input}"/>
                        </DockPanel>
                        <ListBox x:Name="LbCompGroupResults" MaxHeight="92" Margin="0,8,0,0" FontSize="12"
                                 SelectionMode="Extended" DisplayMemberPath="Name" Visibility="Collapsed"
                                 ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
                      </StackPanel>
                    </Border>
                  </Grid>
                </TabItem>
              </TabControl>
            </Grid>
          </Border>
        </Grid>
      </Grid>

      <!-- GROUPS PANEL -->
      <Grid x:Name="PanelGroups" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>

        <DockPanel Grid.Row="0" Margin="0,0,0,12">
          <Button x:Name="BtnGroupSearch" DockPanel.Dock="Right" Style="{StaticResource Btn}"
                  Content="Search" Margin="10,0,0,0" Width="110"/>
          <TextBlock DockPanel.Dock="Left" Text="Search:" FontWeight="Bold" VerticalAlignment="Center"
                     Margin="0,0,10,0"/>
          <TextBox x:Name="TxtGroupSearch" Style="{StaticResource Input}"/>
        </DockPanel>

        <Grid Grid.Row="1">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="300" MinWidth="180"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*" MinWidth="360"/>
          </Grid.ColumnDefinitions>
          <GridSplitter x:Name="SplitGroups" Grid.Column="1" Style="{StaticResource PaneSplitter}" Margin="6,0"/>

          <!-- group results (multi-select) -->
          <Border Grid.Column="0" Style="{StaticResource Card}">
            <DockPanel>
              <TextBlock DockPanel.Dock="Top" x:Name="TxtGroupCount" Text="Results"
                         Style="{StaticResource Heading}" Margin="0,0,0,6" TextWrapping="Wrap"/>
              <StackPanel DockPanel.Dock="Bottom" Margin="0,8,0,0">
                <Button x:Name="BtnAddToCombine" Style="{StaticResource BtnGhost}"
                        Content="Add Selected to Combine List" Margin="0,0,0,12" IsEnabled="False"/>
                <DockPanel Margin="0,0,0,6">
                  <Button x:Name="BtnClearCombine" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                          Content="Clear" Padding="8,2" FontSize="12"/>
                  <Button x:Name="BtnRemoveCombine" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                          Content="Remove" Padding="8,2" FontSize="12" Margin="0,0,6,0"/>
                  <TextBlock x:Name="TxtCombineCount" Text="Combine list (0)" Style="{StaticResource Heading}"
                             VerticalAlignment="Center"/>
                </DockPanel>
                <Border Style="{StaticResource Well}" Padding="2">
                  <ListBox x:Name="LbCombine" Height="110"
                           SelectionMode="Extended" HorizontalContentAlignment="Stretch"
                           ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                           ItemContainerStyle="{StaticResource ListRow}">
                    <ListBox.ItemTemplate>
                      <DataTemplate>
                        <TextBlock Text="{Binding Name}" FontSize="12" TextWrapping="Wrap"/>
                      </DataTemplate>
                    </ListBox.ItemTemplate>
                  </ListBox>
                </Border>
                <Button x:Name="BtnExportCombined" Style="{StaticResource Btn}"
                        Content="Export Combined CSV" Margin="0,8,0,0" IsEnabled="False"/>
              </StackPanel>
              <ListBox x:Name="LbGroupResults" SelectionMode="Extended"
                       ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                       HorizontalContentAlignment="Stretch"
                       ItemContainerStyle="{StaticResource ListRow}">
                <ListBox.ItemTemplate>
                  <DataTemplate>
                    <StackPanel>
                      <TextBlock Text="{Binding Name}" TextWrapping="Wrap"/>
                      <TextBlock Text="{Binding Desc}" Foreground="#6F7787" FontSize="12" TextWrapping="Wrap"/>
                    </StackPanel>
                  </DataTemplate>
                </ListBox.ItemTemplate>
              </ListBox>
            </DockPanel>
          </Border>

          <!-- group detail -->
          <Border Grid.Column="2" Style="{StaticResource Card}">
            <Grid x:Name="GroupDetail" Visibility="Hidden">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
              </Grid.RowDefinitions>

              <StackPanel Grid.Row="0">
                <TextBlock x:Name="TxtGroupName" Text="" FontSize="15" FontWeight="Bold" TextWrapping="Wrap"/>
                <TextBlock x:Name="TxtGroupDesc" Text="" Foreground="{StaticResource Dim}"
                           Margin="0,2,0,0" TextWrapping="Wrap"/>
              </StackPanel>

              <WrapPanel Grid.Row="1" Margin="0,12,0,0">
                <Button x:Name="BtnExportGroup" Style="{StaticResource BtnGhost}" Content="Export Members (CSV)" Margin="0,0,8,6"/>
                <Button x:Name="BtnRemoveMembers" Style="{StaticResource BtnDanger}" Content="Remove Selected" Margin="0,0,14,6" IsEnabled="False"/>
                <CheckBox x:Name="ChkNested" Content="Include nested members" VerticalAlignment="Center" Margin="0,0,14,6"/>
                <TextBlock x:Name="TxtMemberCount" Text="" Foreground="{StaticResource Dim}"
                           VerticalAlignment="Center" Margin="0,0,0,6"/>
              </WrapPanel>

              <TabControl Grid.Row="2" Margin="0,8,0,0">
                <TabItem Header="Members">
                  <DataGrid x:Name="DgMembers" Margin="0,10,0,0" AutoGenerateColumns="False" IsReadOnly="True"
                            CanUserAddRows="False" FontSize="12" SelectionUnit="Cell">
                    <DataGrid.Columns>
                      <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="3*" MinWidth="110"
                                          ElementStyle="{StaticResource CellName}"/>
                      <DataGridTextColumn Header="Account" Binding="{Binding Account}" Width="2*" MinWidth="90"/>
                      <DataGridTextColumn Header="Email" Binding="{Binding Email}" Width="3*" MinWidth="110"/>
                      <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="76"/>
                    </DataGrid.Columns>
                  </DataGrid>
                </TabItem>
                <TabItem Header="Add Members">
                  <DockPanel Margin="0,10,0,0">
                    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                      <Button x:Name="BtnAddSearch" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                              Content="Search" Margin="8,0,0,0"/>
                      <TextBlock DockPanel.Dock="Left" Text="Find:" Foreground="{StaticResource Dim}"
                                 VerticalAlignment="Center" Margin="0,0,10,0"/>
                      <TextBox x:Name="TxtAddSearch" Style="{StaticResource Input}"/>
                    </DockPanel>
                    <Button DockPanel.Dock="Bottom" x:Name="BtnAddMembers" Style="{StaticResource Btn}"
                            Content="Add Pending to Group (0)" Margin="0,10,0,0" IsEnabled="False"/>
                    <Grid>
                      <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                      </Grid.ColumnDefinitions>

                      <!-- search results -->
                      <DockPanel Grid.Column="0">
                        <TextBlock DockPanel.Dock="Top" Text="Search results  (double-click to add)"
                                   Style="{StaticResource Heading}" Margin="0,0,0,6"/>
                        <Border Style="{StaticResource Well}" Padding="2">
                          <ListBox x:Name="LbAddResults"
                                   SelectionMode="Extended" HorizontalContentAlignment="Stretch"
                                   ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                                   ItemContainerStyle="{StaticResource ListRow}">
                            <ListBox.ItemTemplate>
                              <DataTemplate>
                                <DockPanel>
                                  <TextBlock DockPanel.Dock="Right" Text="{Binding Sam}" Foreground="#6F7787" FontSize="12"/>
                                  <TextBlock Text="{Binding Name}" FontSize="12"/>
                                </DockPanel>
                              </DataTemplate>
                            </ListBox.ItemTemplate>
                          </ListBox>
                        </Border>
                      </DockPanel>

                      <!-- move buttons -->
                      <StackPanel Grid.Column="1" VerticalAlignment="Center" Margin="8,0">
                        <Button x:Name="BtnAddToPending" Style="{StaticResource BtnGhost}" Content="&gt;" Width="40" Margin="0,0,0,8"/>
                        <Button x:Name="BtnRemovePending" Style="{StaticResource BtnGhost}" Content="&lt;" Width="40"/>
                      </StackPanel>

                      <!-- pending list: outlined in blue so it stands apart from the search results -->
                      <DockPanel Grid.Column="2">
                        <TextBlock DockPanel.Dock="Top" x:Name="TxtPendingCount" Text="Pending to add (0)"
                                   Foreground="{StaticResource Blue}" FontWeight="Bold" Margin="0,0,0,6"/>
                        <Border Style="{StaticResource Well}" BorderBrush="{StaticResource Blue}" Padding="2">
                          <ListBox x:Name="LbPending"
                                   SelectionMode="Extended" HorizontalContentAlignment="Stretch"
                                   ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                                   ItemContainerStyle="{StaticResource ListRow}">
                            <ListBox.ItemTemplate>
                              <DataTemplate>
                                <DockPanel>
                                  <TextBlock DockPanel.Dock="Right" Text="{Binding Sam}" Foreground="#6F7787" FontSize="12"/>
                                  <TextBlock Text="{Binding Name}" FontSize="12"/>
                                </DockPanel>
                              </DataTemplate>
                            </ListBox.ItemTemplate>
                          </ListBox>
                        </Border>
                      </DockPanel>
                    </Grid>
                  </DockPanel>
                </TabItem>
              </TabControl>
            </Grid>
          </Border>
        </Grid>
      </Grid>

      <!-- OU TREE PANEL: containers on the left, what is in the selected one on the right -->
      <Grid x:Name="PanelTree" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="300" MinWidth="160"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*" MinWidth="360"/>
        </Grid.ColumnDefinitions>
        <GridSplitter x:Name="SplitTree" Grid.Column="1" Style="{StaticResource PaneSplitter}" Margin="6,0"/>

        <DockPanel Grid.Column="0">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,0,6" LastChildFill="False">
            <Button x:Name="BtnTreeReload" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Reload"
                    Padding="8,2" FontSize="12"/>
            <TextBlock DockPanel.Dock="Left" Text="Organizational units" Style="{StaticResource Heading}"
                       VerticalAlignment="Center"/>
          </DockPanel>
          <!-- pinned containers: only there once something is pinned -->
          <StackPanel x:Name="PinArea" DockPanel.Dock="Top" Margin="0,2,0,8" Visibility="Collapsed">
            <DockPanel Margin="0,0,0,2">
              <Border DockPanel.Dock="Left" Width="12" Height="1" Background="{StaticResource Dim}"
                      VerticalAlignment="Center"/>
              <TextBlock DockPanel.Dock="Left" Text="Pinned" Foreground="{StaticResource Dim}" Margin="8,0,8,0"/>
              <Border Height="1" Background="{StaticResource Dim}" VerticalAlignment="Center"/>
            </DockPanel>
            <ListBox x:Name="LbPins" MaxHeight="150" ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                     HorizontalContentAlignment="Stretch" ItemContainerStyle="{StaticResource ListRow}">
              <ListBox.ItemTemplate>
                <DataTemplate>
                  <DockPanel ToolTip="{Binding Dn}">
                    <TextBlock DockPanel.Dock="Right" Text="{Binding Where}" Foreground="#6F7787" Margin="10,0,0,0"
                               TextTrimming="CharacterEllipsis" MaxWidth="120"/>
                    <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
                  </DockPanel>
                </DataTemplate>
              </ListBox.ItemTemplate>
            </ListBox>
            <Border Height="1" Background="{StaticResource Rule}" Margin="0,8,0,0"/>
          </StackPanel>
          <TreeView x:Name="TvOus" ScrollViewer.HorizontalScrollBarVisibility="Auto"/>
        </DockPanel>

        <Grid Grid.Column="2">
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
          </Grid.RowDefinitions>
          <StackPanel Grid.Row="0">
            <DockPanel>
              <Button x:Name="BtnOuPin" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Pin"
                      Padding="10,2" FontSize="12" Margin="8,0,0,0" VerticalAlignment="Top" IsEnabled="False"/>
              <Button x:Name="BtnOuUp" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Up"
                      Padding="10,2" FontSize="12" Margin="8,0,0,0" VerticalAlignment="Top" IsEnabled="False"/>
              <TextBlock x:Name="TxtOuName" Text="Select a container on the left." FontSize="15" FontWeight="Bold"
                         TextWrapping="Wrap"/>
            </DockPanel>
            <TextBlock x:Name="TxtOuDn" Text="" Foreground="{StaticResource Dim}" FontSize="12" TextWrapping="Wrap"
                       Margin="0,2,0,0"/>
          </StackPanel>
          <DockPanel Grid.Row="1" Margin="0,10,0,8">
            <Button x:Name="BtnOuOpen" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Open"
                    Margin="12,0,0,0" IsEnabled="False"/>
            <TextBlock x:Name="TxtOuCount" DockPanel.Dock="Right" Text="" Foreground="{StaticResource Dim}"
                       VerticalAlignment="Center" Margin="14,0,0,0"/>
            <TextBlock DockPanel.Dock="Left" Text="Filter:" Foreground="{StaticResource Dim}"
                       VerticalAlignment="Center" Margin="0,0,10,0"/>
            <TextBox x:Name="TxtOuFilter" Style="{StaticResource Input}"/>
          </DockPanel>
          <DataGrid x:Name="DgOu" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                    CanUserAddRows="False" FontSize="12" SelectionUnit="FullRow" SelectionMode="Single">
            <DataGrid.Columns>
              <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="3*" MinWidth="110"
                                  ElementStyle="{StaticResource CellName}"/>
              <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="130"/>
              <DataGridTextColumn Header="Account" Binding="{Binding Account}" Width="2*" MinWidth="90"/>
              <DataGridTextColumn Header="Description" Binding="{Binding Description}" Width="3*" MinWidth="90"/>
            </DataGrid.Columns>
          </DataGrid>
        </Grid>
      </Grid>

      <!-- PORT TEST PANEL -->
      <Grid x:Name="PanelPorts" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Text="Port Test" FontSize="15" FontWeight="Bold"/>
          <TextBlock Text="Checks whether TCP ports answer on one or more computers, from this machine."
                     Foreground="{StaticResource Dim}" Margin="0,2,0,12" TextWrapping="Wrap"/>
        </StackPanel>
        <DockPanel Grid.Row="1" Margin="0,0,0,8">
          <TextBlock DockPanel.Dock="Left" Text="Hosts:" FontWeight="Bold" VerticalAlignment="Center" Width="62"/>
          <TextBox x:Name="TxtPortHosts" Style="{StaticResource Input}"/>
        </DockPanel>
        <DockPanel Grid.Row="2" Margin="0,0,0,8">
          <Button x:Name="BtnPortTest" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Test"
                  Margin="10,0,0,0" Width="110"/>
          <TextBlock DockPanel.Dock="Left" Text="Ports:" FontWeight="Bold" VerticalAlignment="Center" Width="62"/>
          <TextBox x:Name="TxtPortPorts" Style="{StaticResource Input}"/>
        </DockPanel>
        <WrapPanel Grid.Row="3" Margin="62,0,0,12">
          <TextBlock Text="fill in:" Foreground="{StaticResource Dim}" VerticalAlignment="Center" Margin="0,0,10,0"/>
          <Button x:Name="BtnPortsAd" Style="{StaticResource BtnGhost}" Content="AD" Padding="8,2" FontSize="12" Margin="0,0,6,0"/>
          <Button x:Name="BtnPortsWeb" Style="{StaticResource BtnGhost}" Content="Web" Padding="8,2" FontSize="12" Margin="0,0,6,0"/>
          <Button x:Name="BtnPortsRemote" Style="{StaticResource BtnGhost}" Content="Remote access" Padding="8,2" FontSize="12" Margin="0,0,14,0"/>
          <TextBlock Text="hosts and ports: separate with commas or spaces; 3268-3269 is a range"
                     Foreground="{StaticResource Dim}" VerticalAlignment="Center"/>
        </WrapPanel>
        <DataGrid x:Name="DgPorts" Grid.Row="4" AutoGenerateColumns="False" IsReadOnly="True"
                  CanUserAddRows="False" FontSize="12" SelectionUnit="Cell">
          <DataGrid.Columns>
            <DataGridTextColumn Header="Host" Binding="{Binding Host}" Width="2*" MinWidth="130"/>
            <DataGridTextColumn Header="Address" Binding="{Binding Address}" Width="130"/>
            <DataGridTextColumn Header="Port" Binding="{Binding Port}" Width="64"/>
            <DataGridTextColumn Header="Result" Binding="{Binding Result}" Width="3*" MinWidth="170">
              <DataGridTextColumn.ElementStyle>
                <Style TargetType="TextBlock">
                  <Style.Triggers>
                    <!-- green, except on a selected row, where it would not show against the light bar -->
                    <MultiDataTrigger>
                      <MultiDataTrigger.Conditions>
                        <Condition Binding="{Binding Result}" Value="open"/>
                        <Condition Binding="{Binding IsSelected, RelativeSource={RelativeSource AncestorType=DataGridCell}}" Value="False"/>
                      </MultiDataTrigger.Conditions>
                      <Setter Property="Foreground" Value="#8FD68F"/>
                    </MultiDataTrigger>
                  </Style.Triggers>
                </Style>
              </DataGridTextColumn.ElementStyle>
            </DataGridTextColumn>
          </DataGrid.Columns>
        </DataGrid>
      </Grid>

      <!-- NETWORK ADAPTERS PANEL -->
      <Grid x:Name="PanelNet" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Text="Network Adapters" FontSize="15" FontWeight="Bold"/>
          <TextBlock Text="The adapters on this computer. Select one to change its IPv4 settings or to switch it off or on; that needs administrator rights."
                     Foreground="{StaticResource Dim}" Margin="0,2,0,12" TextWrapping="Wrap"/>
        </StackPanel>
        <WrapPanel Grid.Row="1" Margin="0,0,0,12">
          <Button x:Name="BtnNetEdit" Style="{StaticResource Btn}" Content="Change IP Settings" Margin="0,0,8,6"
                  IsEnabled="False"/>
          <Button x:Name="BtnNetToggle" Style="{StaticResource BtnGhost}" Content="Disable" Margin="0,0,8,6"
                  IsEnabled="False"/>
          <Button x:Name="BtnNetRefresh" Style="{StaticResource BtnGhost}" Content="Refresh" Margin="0,0,8,6"/>
          <Button x:Name="BtnNetOpen" Style="{StaticResource BtnGhost}" Content="Open Network Connections"
                  Margin="0,0,14,6"/>
          <TextBlock x:Name="TxtNetNote" Text="" Foreground="{StaticResource Dim}" VerticalAlignment="Center"
                     Margin="0,0,0,6" TextWrapping="Wrap"/>
        </WrapPanel>
        <DataGrid x:Name="DgNet" Grid.Row="2" AutoGenerateColumns="False" IsReadOnly="True"
                  CanUserAddRows="False" FontSize="12" SelectionUnit="FullRow" SelectionMode="Single">
          <DataGrid.Columns>
            <DataGridTextColumn Header="Adapter" Binding="{Binding Name}" Width="10*" MinWidth="84"
                                ElementStyle="{StaticResource CellName}"/>
            <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="104">
              <DataGridTextColumn.ElementStyle>
                <Style TargetType="TextBlock">
                  <Style.Triggers>
                    <!-- green, except on a selected row, where it would not show against the light bar -->
                    <MultiDataTrigger>
                      <MultiDataTrigger.Conditions>
                        <Condition Binding="{Binding Status}" Value="up"/>
                        <Condition Binding="{Binding IsSelected, RelativeSource={RelativeSource AncestorType=DataGridCell}}" Value="False"/>
                      </MultiDataTrigger.Conditions>
                      <Setter Property="Foreground" Value="#8FD68F"/>
                    </MultiDataTrigger>
                  </Style.Triggers>
                </Style>
              </DataGridTextColumn.ElementStyle>
            </DataGridTextColumn>
            <DataGridTextColumn Header="IPv4 address" Binding="{Binding Address}" Width="12*" MinWidth="122"/>
            <DataGridTextColumn Header="Gateway" Binding="{Binding Gateway}" Width="9*" MinWidth="96"/>
            <DataGridTextColumn Header="DNS servers" Binding="{Binding Dns}" Width="17*" MinWidth="178"/>
            <DataGridTextColumn Header="Set by" Binding="{Binding Source}" Width="62"/>
            <DataGridTextColumn Header="MAC" Binding="{Binding Mac}" Width="136"/>
            <DataGridTextColumn Header="Device" Binding="{Binding Device}" Width="10*" MinWidth="84"/>
          </DataGrid.Columns>
        </DataGrid>
      </Grid>

      <!-- PWGEN PANEL -->
      <StackPanel x:Name="PanelPwGen" Grid.Column="2" Margin="18,12,18,10" Visibility="Collapsed">
        <Border Style="{StaticResource Card}">
          <StackPanel>
            <TextBlock Text="Password Generator" FontSize="15" FontWeight="Bold" Margin="0,0,0,14"/>
            <DockPanel Margin="0,0,0,10">
              <TextBlock DockPanel.Dock="Left" Text="Length:" VerticalAlignment="Center" Width="70"
                         Foreground="{StaticResource Dim}"/>
              <TextBlock DockPanel.Dock="Right" x:Name="TxtLenLabel" Text="16" Width="30"
                         VerticalAlignment="Center" FontWeight="Bold" TextAlignment="Right"/>
              <Slider x:Name="SldLen" Minimum="8" Maximum="64" Value="16" TickFrequency="1"
                      IsSnapToTickEnabled="True" VerticalAlignment="Center"/>
            </DockPanel>
            <CheckBox x:Name="ChkSymbols" Content="Include symbols  ( ! @ # $ % ^ * - _ = + ? )" IsChecked="True" Margin="0,4,0,6"/>
            <CheckBox x:Name="ChkNoAmbiguous" Content="Avoid ambiguous characters  ( l 1 I O 0 o )" IsChecked="True" Margin="0,0,0,14"/>
            <DockPanel>
              <Button x:Name="BtnCopyGen" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Copy" Margin="8,0,0,0"/>
              <Button x:Name="BtnGenerate" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Generate" Margin="8,0,0,0"/>
              <TextBox x:Name="TxtGenOut" Style="{StaticResource Input}" FontSize="16" IsReadOnly="True"/>
            </DockPanel>
          </StackPanel>
        </Border>
      </StackPanel>
    </Grid>

    <!-- DC PICKER: laid over the page when "change" is pressed -->
    <Border x:Name="DcPicker" Grid.Row="2" Visibility="Collapsed" Panel.ZIndex="10"
            HorizontalAlignment="Left" VerticalAlignment="Top" Margin="244,10,0,0" Width="480"
            Background="{StaticResource BgDeep}" BorderBrush="{StaticResource Cyan}" BorderThickness="1"
            Padding="14">
      <StackPanel>
        <TextBlock Text="Domain controller" Style="{StaticResource Heading}"/>
        <TextBlock Text="Choose the one to use for this session, or leave it to Windows."
                   Foreground="{StaticResource Dim}" Margin="0,2,0,10" TextWrapping="Wrap"/>
        <!-- narrows the list as you type, the same way the Attributes tab does -->
        <DockPanel Margin="0,0,0,8">
          <TextBlock DockPanel.Dock="Left" Text="Filter:" Foreground="{StaticResource Dim}"
                     VerticalAlignment="Center" Margin="0,0,10,0"/>
          <TextBox x:Name="TxtDcFilter" Style="{StaticResource Input}"/>
        </DockPanel>
        <ListBox x:Name="LbDcs" Height="230" HorizontalContentAlignment="Stretch"
                 ScrollViewer.HorizontalScrollBarVisibility="Disabled"
                 ItemContainerStyle="{StaticResource ListRow}">
          <ListBox.ItemTemplate>
            <DataTemplate>
              <DockPanel>
                <TextBlock DockPanel.Dock="Right" Text="{Binding Note}" Foreground="#6F7787" Margin="10,0,0,0"/>
                <TextBlock Text="{Binding Name}" TextTrimming="CharacterEllipsis"/>
              </DockPanel>
            </DataTemplate>
          </ListBox.ItemTemplate>
        </ListBox>
        <DockPanel Margin="0,12,0,0" LastChildFill="False">
          <Button x:Name="BtnDcCancel" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Cancel"/>
          <Button x:Name="BtnDcUse" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Use Selected"
                  Margin="0,0,8,0"/>
        </DockPanel>
      </StackPanel>
    </Border>

    <!-- ATTRIBUTE EDITOR: laid over the page when an attribute is opened -->
    <Border x:Name="AttrEditor" Grid.Row="2" Visibility="Collapsed" Panel.ZIndex="10"
            HorizontalAlignment="Center" VerticalAlignment="Center" Width="640"
            Background="{StaticResource BgDeep}" BorderBrush="{StaticResource Cyan}" BorderThickness="1"
            Padding="14">
      <StackPanel>
        <TextBlock x:Name="TxtAttrEditName" Text="" Style="{StaticResource Heading}"/>
        <TextBlock x:Name="TxtAttrEditInfo" Text="" Foreground="{StaticResource Dim}" Margin="0,2,0,10"
                   TextWrapping="Wrap"/>
        <TextBox x:Name="TxtAttrEditValue" Style="{StaticResource InputMulti}" Height="150"
                 AcceptsReturn="True" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
        <DockPanel Margin="0,12,0,0" LastChildFill="False">
          <Button x:Name="BtnAttrClear" DockPanel.Dock="Left" Style="{StaticResource BtnDanger}"
                  Content="Clear Value"/>
          <Button x:Name="BtnAttrCancel" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Cancel"/>
          <Button x:Name="BtnAttrSave" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Save"
                  Margin="0,0,8,0"/>
        </DockPanel>
      </StackPanel>
    </Border>

    <!-- IP SETTINGS: laid over the page when an adapter is opened for changing -->
    <Border x:Name="NetEditor" Grid.Row="2" Visibility="Collapsed" Panel.ZIndex="10"
            HorizontalAlignment="Center" VerticalAlignment="Center" Width="560"
            Background="{StaticResource BgDeep}" BorderBrush="{StaticResource Cyan}" BorderThickness="1"
            Padding="14">
      <StackPanel>
        <TextBlock x:Name="TxtNetEditName" Text="" Style="{StaticResource Heading}"/>
        <TextBlock Text="IPv4 settings of this adapter. Apply changes them on this computer straight away."
                   Foreground="{StaticResource Dim}" Margin="0,2,0,12" TextWrapping="Wrap"/>
        <CheckBox x:Name="ChkNetDhcp" Content="Get the address automatically (DHCP)"/>
        <DockPanel Margin="0,8,0,0">
          <TextBlock DockPanel.Dock="Left" Text="IP address:" Width="150" VerticalAlignment="Center"/>
          <TextBox x:Name="TxtNetIp" Style="{StaticResource Input}"/>
        </DockPanel>
        <DockPanel Margin="0,6,0,0">
          <TextBlock DockPanel.Dock="Left" Text="Subnet mask:" Width="150" VerticalAlignment="Center"/>
          <TextBox x:Name="TxtNetMask" Style="{StaticResource Input}"/>
        </DockPanel>
        <DockPanel Margin="0,6,0,0">
          <TextBlock DockPanel.Dock="Left" Text="Default gateway:" Width="150" VerticalAlignment="Center"/>
          <TextBox x:Name="TxtNetGw" Style="{StaticResource Input}"/>
        </DockPanel>
        <CheckBox x:Name="ChkNetDnsAuto" Content="Get DNS servers automatically" Margin="0,16,0,0"/>
        <DockPanel Margin="0,8,0,0">
          <TextBlock DockPanel.Dock="Left" Text="Preferred DNS:" Width="150" VerticalAlignment="Center"/>
          <TextBox x:Name="TxtNetDns1" Style="{StaticResource Input}"/>
        </DockPanel>
        <DockPanel Margin="0,6,0,0">
          <TextBlock DockPanel.Dock="Left" Text="Alternate DNS:" Width="150" VerticalAlignment="Center"/>
          <TextBox x:Name="TxtNetDns2" Style="{StaticResource Input}"/>
        </DockPanel>
        <TextBlock Text="The mask can be written as 255.255.255.0 or as a prefix length such as 24. Leave the gateway empty for none."
                   Foreground="{StaticResource Dim}" FontSize="12" Margin="0,10,0,0" TextWrapping="Wrap"/>
        <DockPanel Margin="0,12,0,0" LastChildFill="False">
          <Button x:Name="BtnNetCancel" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}" Content="Cancel"/>
          <Button x:Name="BtnNetApply" DockPanel.Dock="Right" Style="{StaticResource Btn}" Content="Apply"
                  Margin="0,0,8,0"/>
        </DockPanel>
      </StackPanel>
    </Border>

    <!-- STATUS LINE and, under it, a dim line of hints -->
    <StackPanel Grid.Row="3" Margin="16,6,16,10">
      <TextBlock x:Name="TxtStatus" Text="Ready." Foreground="{StaticResource Yellow}"
                 TextTrimming="CharacterEllipsis"/>
      <TextBlock Foreground="{StaticResource Dim}" Margin="0,4,0,0" TextTrimming="CharacterEllipsis"
                 Text="enter search    ctrl / shift-click select several    double-click add to a list, or edit an attribute    drag a divider to resize"/>
    </StackPanel>
  </Grid>
</Window>
'@

# ---------------------------------------------------------------- load XAML --
$reader = [System.Xml.XmlNodeReader]::new([xml]$xaml)
try { $Window = [Windows.Markup.XamlReader]::Load($reader) }
catch {
    # Say exactly what the layout loader objected to, so it can be reported and fixed.
    $why = $_.Exception.Message
    if ($_.Exception.InnerException) { $why += "`n`n" + $_.Exception.InnerException.Message }
    Show-StartupError "The window layout failed to load.`n`n$why"
    return
}

# Dark window frame to match the theme (Windows 10 2004+ and Windows 11). Where
# that isn't available the frame simply stays the system colour.
try {
    Add-Type -Namespace AdqaNative -Name Dwm -ErrorAction Stop -MemberDefinition @'
[DllImport("dwmapi.dll")]
public static extern int DwmSetWindowAttribute(System.IntPtr hwnd, int attribute, ref int value, int size);
'@
    $Window.Add_SourceInitialized({
        try {
            $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper $Window).Handle
            $on = 1
            [void][AdqaNative.Dwm]::DwmSetWindowAttribute($hwnd, 20, [ref]$on, 4)
        } catch { }
    })
} catch { }

$ui = @{}
([xml]$xaml).SelectNodes('//*[@*[local-name()="Name"]]') | ForEach-Object {
    $name = $_.Attributes['x:Name'].Value
    if ($name) { $ui[$name] = $Window.FindName($name) }
}

$script:CurrentSam = $null
$script:CurrentDn  = $null
$script:CurrentEnabled = $false
$script:CurrentMustChange = $false
$script:AttrList   = @()
$script:AttrWritable = @{}

# the computer open on the Computer Lookup page
$script:CompDn = $null
$script:CompName = $null
$script:CompDns = $null
$script:CompEnabled = $false
$script:CompAttrList = @()
$script:CompAttrWritable = @{}

# ------------------------------------------------------------------ helpers --
function Set-Status {
    param([string]$Message, [ValidateSet('info','ok','error')][string]$Kind = 'info')
    $ui.TxtStatus.Text = $Message
    $ui.TxtStatus.Foreground = switch ($Kind) {
        'ok'    { '#8FD68F' }
        'error' { '#FF6B68' }
        default { '#E5C07B' }
    }
    $Window.Dispatcher.Invoke([Windows.Threading.DispatcherPriority]::Render, [action]{})
    # An action has just finished (ok or error): check which DC is answering now.
    if ($Kind -ne 'info') { Update-DcLabel }
}

# ------------------------------------------------------- domain controller --
function Get-DcInfo {
    # Asks the directory which domain controller is answering. RootDSE describes
    # the server itself: dnsHostName is its name, and serverName is its place in
    # the site list (CN=<dc>,CN=Servers,CN=<site>,CN=Sites,...).
    $root = New-DirEntry 'RootDSE'
    try {
        $name = [string]$root.Properties['dnsHostName'].Value
        $site = ''
        if ([string]$root.Properties['serverName'].Value -match 'CN=Servers,CN=([^,]+),CN=Sites') { $site = $Matches[1] }
    } finally { $root.Dispose() }
    if (-not $name) { throw 'The server did not answer.' }
    @{ Name = $name; Site = $site }
}

function Update-DcLabel {
    # Shows the DC in the title line. Called at startup and after every action,
    # so when Windows moves to another DC the name follows - and says so.
    try {
        $info = Get-DcInfo
        if ($script:DcName -and $script:DcName -ne $info.Name -and -not $script:DcChosen) {
            $script:DcSwitch = "switched from $(($script:DcName -split '\.')[0]) at $(Get-Date -Format 'HH:mm')"
        }
        $script:DcName = $info.Name
        $script:DcSite = $info.Site
        $note = @()
        if ($info.Site) { $note += "site $($info.Site)" }
        if ($script:DcChosen) { $note += 'chosen by you' } else { $note += 'automatic' }
        if ($script:DcSwitch -and -not $script:DcChosen) { $note += $script:DcSwitch }
        $ui.TxtDc.Text = $info.Name
        $ui.TxtDc.Foreground = '#56C8D8'
        $ui.TxtDcNote.Text = '(' + ($note -join ', ') + ')'
    } catch {
        $ui.TxtDc.Text = 'no domain controller is answering'
        $ui.TxtDc.Foreground = '#FF6B68'
        $ui.TxtDcNote.Text = ''
    }
}

function Get-DcList {
    # Every domain controller of this domain, with its site where that can be read.
    $sites = @{}
    try {
        if ($script:ConfigNC) {
            $cs = New-Searcher -Filter '(objectClass=server)' -Props @('dnshostname', 'distinguishedname') -Base "CN=Sites,$($script:ConfigNC)"
            $cs.SizeLimit = 0
            $cs.PageSize = 200
            foreach ($r in $cs.FindAll()) {
                $host_ = [string](Get-Prop $r 'dnshostname')
                if ($host_ -and ([string](Get-Prop $r 'distinguishedname')) -match 'CN=Servers,CN=([^,]+),CN=Sites') {
                    $sites[$host_.ToLowerInvariant()] = $Matches[1]
                }
            }
        }
    } catch { }     # sites are a nicety; the list still works without them

    # 8192 marks a domain controller's own computer account
    $s = New-Searcher -Filter '(&(objectCategory=computer)(userAccountControl:1.2.840.113556.1.4.803:=8192))' -Props @('dnshostname')
    $s.SizeLimit = 0
    $s.PageSize = 200
    $names = @($s.FindAll() | ForEach-Object { [string](Get-Prop $_ 'dnshostname') } | Where-Object { $_ } | Sort-Object)
    foreach ($n in $names) {
        $site = $sites[$n.ToLowerInvariant()]
        [pscustomobject]@{ Name = $n; Note = $(if ($site) { "site $site" } else { '' }); Dc = $n }
    }
}

function Show-DcPicker {
    $items = New-Object System.Collections.ArrayList
    [void]$items.Add([pscustomobject]@{ Name = 'Automatic'; Note = 'let Windows choose, and switch if needed'; Dc = '' })
    try {
        Set-Status 'Listing domain controllers...'
        foreach ($dc in (Get-DcList)) { [void]$items.Add($dc) }
        $ui.TxtStatus.Text = "$($items.Count - 1) domain controller(s). Pick one, or Automatic."
    } catch {
        $ui.TxtStatus.Text = "Could not list the domain controllers: $($_.Exception.Message)"
        $ui.TxtStatus.Foreground = '#FF6B68'
    }
    $script:DcItems = $items
    $ui.TxtDcFilter.Text = ''
    Update-DcPickerList
    $ui.DcPicker.Visibility = 'Visible'
    $ui.LbDcs.Focus() | Out-Null
}

function Update-DcPickerList {
    # Every domain controller is listed; the filter only narrows what is shown.
    # "Automatic" always stays at the top.
    $f = $ui.TxtDcFilter.Text.Trim()
    $shown = @($script:DcItems | Where-Object { -not $_.Dc -or -not $f -or $_.Name -like "*$f*" -or $_.Note -like "*$f*" })
    $ui.LbDcs.ItemsSource = $shown
    # start on what is in use now
    $current = 0
    if ($script:DcChosen) {
        for ($i = 1; $i -lt $shown.Count; $i++) { if ($shown[$i].Dc -eq $script:DcName) { $current = $i } }
    }
    $ui.LbDcs.SelectedIndex = $current
}

function Set-Dc {
    # '' = automatic. A named DC is tried first; if it does not answer nothing changes.
    param([string]$Name)
    $before = @{ Prefix = $script:LdapPrefix; Chosen = $script:DcChosen }
    if ($Name) { $script:LdapPrefix = "LDAP://$Name/"; $script:DcChosen = $true }
    else       { $script:LdapPrefix = 'LDAP://';       $script:DcChosen = $false }
    try { [void](Get-DcInfo) }
    catch {
        $script:LdapPrefix = $before.Prefix; $script:DcChosen = $before.Chosen
        Set-Status "$Name is not answering over LDAP, so nothing was changed. ($($_.Exception.Message))" 'error'
        return
    }
    $script:DcSwitch = ''
    $script:DcName = ''          # a deliberate change is not a "switch"
    $ui.DcPicker.Visibility = 'Collapsed'
    if ($Name) { Set-Status "Now using $Name for this session." 'ok' }
    else       { Set-Status 'Back to automatic: Windows chooses the domain controller.' 'ok' }
}

function Invoke-DcPick {
    $pick = $ui.LbDcs.SelectedItem
    if ($pick) { Set-Dc $pick.Dc }
}

function Set-Chip {
    param($Border, $TextBlock, [string]$Text,
          [ValidateSet('success','danger','warning','neutral')][string]$Kind)
    $colors = switch ($Kind) {
        'success' { @('#16241A', '#8FD68F') }
        'danger'  { @('#2A1617', '#FF6B68') }
        'warning' { @('#2A2415', '#E5C07B') }
        'neutral' { @('#1B1E25', '#9AA1AE') }
    }
    $Border.Background    = $colors[0]
    $TextBlock.Foreground = $colors[1]
    $TextBlock.Text       = $Text
}

function New-RandomPassword {
    param([int]$Length = 16, [bool]$Symbols = $true, [bool]$NoAmbiguous = $true)
    $lower = 'abcdefghijkmnpqrstuvwxyz'; $upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ'
    $digit = '23456789';                 $sym   = '!@#$%^*-_=+?'
    if (-not $NoAmbiguous) { $lower += 'lo'; $upper += 'IO'; $digit += '01' }
    $sets = @($lower, $upper, $digit); if ($Symbols) { $sets += $sym }
    $all  = -join $sets
    $rng  = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $pick = {
        param($chars)
        $b = [byte[]]::new(4); $rng.GetBytes($b)
        $chars[[System.BitConverter]::ToUInt32($b,0) % $chars.Length]
    }
    $chars = foreach ($s in $sets) { & $pick $s }
    $chars += for ($i = $chars.Count; $i -lt $Length; $i++) { & $pick $all }
    -join ($chars | Sort-Object { Get-Random })
}

# LDAP value formatting
$script:FileTimeAttrs = @('pwdlastset','lastlogontimestamp','lastlogon','badpasswordtime',
                          'lockouttime','accountexpires','lastlogoff')
function Format-LdapValue {
    param([string]$Name, $Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [byte[]]) {
        if ($Name -eq 'objectsid')  { try { return ([System.Security.Principal.SecurityIdentifier]::new($Value, 0)).Value } catch {} }
        if ($Name -eq 'objectguid') { try { return ([guid]::new($Value)).Guid } catch {} }
        return "<binary, $($Value.Length) bytes>"
    }
    if (($Value -is [long]) -and ($script:FileTimeAttrs -contains $Name)) {
        if ($Value -le 0 -or $Value -ge 9223372036854775807) { return 'never / not set' }
        try { return ([datetime]::FromFileTime($Value)).ToString('MMM d, yyyy h:mm tt') } catch { return "$Value" }
    }
    "$Value"
}

function Join-Facts {
    # Joins short "label: value" facts into one line that, where it has to wrap,
    # breaks between facts and not inside one (the spaces inside are made
    # non-breaking).
    param([string[]]$Facts)
    $nbsp = [string][char]0xA0
    (@($Facts | Where-Object { $_ }) | ForEach-Object { $_ -replace ' ', $nbsp }) -join '     '
}

function Get-Prop {  # first value of an LDAP property from a SearchResult, or $null
    param($Result, [string]$Name)
    if ($Result.Properties.Contains($Name) -and $Result.Properties[$Name].Count -gt 0) {
        return $Result.Properties[$Name][0]
    }
    $null
}

function Get-UserEntry { param([string]$Dn) New-DirEntry $Dn }

# ------------------------------------------------------ distinguished names --
# A distinguished name is a list of parts separated by commas, but a comma that
# belongs to a name is written "\," - as in CN=Rivera\, Jordan,OU=Staff,DC=... -
# so it cannot simply be split on commas.
function Split-Dn {
    param([string]$Dn)
    $parts = New-Object System.Collections.Generic.List[string]
    $part = New-Object System.Text.StringBuilder
    $escaped = $false
    foreach ($ch in $Dn.ToCharArray()) {
        if ($escaped)        { [void]$part.Append($ch); $escaped = $false }
        elseif ($ch -eq '\') { [void]$part.Append($ch); $escaped = $true }
        elseif ($ch -eq ',') { $parts.Add($part.ToString()); $part.Length = 0 }
        else                 { [void]$part.Append($ch) }
    }
    if ($part.Length) { $parts.Add($part.ToString()) }
    , $parts.ToArray()
}

function Get-DnParent {
    # Where the object lives: everything after its own name.
    param([string]$Dn)
    $parts = Split-Dn $Dn
    if ($parts.Count -le 1) { return '' }
    $parts[1..($parts.Count - 1)] -join ','
}

function Get-DnName {
    # The object's own name as a person reads it: CN=Rivera\, Jordan  ->  Rivera, Jordan
    param([string]$Dn)
    $parts = Split-Dn $Dn
    if ($parts.Count -eq 0) { return '' }
    ($parts[0] -replace '^[^=]+=', '') -replace '\\(.)', '$1'
}

# ------------------------------------------------------------ member of what --
function Get-PrimaryGroup {
    # An account's primary group (Domain Users, Domain Computers ...). It is a
    # member of that one too, but the directory does not list it in memberOf:
    # it stores only the group's number, which is combined with the domain part
    # of the account's own SID to find the group.
    param($Result)
    try {
        $rid = Get-Prop $Result 'primarygroupid'
        if ($null -eq $rid -or -not $Result.Properties.Contains('objectsid')) { return $null }
        # read in place: handing a byte array back from a function would take it apart
        $sid = $Result.Properties['objectsid'][0]
        if (-not ($sid -is [byte[]])) { return $null }
        $own = (New-Object System.Security.Principal.SecurityIdentifier ($sid, 0)).Value
        $groupSid = ($own -replace '-\d+$', '') + "-$rid"
        $g = (New-Searcher -Filter "(&(objectCategory=group)(objectSid=$groupSid))" -Props @('name', 'distinguishedname')).FindOne()
        if (-not $g) { return $null }
        [pscustomobject]@{ Name = "$(Get-Prop $g 'name')  (primary group)"; Dn = [string](Get-Prop $g 'distinguishedname'); Primary = $true }
    }
    catch { $null }
}

function Get-MemberOfList {
    # The groups an account is in: its primary group first, then the ones the
    # directory lists, by name.
    param($Result)
    $groups = @()
    if ($Result.Properties.Contains('memberof')) {
        $groups = @($Result.Properties['memberof'] | ForEach-Object {
            [pscustomobject]@{ Name = (Get-DnName "$_"); Dn = "$_"; Primary = $false }
        } | Sort-Object Name)
    }
    $primary = Get-PrimaryGroup $Result
    if ($primary) { $groups = @($primary) + $groups }
    $groups
}

# ----------------------------------------------------------- attribute rows --
function Get-AttrRows {
    # Every attribute an object may have, the way the Attribute Editor in AD
    # Users and Computers lists them. Ones with no value show <not set>. The
    # directory itself says which attributes exist for the object
    # (allowedAttributes) and which of them this account may write
    # (allowedAttributesEffective).
    # $Result: the object as a search returned it. Returns @{ List; Writable }.
    param($Result, [string]$Dn)
    $setNames = @{}
    foreach ($n in $Result.Properties.PropertyNames) { $setNames[([string]$n).ToLowerInvariant()] = [string]$n }
    $proper = @{}                   # lower-case name -> the name as the schema spells it
    $writable = @{}                 # lower-case names this account may change
    try {
        $entry = New-DirEntry $Dn
        $entry.RefreshCache(@('allowedAttributes', 'allowedAttributesEffective'))
        foreach ($a in $entry.Properties['allowedAttributes']) { $proper[([string]$a).ToLowerInvariant()] = [string]$a }
        foreach ($a in $entry.Properties['allowedAttributesEffective']) { $writable[([string]$a).ToLowerInvariant()] = $true }
        $entry.Dispose()
    } catch { }     # without those lists, only attributes that have values are shown
    $keys = @(@($setNames.Keys) + @($proper.Keys) | Sort-Object -Unique)
    $list = @(foreach ($k in $keys) {
        $isSet = $setNames.ContainsKey($k)
        $value = '<not set>'
        if ($isSet) { $value = (@($Result.Properties[$setNames[$k]] | ForEach-Object { Format-LdapValue $k $_ }) -join ';  ') }
        $name = $k
        if ($proper.ContainsKey($k)) { $name = $proper[$k] }
        $access = ''
        if ($writable.Count -and -not $writable.ContainsKey($k)) { $access = 'read-only' }
        [pscustomobject]@{ Name = $name; Value = $value; Access = $access; IsSet = $isSet }
    })
    @{ List = $list; Writable = $writable }
}

# --------------------------------------------------------------- load user --
function Load-User {
    param([string]$Sam)
    try {
        Set-Status "Loading $Sam..."
        $safe = $Sam -replace '\\','\5c' -replace '\*','\2a' -replace '\(','\28' -replace '\)','\29'

        # full attribute read (all non-constructed attributes)
        $s1 = New-Searcher -Filter "(&(objectClass=user)(sAMAccountName=$safe))"
        $r  = $s1.FindOne()
        if (-not $r) { Set-Status "User $Sam not found." 'error'; return }

        # constructed attributes need an explicit request
        $s2 = New-Searcher -Filter "(&(objectClass=user)(sAMAccountName=$safe))" `
              -Props @('msds-userpasswordexpirytimecomputed','msds-user-account-control-computed')
        $r2 = $s2.FindOne()

        $dn  = [string](Get-Prop $r 'distinguishedname')
        $uac = [int](Get-Prop $r 'useraccountcontrol')
        $script:CurrentSam = [string](Get-Prop $r 'samaccountname')
        $script:CurrentDn  = $dn
        $script:CurrentEnabled = -not ($uac -band 2)

        $display = Get-Prop $r 'displayname'; if (-not $display) { $display = Get-Prop $r 'name' }
        $ui.TxtDisplayName.Text = [string]$display
        $ui.TxtUpn.Text = "$($script:CurrentSam)   |   $(Get-Prop $r 'userprincipalname')"

        # enabled / disabled
        if ($script:CurrentEnabled) { Set-Chip $ui.ChipEnabled $ui.ChipEnabledText 'Enabled' 'success'; $ui.BtnToggleEnabled.Content = 'Disable' }
        else                        { Set-Chip $ui.ChipEnabled $ui.ChipEnabledText 'Disabled' 'danger'; $ui.BtnToggleEnabled.Content = 'Enable' }

        # locked out (UF_LOCKOUT bit of the computed UAC)
        $uacComputed = 0
        if ($r2) { $v = Get-Prop $r2 'msds-user-account-control-computed'; if ($null -ne $v) { $uacComputed = [long]$v } }
        if ($uacComputed -band 0x10) { Set-Chip $ui.ChipLocked $ui.ChipLockedText 'LOCKED OUT' 'danger'; $ui.BtnUnlock.IsEnabled = $true }
        else                         { Set-Chip $ui.ChipLocked $ui.ChipLockedText 'Not locked' 'success'; $ui.BtnUnlock.IsEnabled = $false }

        # must-change-at-next-logon flag (pwdLastSet = 0)
        $pls = Get-Prop $r 'pwdlastset'
        $script:CurrentMustChange = ($null -ne $pls -and [long]$pls -eq 0)
        $ui.BtnToggleMustChange.Content = if ($script:CurrentMustChange) { 'Clear Must-Change Flag' } else { 'Require Change at Logon' }

        # password expiry (constructed attr honors fine-grained policies)
        if ($script:CurrentMustChange) { Set-Chip $ui.ChipPwd $ui.ChipPwdText 'Must change password at next logon' 'warning' }
        elseif ($uac -band 0x10000) { Set-Chip $ui.ChipPwd $ui.ChipPwdText 'Password never expires' 'neutral' }
        else {
            $raw = $null; if ($r2) { $raw = Get-Prop $r2 'msds-userpasswordexpirytimecomputed' }
            if ($null -eq $raw -or [long]$raw -le 0 -or [long]$raw -ge 9223372036854775807) {
                Set-Chip $ui.ChipPwd $ui.ChipPwdText 'Password expiry: n/a' 'warning'
            }
            else {
                $expiry = [datetime]::FromFileTime([long]$raw)
                $days   = [math]::Floor(($expiry - (Get-Date)).TotalDays)
                if     ($expiry -lt (Get-Date)) { Set-Chip $ui.ChipPwd $ui.ChipPwdText "Password EXPIRED $($expiry.ToString('MMM d, yyyy'))" 'danger' }
                elseif ($days -le 7)            { Set-Chip $ui.ChipPwd $ui.ChipPwdText "Password expires $($expiry.ToString('MMM d, yyyy h:mm tt'))  ($days d)" 'warning' }
                else                            { Set-Chip $ui.ChipPwd $ui.ChipPwdText "Password expires $($expiry.ToString('MMM d, yyyy h:mm tt'))  ($days d)" 'success' }
            }
        }

        # meta line
        $lastLogon = Format-LdapValue 'lastlogontimestamp' (Get-Prop $r 'lastlogontimestamp')
        $pwdSet    = Format-LdapValue 'pwdlastset' (Get-Prop $r 'pwdlastset')
        if (-not $lastLogon) { $lastLogon = 'never' }
        $bad = Get-Prop $r 'badpwdcount'; if ($null -eq $bad) { $bad = 0 }
        $ui.TxtMeta.Text = Join-Facts "Last logon: $lastLogon", "Password set: $pwdSet", "Bad pwd count: $bad"
        $ui.TxtDn.Text = "DN: $dn"      # the whole distinguished name: the account's own name, then where it lives

        # attributes table
        $rows = Get-AttrRows $r $dn
        $script:AttrList = $rows.List
        $script:AttrWritable = $rows.Writable
        $ui.TxtAttrFilter.Text = ''
        Update-AttrGrid

        # groups
        $groups = @(Get-MemberOfList $r)
        $ui.LbGroups.ItemsSource = $groups
        $ui.TxtUserGroupCount.Text = "$($groups.Count) group(s)"
        $ui.BtnLeaveGroups.IsEnabled = $false
        $ui.DetailGrid.Visibility = 'Visible'
        Set-Status "Loaded $($script:CurrentSam)." 'ok'
    }
    catch { Set-Status "Failed to load user: $($_.Exception.Message)" 'error' }
}

# ------------------------------------------------------------------- search --
function Invoke-Search {
    $q = $ui.TxtSearch.Text.Trim()
    if (-not $q) { return }
    try {
        Set-Status "Searching for '$q'..."
        $e = $q -replace '\\','\5c' -replace '\*','\2a' -replace '\(','\28' -replace '\)','\29'
        $s = New-Searcher -Filter "(&(objectCategory=person)(objectClass=user)(|(anr=$e)(mail=$e*)(sAMAccountName=$e*)))" `
             -Props @('displayname','name','samaccountname')
        $results = @($s.FindAll() | ForEach-Object {
            $nm = Get-Prop $_ 'displayname'; if (-not $nm) { $nm = Get-Prop $_ 'name' }
            [pscustomobject]@{ Name = [string]$nm; Sam = [string](Get-Prop $_ 'samaccountname') }
        } | Sort-Object Name)
        $ui.LbResults.ItemsSource = $results
        $ui.TxtResultCount.Text = "Results ($($results.Count))"
        if ($results.Count -eq 1) { $ui.LbResults.SelectedIndex = 0 }
        Set-Status "$($results.Count) result(s)." 'ok'
    }
    catch { Set-Status "Search failed: $($_.Exception.Message)" 'error' }
}

$ui.BtnSearch.Add_Click({ Invoke-Search })
$ui.TxtSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-Search } })

$ui.LbResults.Add_SelectionChanged({
    $sel = $ui.LbResults.SelectedItem
    if ($sel) { $ui.ResetArea.Visibility = 'Collapsed'; Load-User $sel.Sam }
})

# ------------------------------------------------------------------ actions --
$ui.BtnUnlock.Add_Click({
    if (-not $script:CurrentDn) { return }
    try {
        $entry = Get-UserEntry $script:CurrentDn
        $entry.Properties['lockoutTime'].Value = 0
        $entry.CommitChanges()
        Set-Status "$script:CurrentSam unlocked." 'ok'
        Load-User $script:CurrentSam
    }
    catch { Set-Status "Unlock failed: $($_.Exception.Message)" 'error' }
})

$ui.BtnToggleEnabled.Add_Click({
    if (-not $script:CurrentDn) { return }
    try {
        $entry = Get-UserEntry $script:CurrentDn
        $uac = [int]$entry.Properties['userAccountControl'].Value
        if ($script:CurrentEnabled) {
            if (-not (Confirm-Action -Text ("Disable account '$script:CurrentSam'?") -Title 'Confirm' -Icon 'Warning')) { return }
            $entry.Properties['userAccountControl'].Value = $uac -bor 2
            $entry.CommitChanges()
            Set-Status "$script:CurrentSam disabled." 'ok'
        }
        else {
            $entry.Properties['userAccountControl'].Value = $uac -band (-bnot 2)
            $entry.CommitChanges()
            Set-Status "$script:CurrentSam enabled." 'ok'
        }
        Load-User $script:CurrentSam
    }
    catch { Set-Status "Failed: $($_.Exception.Message)" 'error' }
})

$ui.BtnRefresh.Add_Click({
    if ($script:CurrentSam) { Load-User $script:CurrentSam }
})

# --------------------------------------------- must-change-at-logon toggle --
$ui.BtnToggleMustChange.Add_Click({
    if (-not $script:CurrentDn) { return }
    try {
        $entry = Get-UserEntry $script:CurrentDn
        if ($script:CurrentMustChange) {
            # clearing the flag stamps the password as set TODAY, restarting the expiry clock
            if (-not (Confirm-Action -Text ("Clear the must-change flag for '$script:CurrentSam'?`n`nThis marks the password as set today, restarting the expiration clock without changing the password.") -Title 'Confirm' -Icon 'Question')) { return }
            $entry.Properties['pwdLastSet'].Value = -1
            $entry.CommitChanges()
            Set-Status "Must-change flag cleared for $script:CurrentSam - password expiry clock restarted from today." 'ok'
        }
        else {
            if (-not (Confirm-Action -Text ("Require '$script:CurrentSam' to change password at next logon?") -Title 'Confirm' -Icon 'Question')) { return }
            $entry.Properties['pwdLastSet'].Value = 0
            $entry.CommitChanges()
            Set-Status "$script:CurrentSam must now change password at next logon." 'ok'
        }
        Load-User $script:CurrentSam
    }
    catch { Set-Status "Failed to toggle must-change flag: $($_.Exception.Message)" 'error' }
})

# ----------------------------------------------------------- reset password --
$ui.BtnResetPwd.Add_Click({
    if ($ui.ResetArea.Visibility -eq 'Visible') { $ui.ResetArea.Visibility = 'Collapsed' }
    else {
        $ui.TxtNewPwd.Text = New-RandomPassword -Length 16
        $ui.ResetArea.Visibility = 'Visible'
    }
})

$ui.BtnGenPwd.Add_Click({ $ui.TxtNewPwd.Text = New-RandomPassword -Length 16 })

$ui.BtnCopyPwd.Add_Click({
    if ($ui.TxtNewPwd.Text) { Set-ClipboardText $ui.TxtNewPwd.Text; Set-Status 'Password copied to clipboard.' 'ok' }
})

$ui.BtnSetPwd.Add_Click({
    if (-not $script:CurrentDn) { return }
    $pwd = $ui.TxtNewPwd.Text
    if ($pwd.Length -lt 8) { Set-Status 'Password must be at least 8 characters.' 'error'; return }
    if (-not (Confirm-Action -Text ("Reset password for '$script:CurrentSam'?") -Title 'Confirm password reset' -Icon 'Warning')) { return }
    try {
        $entry = Get-UserEntry $script:CurrentDn
        $entry.Invoke('SetPassword', @($pwd))   # Kerberos kpasswd (464) or SMB (445)
        if ($ui.ChkMustChange.IsChecked) {
            $entry.Properties['pwdLastSet'].Value = 0
            $entry.CommitChanges()
        }
        Set-Status "Password reset for $script:CurrentSam." 'ok'
        Load-User $script:CurrentSam
    }
    catch {
        $msg = $_.Exception.Message
        if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        Set-Status "Password reset failed: $msg" 'error'
    }
})

# --------------------------------------------------------- attribute editor --
# The Attributes tab lists every attribute the object may have. Double-click
# one (or select it and press Edit) to change it, as in the Attribute Editor of
# AD Users and Computers. User Lookup and Computer Lookup each have such a tab;
# the code below serves both, and is told which by $Kind.

function Get-AttrPage {
    # One page's Attributes tab, and the object it is showing.
    param([string]$Kind = 'User')
    if ($Kind -eq 'Computer') {
        return @{ Kind = 'Computer'; Dn = $script:CompDn; Label = $script:CompName
                  List = $script:CompAttrList; Writable = $script:CompAttrWritable
                  Grid = $ui.DgCompAttrs; Filter = $ui.TxtCompAttrFilter; All = $ui.ChkCompAttrAll; Edit = $ui.BtnCompAttrEdit }
    }
    @{ Kind = 'User'; Dn = $script:CurrentDn; Label = $script:CurrentSam
       List = $script:AttrList; Writable = $script:AttrWritable
       Grid = $ui.DgAttrs; Filter = $ui.TxtAttrFilter; All = $ui.ChkAttrAll; Edit = $ui.BtnAttrEdit }
}

function Update-AttrGrid {
    # Applies the filter box and the "Show unset too" box to the table.
    param([string]$Kind = 'User')
    $page = Get-AttrPage $Kind
    $f = $page.Filter.Text
    $all = [bool]$page.All.IsChecked
    $page.Grid.ItemsSource = @($page.List | Where-Object {
        ($all -or $_.IsSet) -and (-not $f -or $_.Name -like "*$f*" -or $_.Value -like "*$f*")
    })
    $page.Edit.IsEnabled = $false
}
$ui.TxtAttrFilter.Add_TextChanged({ Update-AttrGrid })
$ui.ChkAttrAll.Add_Click({ Update-AttrGrid })
$ui.TxtCompAttrFilter.Add_TextChanged({ Update-AttrGrid 'Computer' })
$ui.ChkCompAttrAll.Add_Click({ Update-AttrGrid 'Computer' })

function Get-SelectedAttr {
    param([string]$Kind = 'User')
    $grid = (Get-AttrPage $Kind).Grid
    if ($grid.SelectedCells.Count) { return $grid.SelectedCells[0].Item }
    $null
}

function Get-AttrSchema {
    # What kind of value an attribute holds, read from the directory's schema.
    param([string]$Name)
    $s = New-Searcher -Filter "(lDAPDisplayName=$(ConvertTo-LdapSafe $Name))" -Props @('attributesyntax', 'issinglevalued') -Base $script:SchemaNC
    $r = $s.FindOne()
    if (-not $r) { throw "The schema has no attribute called $Name." }
    $kind = switch ([string](Get-Prop $r 'attributesyntax')) {
        '2.5.5.12' { 'text' }       # Unicode string
        '2.5.5.5'  { 'text' }       # printable / IA5 string
        '2.5.5.4'  { 'text' }       # case-insensitive string
        '2.5.5.6'  { 'text' }       # numeric string
        '2.5.5.2'  { 'text' }       # object identifier
        '2.5.5.1'  { 'dn' }         # distinguished name of another object
        '2.5.5.8'  { 'bool' }
        '2.5.5.9'  { 'int' }        # integer or enumeration
        '2.5.5.16' { 'large' }      # large integer (also used for dates such as accountExpires)
        '2.5.5.11' { 'time' }
        '2.5.5.10' { 'binary' }     # octet string (photos, GUIDs, certificates)
        '2.5.5.17' { 'binary' }     # SID
        '2.5.5.15' { 'binary' }     # security descriptor
        default    { 'other' }
    }
    @{ Kind = $kind; Single = [bool](Get-Prop $r 'issinglevalued') }
}

function Show-AttrEditor {
    param($Row, [string]$Kind = 'User')
    $page = Get-AttrPage $Kind
    if (-not $Row -or -not $page.Dn) { return }
    $name = [string]$Row.Name
    $key  = $name.ToLowerInvariant()
    try {
        if ($page.Writable.Count -and -not $page.Writable.ContainsKey($key)) {
            Set-Status "$name is read-only: the directory does not let this account change it." 'error'
            return
        }
        Set-Status "Reading $name..."
        $schema = Get-AttrSchema $name
        if ($schema.Kind -eq 'binary') { Set-Status "$name holds binary data, which this editor cannot change." 'error'; return }
        if ($schema.Kind -eq 'time')   { Set-Status "$name is a date-and-time attribute, which this editor cannot change yet." 'error'; return }
        if ($schema.Kind -eq 'other')  { Set-Status "$name holds a kind of value this editor cannot change." 'error'; return }

        # the values as they are stored, not as the table formats them
        $s = New-Searcher -Filter '(objectClass=*)' -Props @($name) -Base $page.Dn -Scope Base
        $r = $s.FindOne()
        $old = @()
        if ($r -and $r.Properties.Contains($key)) {
            $old = @($r.Properties[$key] | ForEach-Object { if ($_ -is [bool]) { "$_".ToUpperInvariant() } else { "$_" } })
        }

        $what = switch ($schema.Kind) {
            'text'  { 'Text.' }
            'dn'    { 'The distinguished name of another object, e.g. CN=Dana Whitfield,OU=Staff,DC=example,DC=com.' }
            'bool'  { 'TRUE or FALSE.' }
            'int'   { 'A whole number.' }
            'large' { if ($script:FileTimeAttrs -contains $key) { 'A whole number, or a date such as 12/31/2027 (0 means never).' } else { 'A whole number.' } }
        }
        if ($schema.Single) { $what += '  One value.' } else { $what += '  Can hold several values: one per line.' }

        $script:AttrEdit = @{ Name = $name; Key = $key; Kind = $schema.Kind; Single = $schema.Single; Old = $old
                              Page = $page.Kind; Dn = $page.Dn; Label = $page.Label }
        $ui.TxtAttrEditName.Text = "$name   on $($page.Label)"
        $ui.TxtAttrEditInfo.Text = $what
        $ui.TxtAttrEditValue.Text = ($old -join "`r`n")
        $ui.AttrEditor.Visibility = 'Visible'
        $ui.TxtAttrEditValue.Focus() | Out-Null
        $ui.TxtAttrEditValue.SelectAll()
        Set-Status "Editing $name. Save writes it to the directory; esc cancels."
    }
    catch { Set-Status "Could not open ${name}: $($_.Exception.Message)" 'error' }
}

function ConvertTo-AttrValue {
    # Turns one typed line into the value to store. Returns @{ Value; Text }.
    param($Edit, [string]$Line)
    switch ($Edit.Kind) {
        'bool' {
            if ($Line -match '^(true|yes|1)$')  { return @{ Value = $true;  Text = 'TRUE' } }
            if ($Line -match '^(false|no|0)$')  { return @{ Value = $false; Text = 'FALSE' } }
            throw "$($Edit.Name) takes TRUE or FALSE."
        }
        'int' {
            $n = 0
            if (-not [int]::TryParse($Line, [ref]$n)) { throw "$($Edit.Name) takes a whole number." }
            return @{ Value = $n; Text = "$n" }
        }
        'large' {
            $n = [long]0
            if (-not [long]::TryParse($Line, [ref]$n)) {
                $d = [datetime]::MinValue
                if (($script:FileTimeAttrs -contains $Edit.Key) -and [datetime]::TryParse($Line, [ref]$d)) { $n = $d.ToFileTime() }
                elseif ($script:FileTimeAttrs -contains $Edit.Key) { throw "$($Edit.Name) takes a whole number or a date such as 12/31/2027." }
                else { throw "$($Edit.Name) takes a whole number." }
            }
            # Small values go in as plain integers (the same way the app sets
            # pwdLastSet); anything bigger needs the directory's own 64-bit type.
            if ($n -ge [int]::MinValue -and $n -le [int]::MaxValue) { return @{ Value = [int]$n; Text = "$n" } }
            $li = New-Object -ComObject LargeInteger
            $bytes = [System.BitConverter]::GetBytes($n)
            # set through the COM interface itself: PowerShell's own view of this object is unreliable
            $set = [System.Reflection.BindingFlags]::SetProperty
            [void]$li.GetType().InvokeMember('LowPart',  $set, $null, $li, @([System.BitConverter]::ToInt32($bytes, 0)))
            [void]$li.GetType().InvokeMember('HighPart', $set, $null, $li, @([System.BitConverter]::ToInt32($bytes, 4)))
            return @{ Value = $li; Text = "$n" }
        }
        default { return @{ Value = $Line; Text = $Line } }
    }
}

function Save-AttrEdit {
    param([switch]$Clear)
    $e = $script:AttrEdit
    if (-not $e) { return }
    try {
        $new = @()
        if (-not $Clear) {
            $lines = @($ui.TxtAttrEditValue.Text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
            if ($e.Single -and $lines.Count -gt 1) { throw "$($e.Name) holds one value. Put it on a single line." }
            $new = @(foreach ($line in $lines) { ConvertTo-AttrValue $e $line })
        }
        $short = { param($values) $t = ($values -join '; '); if (-not $t) { $t = '<not set>' }; if ($t.Length -gt 300) { $t = $t.Substring(0, 300) + '...' }; $t }
        $oldText = & $short $e.Old
        $newText = & $short @($new | ForEach-Object { $_.Text })
        if ((@($e.Old) -join "`n") -ceq (@($new | ForEach-Object { $_.Text }) -join "`n")) {
            $ui.AttrEditor.Visibility = 'Collapsed'
            Set-Status 'Nothing was changed.'
            return
        }
        if (-not (Confirm-Action -Text ("Change $($e.Name) on $($e.Label)?`n`nFrom:  $oldText`n`nTo:      $newText") -Title 'Confirm' -Icon 'Warning')) { return }

        Set-Status "Writing $($e.Name)..."
        $entry = New-DirEntry $e.Dn
        if ($new.Count -eq 0)     { $entry.Properties[$e.Name].Clear() }
        elseif ($new.Count -eq 1) { $entry.Properties[$e.Name].Value = $new[0].Value }
        else                      { $entry.Properties[$e.Name].Value = [object[]]@($new | ForEach-Object { $_.Value }) }
        $entry.CommitChanges()

        $ui.AttrEditor.Visibility = 'Collapsed'
        $script:AttrEdit = $null
        # show the object as the directory now has it
        if ($e.Page -eq 'Computer') {
            Load-Computer $e.Dn
            Set-Status "Changed $($e.Name) on $($script:CompName)." 'ok'
            return
        }
        $sam = $e.Label                # the logon name itself may be what changed
        if ($e.Key -eq 'samaccountname' -and $new.Count -eq 1) { $sam = $new[0].Text }
        Load-User $sam
        Set-Status "Changed $($e.Name) on $sam." 'ok'
    }
    catch { Set-Status "Could not change $($e.Name): $($_.Exception.Message)" 'error' }
}

function Close-AttrEditor {
    $ui.AttrEditor.Visibility = 'Collapsed'
    $script:AttrEdit = $null
    Set-Status 'Ready.'
}

$ui.DgAttrs.Add_SelectedCellsChanged({ $ui.BtnAttrEdit.IsEnabled = [bool](Get-SelectedAttr) })
$ui.DgAttrs.Add_MouseDoubleClick({ Show-AttrEditor (Get-SelectedAttr) })
$ui.BtnAttrEdit.Add_Click({ Show-AttrEditor (Get-SelectedAttr) })
$ui.DgCompAttrs.Add_SelectedCellsChanged({ $ui.BtnCompAttrEdit.IsEnabled = [bool](Get-SelectedAttr 'Computer') })
$ui.DgCompAttrs.Add_MouseDoubleClick({ Show-AttrEditor (Get-SelectedAttr 'Computer') 'Computer' })
$ui.BtnCompAttrEdit.Add_Click({ Show-AttrEditor (Get-SelectedAttr 'Computer') 'Computer' })
$ui.BtnAttrSave.Add_Click({ Save-AttrEdit })
$ui.BtnAttrClear.Add_Click({ Save-AttrEdit -Clear })
$ui.BtnAttrCancel.Add_Click({ Close-AttrEditor })
$ui.TxtAttrEditValue.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { Close-AttrEditor } })

# ------------------------------------------------------------------- groups --
$script:CurrentGroup   = $null
$script:CurrentMembers = @()

function ConvertTo-LdapSafe { param([string]$Text)
    $Text -replace '\\','\5c' -replace '\*','\2a' -replace '\(','\28' -replace '\)','\29'
}

function Find-Groups {
    # Groups whose name matches what was typed.
    param([string]$Text)
    $e = ConvertTo-LdapSafe $Text
    # substring match on the whole phrase, OR every word appearing anywhere in the name.
    # "Test Group" therefore finds "Sales-Test Group folder permissions".
    $words   = @($e -split '\s+' | Where-Object { $_ })
    $perWord = -join ($words | ForEach-Object { "(cn=*$_*)" })
    $filter  = "(&(objectCategory=group)(|(cn=*$e*)(sAMAccountName=*$e*)(&$perWord)))"
    $s = New-Searcher -Filter $filter -Props @('name','samaccountname','description','distinguishedname')
    $s.SizeLimit = 200
    @($s.FindAll() | ForEach-Object {
        [pscustomobject]@{
            Name = [string](Get-Prop $_ 'name')
            Sam  = [string](Get-Prop $_ 'samaccountname')
            Desc = [string](Get-Prop $_ 'description')
            Dn   = [string](Get-Prop $_ 'distinguishedname')
        }
    } | Sort-Object Name)
}

function Add-GroupMember {
    # Puts one member (a person, a computer, another group) into one group.
    param([string]$GroupDn, [string]$MemberDn)
    $group = New-DirEntry $GroupDn
    [void]$group.Properties['member'].Add($MemberDn)
    $group.CommitChanges()
}

function Invoke-GroupSearch {
    $q = $ui.TxtGroupSearch.Text.Trim()
    if (-not $q) { return }
    try {
        Set-Status "Searching groups for '$q'..."
        $results = @(Find-Groups $q)
        $ui.LbGroupResults.ItemsSource = $results
        $ui.TxtGroupCount.Text = "Results ($($results.Count))"
        if ($results.Count -eq 1) { $ui.LbGroupResults.SelectedIndex = 0 }
        Set-Status "$($results.Count) group(s) found." 'ok'
    }
    catch { Set-Status "Group search failed: $($_.Exception.Message)" 'error' }
}

function Get-GroupMembers {
    param([string]$GroupDn, [bool]$Nested = $false)
    $safeDn = ConvertTo-LdapSafe $GroupDn
    $filter = if ($Nested) { "(memberOf:1.2.840.113556.1.4.1941:=$safeDn)" } else { "(memberOf=$safeDn)" }
    $s = New-Searcher -Filter $filter -Props @('displayname','name','samaccountname','mail','objectclass','distinguishedname')
    $s.SizeLimit = 0
    $s.PageSize  = 500
    @($s.FindAll() | ForEach-Object {
        $nm = Get-Prop $_ 'displayname'; if (-not $nm) { $nm = Get-Prop $_ 'name' }
        $classes = @($_.Properties['objectclass'] | ForEach-Object { "$_" })
        [pscustomobject]@{
            Name    = [string]$nm
            Account = [string](Get-Prop $_ 'samaccountname')
            Email   = [string](Get-Prop $_ 'mail')
            Type    = if ($classes -contains 'group') { 'group' } elseif ($classes -contains 'computer') { 'computer' } else { 'user' }
            Dn      = [string](Get-Prop $_ 'distinguishedname')
        }
    } | Sort-Object Name)
}

function Load-Group {
    param($Group)
    try {
        Set-Status "Loading members of $($Group.Name)..."
        $script:CurrentGroup = $Group
        $ui.TxtGroupName.Text = $Group.Name
        $ui.TxtGroupDesc.Text = if ($Group.Desc) { $Group.Desc } else { $Group.Dn }
        $script:CurrentMembers = Get-GroupMembers -GroupDn $Group.Dn -Nested ([bool]$ui.ChkNested.IsChecked)
        $ui.DgMembers.ItemsSource = $script:CurrentMembers
        $nested = if ($ui.ChkNested.IsChecked) { ' (incl. nested)' } else { '' }
        $ui.TxtMemberCount.Text = "$($script:CurrentMembers.Count) member(s)$nested"
        $ui.GroupDetail.Visibility = 'Visible'
        Set-Status "Loaded $($Group.Name)." 'ok'
    }
    catch { Set-Status "Failed to load group: $($_.Exception.Message)" 'error' }
}

function Export-MembersCsv {
    param($Rows, [string]$DefaultName)
    if (-not $Rows -or @($Rows).Count -eq 0) { Set-Status 'Nothing to export.' 'error'; return }
    $path = Get-SavePath $DefaultName
    if ($path) {
        $Rows | Select-Object Name, Account, Email | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Set-Status "Exported $(@($Rows).Count) row(s) to $path." 'ok'
    }
}

$ui.BtnGroupSearch.Add_Click({ Invoke-GroupSearch })
$ui.TxtGroupSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-GroupSearch } })

# combine list: collect groups across multiple searches, then export once
$script:CombineList = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$ui.LbCombine.ItemsSource = $script:CombineList

function Update-CombineUi {
    $n = $script:CombineList.Count
    $ui.TxtCombineCount.Text = "Combine list ($n)"
    $ui.BtnExportCombined.IsEnabled = ($n -gt 0)
    $ui.BtnExportCombined.Content = if ($n -gt 0) { "Export Combined CSV ($n groups)" } else { 'Export Combined CSV' }
}

$ui.LbGroupResults.Add_SelectionChanged({ param($s, $e)
    $ui.BtnAddToCombine.IsEnabled = ($ui.LbGroupResults.SelectedItems.Count -gt 0)
    if ($e.AddedItems.Count -gt 0) { Load-Group $e.AddedItems[$e.AddedItems.Count - 1] }
})

$ui.BtnAddToCombine.Add_Click({
    foreach ($g in @($ui.LbGroupResults.SelectedItems)) {
        if (-not ($script:CombineList | Where-Object { $_.Dn -eq $g.Dn })) { $script:CombineList.Add($g) }
    }
    Update-CombineUi
})

$ui.LbGroupResults.Add_MouseDoubleClick({
    $g = $ui.LbGroupResults.SelectedItem
    if ($g -and -not ($script:CombineList | Where-Object { $_.Dn -eq $g.Dn })) { $script:CombineList.Add($g); Update-CombineUi }
})

$ui.BtnRemoveCombine.Add_Click({
    foreach ($g in @($ui.LbCombine.SelectedItems)) { [void]$script:CombineList.Remove($g) }
    Update-CombineUi
})

$ui.BtnClearCombine.Add_Click({ $script:CombineList.Clear(); Update-CombineUi })

$ui.ChkNested.Add_Click({
    if ($script:CurrentGroup) { Load-Group $script:CurrentGroup }
})

function Remove-GroupMember {
    # Takes one member out of one group. Uses the directory's own "remove
    # member" operation, which works whatever the size of the group.
    param([string]$GroupDn, [string]$MemberDn)
    $group = New-DirEntry $GroupDn
    try { [void]$group.Invoke('Remove', @($script:LdapPrefix + ($MemberDn -replace '/', '\/'))) }
    finally { $group.Dispose() }
}

function Get-SelectedMembers {
    # The members whose rows have a selected cell, each once.
    $seen = @{}
    foreach ($cell in $ui.DgMembers.SelectedCells) {
        $m = $cell.Item
        if ($m -and $m.Dn -and -not $seen.ContainsKey($m.Dn)) { $seen[$m.Dn] = $true; $m }
    }
}

function Remove-SelectedMembers {
    param($Members)
    $members = @($Members)
    if (-not $script:CurrentGroup -or $members.Count -eq 0) { return }
    if ($ui.ChkNested.IsChecked) {
        Set-Status "Untick 'Include nested members' first: only direct members can be removed." 'error'
        return
    }
    $names = ($members | Select-Object -First 8 | ForEach-Object { $_.Name }) -join ', '
    if ($members.Count -gt 8) { $names += ", and $($members.Count - 8) more" }
    if (-not (Confirm-Action -Text "Remove $($members.Count) member(s) from '$($script:CurrentGroup.Name)'?`n`n$names" -Title 'Confirm' -Icon 'Warning')) { return }
    $removed = 0; $failed = @()
    foreach ($m in $members) {
        try { Remove-GroupMember -GroupDn $script:CurrentGroup.Dn -MemberDn $m.Dn; $removed++ }
        catch { $failed += "$($m.Name): $($_.Exception.Message)" }
    }
    Load-Group $script:CurrentGroup
    if ($failed.Count) { Set-Status "$removed removed from $($script:CurrentGroup.Name); $($failed.Count) could not be removed - $($failed[0])" 'error' }
    else { Set-Status "$removed removed from $($script:CurrentGroup.Name)." 'ok' }
}

$ui.DgMembers.Add_SelectedCellsChanged({ $ui.BtnRemoveMembers.IsEnabled = (@(Get-SelectedMembers).Count -gt 0) })
$ui.BtnRemoveMembers.Add_Click({ Remove-SelectedMembers (Get-SelectedMembers) })

# Groups tab of User Lookup and of Computer Lookup: the same list, the same
# Remove button and the same "Add to groups" row, told apart by $Kind.
function Get-GroupsPage {
    param([string]$Kind = 'User')
    if ($Kind -eq 'Computer') {
        return @{ Kind = 'Computer'; Dn = $script:CompDn; Label = $script:CompName
                  Search = $ui.TxtCompGroupSearch; Results = $ui.LbCompGroupResults; Join = $ui.BtnCompJoinGroups }
    }
    @{ Kind = 'User'; Dn = $script:CurrentDn; Label = $script:CurrentSam
       Search = $ui.TxtUserGroupSearch; Results = $ui.LbUserGroupResults; Join = $ui.BtnUserJoinGroups }
}

function Update-GroupsPage {
    # Shows the account again as the directory now has it.
    param([string]$Kind)
    if ($Kind -eq 'Computer') { Load-Computer $script:CompDn } else { Load-User $script:CurrentSam }
}

function Remove-MemberFromGroups {
    # Takes the account out of the groups selected in its list.
    param($Groups, [string]$Kind = 'User')
    $page = Get-GroupsPage $Kind
    $picked = @($Groups)
    if (-not $page.Dn -or $picked.Count -eq 0) { return }
    $name = $page.Label
    $groups = @($picked | Where-Object { -not $_.Primary })
    if ($groups.Count -eq 0) {
        Set-Status "That is $name's primary group, which cannot be removed here. Give the account another primary group first, in AD Users and Computers." 'error'
        return
    }
    $names = ($groups | Select-Object -First 8 | ForEach-Object { $_.Name }) -join ', '
    if ($groups.Count -gt 8) { $names += ", and $($groups.Count - 8) more" }
    if (-not (Confirm-Action -Text "Remove $name from $($groups.Count) group(s)?`n`n$names" -Title 'Confirm' -Icon 'Warning')) { return }
    $removed = 0; $failed = @()
    foreach ($g in $groups) {
        try { Remove-GroupMember -GroupDn $g.Dn -MemberDn $page.Dn; $removed++ }
        catch { $failed += "$($g.Name): $($_.Exception.Message)" }
    }
    Update-GroupsPage $Kind
    if ($failed.Count) { Set-Status "$name removed from $removed group(s); $($failed.Count) failed - $($failed[0])" 'error' }
    else { Set-Status "$name removed from $removed group(s)." 'ok' }
}

function Invoke-MemberGroupSearch {
    # Finds groups to add the account to; they are listed under the search box.
    param([string]$Kind = 'User')
    $page = Get-GroupsPage $Kind
    $q = $page.Search.Text.Trim()
    if (-not $q) { return }
    try {
        Set-Status "Searching groups for '$q'..."
        $results = @(Find-Groups $q)
        $page.Results.ItemsSource = $results
        $page.Results.Visibility = if ($results.Count) { 'Visible' } else { 'Collapsed' }
        $page.Join.IsEnabled = $false
        if ($results.Count) { Set-Status "$($results.Count) group(s) found. Select the ones to add $($page.Label) to, then press Add." 'ok' }
        else { Set-Status "No group matches '$q'." 'ok' }
    }
    catch { Set-Status "Group search failed: $($_.Exception.Message)" 'error' }
}

function Add-MemberToGroups {
    # Puts the account into the groups selected among the search results.
    param($Groups, [string]$Kind = 'User')
    $page = Get-GroupsPage $Kind
    $groups = @($Groups)
    if (-not $page.Dn -or $groups.Count -eq 0) { return }
    $name = $page.Label
    $names = ($groups | Select-Object -First 8 | ForEach-Object { $_.Name }) -join ', '
    if ($groups.Count -gt 8) { $names += ", and $($groups.Count - 8) more" }
    if (-not (Confirm-Action -Text "Add $name to $($groups.Count) group(s)?`n`n$names" -Title 'Confirm' -Icon 'Question')) { return }
    $added = 0; $failed = @()
    foreach ($g in $groups) {
        try { Add-GroupMember -GroupDn $g.Dn -MemberDn $page.Dn; $added++ }
        catch { $failed += "$($g.Name): $($_.Exception.Message)" }
    }
    Update-GroupsPage $Kind
    if ($failed.Count) { Set-Status "$name added to $added group(s); $($failed.Count) failed (it may already be a member) - $($failed[0])" 'error' }
    else { Set-Status "$name added to $added group(s)." 'ok' }
}

$ui.LbGroups.Add_SelectionChanged({ $ui.BtnLeaveGroups.IsEnabled = ($ui.LbGroups.SelectedItems.Count -gt 0) })
$ui.BtnLeaveGroups.Add_Click({ Remove-MemberFromGroups @($ui.LbGroups.SelectedItems) 'User' })
$ui.BtnUserGroupSearch.Add_Click({ Invoke-MemberGroupSearch 'User' })
$ui.TxtUserGroupSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-MemberGroupSearch 'User' } })
$ui.LbUserGroupResults.Add_SelectionChanged({ $ui.BtnUserJoinGroups.IsEnabled = ($ui.LbUserGroupResults.SelectedItems.Count -gt 0) })
$ui.BtnUserJoinGroups.Add_Click({ Add-MemberToGroups @($ui.LbUserGroupResults.SelectedItems) 'User' })

$ui.LbCompGroups.Add_SelectionChanged({ $ui.BtnCompLeaveGroups.IsEnabled = ($ui.LbCompGroups.SelectedItems.Count -gt 0) })
$ui.BtnCompLeaveGroups.Add_Click({ Remove-MemberFromGroups @($ui.LbCompGroups.SelectedItems) 'Computer' })
$ui.BtnCompGroupSearch.Add_Click({ Invoke-MemberGroupSearch 'Computer' })
$ui.TxtCompGroupSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-MemberGroupSearch 'Computer' } })
$ui.LbCompGroupResults.Add_SelectionChanged({ $ui.BtnCompJoinGroups.IsEnabled = ($ui.LbCompGroupResults.SelectedItems.Count -gt 0) })
$ui.BtnCompJoinGroups.Add_Click({ Add-MemberToGroups @($ui.LbCompGroupResults.SelectedItems) 'Computer' })

$ui.BtnExportGroup.Add_Click({
    if ($script:CurrentGroup) { Export-MembersCsv $script:CurrentMembers "$($script:CurrentGroup.Sam)-members.csv" }
})

# combined, deduplicated export across all groups in the combine list
$ui.BtnExportCombined.Add_Click({
    $groups = @($script:CombineList)
    if ($groups.Count -eq 0) { return }
    try {
        $nested = [bool]$ui.ChkNested.IsChecked
        $seen = @{}
        $combined = foreach ($g in $groups) {
            Set-Status "Collecting members of $($g.Name)..."
            foreach ($m in (Get-GroupMembers -GroupDn $g.Dn -Nested $nested)) {
                if (-not $seen.ContainsKey($m.Dn)) { $seen[$m.Dn] = $true; $m }
            }
        }
        $combined = @($combined | Sort-Object Name)
        Export-MembersCsv $combined 'combined-group-members.csv'
    }
    catch { Set-Status "Combined export failed: $($_.Exception.Message)" 'error' }
})

# add members (multi-select)
function Invoke-AddSearch {
    $q = $ui.TxtAddSearch.Text.Trim()
    if (-not $q) { return }
    try {
        Set-Status "Searching people and computers for '$q'..."
        $e = ConvertTo-LdapSafe $q
        $s = New-Searcher -Filter "(&(|(&(objectCategory=person)(objectClass=user))(objectCategory=computer))(|(anr=$e)(mail=$e*)(sAMAccountName=$e*)))" `
             -Props @('displayname','name','samaccountname','distinguishedname')
        $results = @($s.FindAll() | ForEach-Object {
            $nm = Get-Prop $_ 'displayname'; if (-not $nm) { $nm = Get-Prop $_ 'name' }
            [pscustomobject]@{ Name = [string]$nm; Sam = [string](Get-Prop $_ 'samaccountname'); Dn = [string](Get-Prop $_ 'distinguishedname') }
        } | Sort-Object Name)
        $ui.LbAddResults.ItemsSource = $results
        Set-Status "$($results.Count) result(s). Ctrl/Shift-click to select multiple, then Add." 'ok'
    }
    catch { Set-Status "Search failed: $($_.Exception.Message)" 'error' }
}

$ui.BtnAddSearch.Add_Click({ Invoke-AddSearch })
$ui.TxtAddSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-AddSearch } })

# pending list: build up who to add while continuing to search
$script:PendingAdds = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$ui.LbPending.ItemsSource = $script:PendingAdds

function Update-PendingUi {
    $n = $script:PendingAdds.Count
    $ui.TxtPendingCount.Text = "Pending to add ($n)"
    $ui.BtnAddMembers.Content = "Add Pending to Group ($n)"
    $ui.BtnAddMembers.IsEnabled = ($n -gt 0)
}

function Add-ToPending { param($People)
    foreach ($p in @($People)) {
        if ($p -and -not ($script:PendingAdds | Where-Object { $_.Dn -eq $p.Dn })) { $script:PendingAdds.Add($p) }
    }
    Update-PendingUi
}

$ui.BtnAddToPending.Add_Click({ Add-ToPending $ui.LbAddResults.SelectedItems })
$ui.LbAddResults.Add_MouseDoubleClick({ Add-ToPending $ui.LbAddResults.SelectedItem })

$ui.BtnRemovePending.Add_Click({
    foreach ($p in @($ui.LbPending.SelectedItems)) { [void]$script:PendingAdds.Remove($p) }
    Update-PendingUi
})
$ui.LbPending.Add_MouseDoubleClick({
    $p = $ui.LbPending.SelectedItem
    if ($p) { [void]$script:PendingAdds.Remove($p); Update-PendingUi }
})

$ui.BtnAddMembers.Add_Click({
    if (-not $script:CurrentGroup) { Set-Status 'Select a group first.' 'error'; return }
    $people = @($script:PendingAdds)
    if ($people.Count -eq 0) { return }
    if (-not (Confirm-Action -Text ("Add $($people.Count) member(s) to '$($script:CurrentGroup.Name)'?") -Title 'Confirm' -Icon 'Question')) { return }
    $added = 0; $skipped = 0
    foreach ($p in $people) {
        try {
            Add-GroupMember -GroupDn $script:CurrentGroup.Dn -MemberDn $p.Dn
            $added++
            [void]$script:PendingAdds.Remove($p)   # only successful adds leave the pending list
        }
        catch { $skipped++ }   # most commonly: already a member
    }
    Update-PendingUi
    $msg = "$added added to $($script:CurrentGroup.Name)"
    if ($skipped) { $msg += ", $skipped skipped (likely already members - removed from pending)" }
    if ($skipped) { $script:PendingAdds.Clear(); Update-PendingUi }
    Set-Status "$msg." $(if ($added -or $skipped) { 'ok' } else { 'error' })
    Load-Group $script:CurrentGroup
})

# ---------------------------------------------------------- computer lookup --
# The same shape as User Lookup: find a computer account, see what the
# directory holds about it, edit its attributes, and manage its groups.

function Get-ShortOs {
    # "Windows Server 2022 Standard" -> "Server 2022"; "Windows 11 Enterprise" -> "Windows 11"
    param([string]$Os)
    if ($Os -match 'Windows Server (\d{4}( R2)?)') { return "Server $($Matches[1])" }
    if ($Os -match 'Windows (\d+(\.\d+)?|XP|Vista)') { return "Windows $($Matches[1])" }
    $Os
}

function Invoke-ComputerSearch {
    $q = $ui.TxtCompSearch.Text.Trim().TrimEnd('$')
    if (-not $q) { return }
    try {
        Set-Status "Searching computers for '$q'..."
        $e = ConvertTo-LdapSafe $q
        # anywhere in the name, the start of the DNS name, or anywhere in the description
        $s = New-Searcher -Filter "(&(objectCategory=computer)(|(cn=*$e*)(dNSHostName=$e*)(description=*$e*)))" `
             -Props @('name','operatingsystem','distinguishedname')
        $s.SizeLimit = 200
        $results = @($s.FindAll() | ForEach-Object {
            [pscustomobject]@{
                Name = [string](Get-Prop $_ 'name')
                Os   = Get-ShortOs ([string](Get-Prop $_ 'operatingsystem'))
                Dn   = [string](Get-Prop $_ 'distinguishedname')
            }
        } | Sort-Object Name)
        $ui.LbCompResults.ItemsSource = $results
        $ui.TxtCompResultCount.Text = "Results ($($results.Count))"
        if ($results.Count -eq 1) { $ui.LbCompResults.SelectedIndex = 0 }
        Set-Status "$($results.Count) computer(s) found." 'ok'
    }
    catch { Set-Status "Computer search failed: $($_.Exception.Message)" 'error' }
}

function Load-Computer {
    param([string]$Dn)
    $label = Get-DnName $Dn
    try {
        Set-Status "Loading $label..."
        $r = (New-Searcher -Filter '(objectClass=computer)' -Base $Dn -Scope Base).FindOne()
        if (-not $r) { Set-Status "Computer $label not found." 'error'; return }

        $name = [string](Get-Prop $r 'name'); if (-not $name) { $name = $label }
        $uac  = [int](Get-Prop $r 'useraccountcontrol')
        $script:CompDn      = $Dn
        $script:CompName    = $name
        $script:CompDns     = [string](Get-Prop $r 'dnshostname')
        $script:CompEnabled = -not ($uac -band 2)

        $ui.TxtCompName.Text = $name
        $ui.TxtCompDns.Text = (@($script:CompDns, [string](Get-Prop $r 'samaccountname')) | Where-Object { $_ }) -join '   |   '

        # enabled / disabled
        if ($script:CompEnabled) { Set-Chip $ui.ChipCompEnabled $ui.ChipCompEnabledText 'Enabled' 'success'; $ui.BtnCompToggleEnabled.Content = 'Disable' }
        else                     { Set-Chip $ui.ChipCompEnabled $ui.ChipCompEnabledText 'Disabled' 'danger'; $ui.BtnCompToggleEnabled.Content = 'Enable' }

        # when it last logged on to the domain. The directory only refreshes this
        # every 9 to 14 days, so it tells a machine in use from a stale one, no more.
        $seen = Get-Prop $r 'lastlogontimestamp'
        if ($null -eq $seen -or [long]$seen -le 0) { Set-Chip $ui.ChipCompSeen $ui.ChipCompSeenText 'Never logged on' 'neutral' }
        else {
            $days = [int][math]::Floor(((Get-Date) - [datetime]::FromFileTime([long]$seen)).TotalDays)
            if     ($days -le 14) { Set-Chip $ui.ChipCompSeen $ui.ChipCompSeenText 'Active in the last two weeks' 'success' }
            elseif ($days -le 90) { Set-Chip $ui.ChipCompSeen $ui.ChipCompSeenText "Last logon about $days days ago" 'warning' }
            else                  { Set-Chip $ui.ChipCompSeen $ui.ChipCompSeenText "No logon for $days days" 'danger' }
        }
        $ui.ChipCompSeen.ToolTip = 'From lastLogonTimestamp, which the directory refreshes only every 9 to 14 days.'

        # operating system
        $os = (@([string](Get-Prop $r 'operatingsystem'), [string](Get-Prop $r 'operatingsystemversion')) | Where-Object { $_ }) -join '  '
        if (-not $os) { $os = 'Operating system not recorded' }
        Set-Chip $ui.ChipCompOs $ui.ChipCompOsText $os 'neutral'

        # meta lines
        $lastLogon = Format-LdapValue 'lastlogontimestamp' $seen
        if (-not $lastLogon) { $lastLogon = 'never' }
        $pwdSet = Format-LdapValue 'pwdlastset' (Get-Prop $r 'pwdlastset')
        $created = Get-Prop $r 'whencreated'
        if ($created -is [datetime]) { $created = $created.ToLocalTime().ToString('MMM d, yyyy') }
        $ui.TxtCompMeta.Text = Join-Facts "Last logon: $lastLogon", "Machine password set: $pwdSet", "Created: $created"
        $about = @()
        $desc = [string](Get-Prop $r 'description'); if ($desc) { $about += "Description: $desc" }
        $where = [string](Get-Prop $r 'location');   if ($where) { $about += "Location: $where" }
        $owner = [string](Get-Prop $r 'managedby');  if ($owner) { $about += "Managed by: $(Get-DnName $owner)" }
        $ui.TxtCompDesc.Text = Join-Facts $about
        $ui.TxtCompDesc.Visibility = if ($about.Count) { 'Visible' } else { 'Collapsed' }
        $ui.TxtCompDn.Text = "DN: $Dn"

        # attributes table
        $rows = Get-AttrRows $r $Dn
        $script:CompAttrList = $rows.List
        $script:CompAttrWritable = $rows.Writable
        $ui.TxtCompAttrFilter.Text = ''
        Update-AttrGrid 'Computer'

        # groups
        $groups = @(Get-MemberOfList $r)
        $ui.LbCompGroups.ItemsSource = $groups
        $ui.TxtCompGroupCount.Text = "$($groups.Count) group(s)"
        $ui.BtnCompLeaveGroups.IsEnabled = $false
        $ui.CompDetail.Visibility = 'Visible'
        Set-Status "Loaded $name." 'ok'
    }
    catch { Set-Status "Failed to load computer: $($_.Exception.Message)" 'error' }
}

$ui.BtnCompSearch.Add_Click({ Invoke-ComputerSearch })
$ui.TxtCompSearch.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-ComputerSearch } })
$ui.LbCompResults.Add_SelectionChanged({
    $sel = $ui.LbCompResults.SelectedItem
    if ($sel) { Load-Computer $sel.Dn }
})
$ui.BtnCompRefresh.Add_Click({ if ($script:CompDn) { Load-Computer $script:CompDn } })

$ui.BtnCompToggleEnabled.Add_Click({
    if (-not $script:CompDn) { return }
    $name = $script:CompName
    try {
        $entry = New-DirEntry $script:CompDn
        $uac = [int]$entry.Properties['userAccountControl'].Value
        if ($script:CompEnabled) {
            if (-not (Confirm-Action -Text "Disable computer account '$name'?`n`nThe computer will no longer be able to log on to the domain." -Title 'Confirm' -Icon 'Warning')) { return }
            $entry.Properties['userAccountControl'].Value = $uac -bor 2
            $entry.CommitChanges()
            Load-Computer $script:CompDn
            Set-Status "$name disabled." 'ok'
        }
        else {
            $entry.Properties['userAccountControl'].Value = $uac -band (-bnot 2)
            $entry.CommitChanges()
            Load-Computer $script:CompDn
            Set-Status "$name enabled." 'ok'
        }
    }
    catch { Set-Status "Failed: $($_.Exception.Message)" 'error' }
})

# straight to the Port Test page, with this computer filled in
$ui.BtnCompPorts.Add_Click({
    if (-not $script:CompDn) { return }
    $target = $script:CompDns; if (-not $target) { $target = $script:CompName }
    $ui.TxtPortHosts.Text = $target
    $ui.TxtPortPorts.Text = $script:PortPresets.Computer
    $ui.DgPorts.ItemsSource = $null
    $ui.NavPorts.IsChecked = $true
    Set-Status "Port Test is filled in for $target. Press Test."
})


# ---------------------------------------------------------------- port test --
# "Can this machine reach that port?" for one or more hosts, like
# Test-NetConnection, but several at once.

$script:PortPresets = @{
    Ad     = '53, 88, 135, 389, 445, 464, 636, 3268, 3269'
    Web    = '80, 443'
    Remote = '22, 3389, 5985, 5986'
    Computer = '135, 445, 3389, 5985'      # what "Test Ports" on a computer fills in
}
$script:PortTimeoutMs = 3000
$script:PortCheckLimit = 256      # hosts x ports; this is a spot check, not a scanner

function ConvertTo-HostList {
    param([string]$Text)
    @($Text -split '[\s,;]+' | Where-Object { $_ } | Select-Object -Unique)
}

function ConvertTo-PortList {
    # "389, 636 3268-3269" -> 389, 636, 3268, 3269. Throws on anything else.
    param([string]$Text)
    $ports = New-Object System.Collections.Generic.List[int]
    foreach ($part in ($Text -split '[\s,;]+' | Where-Object { $_ })) {
        if ($part -match '^(\d{1,5})$') { $from = [int]$Matches[1]; $to = $from }
        elseif ($part -match '^(\d{1,5})-(\d{1,5})$') { $from = [int]$Matches[1]; $to = [int]$Matches[2] }
        else { throw "'$part' is not a port. Use numbers such as 389, or a range such as 3268-3269." }
        if ($from -lt 1 -or $to -gt 65535 -or $from -gt $to) { throw "'$part' is not a valid port or range (ports run from 1 to 65535)." }
        if ($to - $from -ge $script:PortCheckLimit) { throw "'$part' is too wide a range for a spot check." }
        for ($p = $from; $p -le $to; $p++) { if (-not $ports.Contains($p)) { $ports.Add($p) } }
    }
    $ports.ToArray()
}

function Resolve-PortHost {
    # The address to connect to: the first IPv4 one if there is any, else the first.
    param([string]$Name)
    $all = @([System.Net.Dns]::GetHostAddresses($Name))
    $v4 = @($all | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
    if ($v4.Count) { return $v4[0] }
    $all[0]
}

function Test-TcpPorts {
    # Tries every address/port at the same moment and waits once, so the whole
    # test takes about one timeout however many checks there are.
    # $Checks: objects with Address ([ipaddress]) and Port. Returns a result text per check, in order.
    param($Checks, [int]$TimeoutMs = $script:PortTimeoutMs)
    $pending = @(foreach ($c in $Checks) {
        $client = New-Object System.Net.Sockets.TcpClient ($c.Address.AddressFamily)
        @{ Client = $client; Task = $client.ConnectAsync($c.Address, [int]$c.Port) }
    })
    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($pending | ForEach-Object { $_.Task }), $TimeoutMs) } catch { }
    foreach ($p in $pending) {
        if ($p.Task.IsCompleted -and -not $p.Task.IsFaulted -and $p.Client.Connected) { 'open' }
        elseif ($p.Task.IsFaulted) { 'closed (it answered and refused)' }
        else { 'no answer (a firewall, or nothing there)' }
        try { $p.Client.Close() } catch { }
    }
}

function Invoke-PortTest {
    try {
        $hosts = ConvertTo-HostList $ui.TxtPortHosts.Text
        if ($hosts.Count -eq 0) { Set-Status 'Enter at least one host name or IP address.' 'error'; return }
        $ports = @(ConvertTo-PortList $ui.TxtPortPorts.Text)
        if ($ports.Count -eq 0) { Set-Status 'Enter at least one port.' 'error'; return }
        if ($hosts.Count * $ports.Count -gt $script:PortCheckLimit) {
            Set-Status "That is $($hosts.Count * $ports.Count) checks; the limit is $($script:PortCheckLimit). Use fewer hosts or ports." 'error'
            return
        }
        Set-Status "Testing $($ports.Count) port(s) on $($hosts.Count) host(s)..."
        $rows = New-Object System.Collections.ArrayList
        $checks = New-Object System.Collections.ArrayList
        foreach ($h in $hosts) {
            $address = $null
            try { $address = Resolve-PortHost $h } catch { }
            foreach ($p in $ports) {
                $row = [pscustomobject]@{ Host = $h; Address = "$address"; Port = $p; Result = 'name not found' }
                [void]$rows.Add($row)
                if ($address) { [void]$checks.Add(@{ Address = $address; Port = $p; Row = $row }) }
            }
        }
        if ($checks.Count) {
            $results = @(Test-TcpPorts $checks)
            for ($i = 0; $i -lt $checks.Count; $i++) { $checks[$i].Row.Result = $results[$i] }
        }
        $ui.DgPorts.ItemsSource = $rows.ToArray()
        $open = @($rows | Where-Object { $_.Result -eq 'open' }).Count
        Set-Status "$open of $($rows.Count) open." 'ok'
    }
    catch { Set-Status "Port test failed: $($_.Exception.Message)" 'error' }
}

$ui.BtnPortTest.Add_Click({ Invoke-PortTest })
$ui.TxtPortHosts.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-PortTest } })
$ui.TxtPortPorts.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { Invoke-PortTest } })
$ui.BtnPortsAd.Add_Click({ $ui.TxtPortPorts.Text = $script:PortPresets.Ad })
$ui.BtnPortsWeb.Add_Click({ $ui.TxtPortPorts.Text = $script:PortPresets.Web })
$ui.BtnPortsRemote.Add_Click({ $ui.TxtPortPorts.Text = $script:PortPresets.Remote })

# --------------------------------------------------------- network adapters --
# What this computer's adapters are set to, and a way to change them with
# administrator rights from here.
#
# Windows' own Network Connections window cannot do that job for a separate
# administrator account: it opens only for the account that is signed in to the
# desktop, and refuses anyone else ("You do not have permission to open the
# Network Connections folder"). So the changes are made with netsh instead,
# which only needs administrator rights.

function Get-NetAdapterRows {
    # The adapters as Windows reports them, then the ones that are switched off.
    $rows = foreach ($n in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if (@('Loopback', 'Tunnel') -contains "$($n.NetworkInterfaceType)") { continue }
        $v4 = @(); $gateways = @(); $dns = @(); $source = ''
        try {
            $ip = $n.GetIPProperties()
            $v4 = @($ip.UnicastAddresses | Where-Object { "$($_.Address.AddressFamily)" -eq 'InterNetwork' } | ForEach-Object {
                $text = "$($_.Address)"
                try { if ($_.PrefixLength -gt 0) { $text += "/$($_.PrefixLength)" } } catch { }
                $text
            })
            $gateways = @($ip.GatewayAddresses | ForEach-Object { "$($_.Address)" } | Where-Object { $_ -notmatch ':' -and $_ -ne '0.0.0.0' })
            $dns = @($ip.DnsAddresses | ForEach-Object { "$_" } | Where-Object { $_ -notmatch ':' })
            try { if ($ip.GetIPv4Properties().IsDhcpEnabled) { $source = 'DHCP' } else { $source = 'manual' } } catch { }
        } catch { }
        $mac = ''
        try { $mac = (@($n.GetPhysicalAddress().GetAddressBytes() | ForEach-Object { $_.ToString('X2') }) -join '-') } catch { }
        $status = "$($n.OperationalStatus)".ToLowerInvariant()
        if ($status -eq 'down') { $status = 'not connected' }
        # whether the DNS servers were typed in by hand: Windows keeps those under the adapter's own key
        $dnsManual = $null
        try {
            $key = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($n.Id)"
            if (Test-Path -LiteralPath $key) { $dnsManual = [bool](Get-ItemProperty -LiteralPath $key -ErrorAction Stop).NameServer }
        } catch { }
        [pscustomobject]@{
            Name = [string]$n.Name; Status = $status; Address = ($v4 -join ', '); Gateway = ($gateways -join ', ')
            Dns = ($dns -join ', '); Source = $source; Mac = $mac; Device = [string]$n.Description; DnsManual = $dnsManual
        }
    }
    $rows = @($rows)
    foreach ($d in @(Get-DisabledAdapters)) {
        if ($rows | Where-Object { $_.Name -eq $d.Name }) { continue }
        $rows += [pscustomobject]@{
            Name = $d.Name; Status = 'disabled'; Address = ''; Gateway = ''; Dns = ''; Source = ''
            Mac = $d.Mac; Device = $d.Device; DnsManual = $null
        }
    }
    @($rows | Sort-Object @{ Expression = { $_.Status -ne 'up' } }, Name)
}

function Test-Ipv4 {
    param([string]$Text)
    if ($Text -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $false }
    foreach ($i in 1..4) { if ([int]$Matches[$i] -gt 255) { return $false } }
    $true
}

function ConvertTo-SubnetMask {
    # "24", "/24" or "255.255.255.0" -> "255.255.255.0". Throws on anything else.
    param([string]$Text)
    $t = $Text.Trim().TrimStart('/')
    if ($t -match '^\d{1,2}$' -and [int]$t -ge 1 -and [int]$t -le 32) {
        $bits = ('1' * [int]$t).PadRight(32, '0')
        return ((0..3 | ForEach-Object { [Convert]::ToInt32($bits.Substring($_ * 8, 8), 2) }) -join '.')
    }
    if (Test-Ipv4 $t) {
        $bits = -join ($t.Split('.') | ForEach-Object { [Convert]::ToString([int]$_, 2).PadLeft(8, '0') })
        if ($bits -match '^1+0*$') { return $t }
    }
    throw "'$Text' is not a subnet mask. Use one such as 255.255.255.0, or a prefix length such as 24."
}

function Get-NetshCommands {
    # The netsh commands that turn an adapter's IPv4 settings into the wanted
    # ones; none for what is already so. Throws when what was typed is not valid.
    # $Adapter: a row from Get-NetAdapterRows.
    # $Want: @{ Dhcp; Ip; Mask; Gateway; DnsAuto; Dns1; Dns2 }
    param($Adapter, [hashtable]$Want)
    $name = [string]$Adapter.Name
    if ($name -notmatch '^[A-Za-z0-9 _.()#-]+$') { throw "The adapter name '$name' has characters this tool will not pass on to netsh. Rename the adapter, or change it in Windows' Network Connections." }
    $n = "name=`"$name`""
    $commands = @()

    if ($Want.Dhcp) {
        if ($Adapter.Source -ne 'DHCP') { $commands += "interface ipv4 set address $n source=dhcp" }
    }
    else {
        $ip = ([string]$Want.Ip).Trim()
        if (-not (Test-Ipv4 $ip)) { throw "'$ip' is not an IPv4 address. Use one such as 10.20.4.57." }
        $mask = ConvertTo-SubnetMask ([string]$Want.Mask)
        $gw = ([string]$Want.Gateway).Trim()
        if ($gw -and -not (Test-Ipv4 $gw)) { throw "'$gw' is not an IPv4 address. Leave the gateway empty for none." }
        $prefix = (-join ($mask.Split('.') | ForEach-Object { [Convert]::ToString([int]$_, 2) })).Replace('0', '').Length
        $same = ($Adapter.Source -eq 'manual' -and $Adapter.Address -eq "$ip/$prefix" -and [string]$Adapter.Gateway -eq $gw)
        if (-not $same) {
            $gateway = 'gateway=none'; if ($gw) { $gateway = "gateway=$gw" }
            $commands += "interface ipv4 set address $n source=static address=$ip mask=$mask $gateway"
        }
    }

    if ($Want.DnsAuto) {
        if (-not $Want.Dhcp) { throw 'A fixed address needs DNS servers typed in as well: untick "Get DNS servers automatically".' }
        if ($Adapter.DnsManual -ne $false) { $commands += "interface ipv4 set dnsservers $n source=dhcp" }
    }
    else {
        $servers = @(@([string]$Want.Dns1, [string]$Want.Dns2) | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($servers.Count -eq 0) { throw 'Enter at least one DNS server, or tick "Get DNS servers automatically".' }
        foreach ($d in $servers) { if (-not (Test-Ipv4 $d)) { throw "'$d' is not an IPv4 address for a DNS server." } }
        $same = ($Adapter.DnsManual -eq $true -and [string]$Adapter.Dns -eq ($servers -join ', '))
        if (-not $same) {
            $commands += "interface ipv4 set dnsservers $n source=static address=$($servers[0]) register=primary validate=no"
            if ($servers.Count -gt 1) { $commands += "interface ipv4 add dnsservers $n address=$($servers[1]) index=2 validate=no" }
        }
    }
    $commands
}

function Get-NetshComplaint {
    # What netsh printed, without the blank lines and the "Ok." it prints on
    # success. Empty when it had nothing to complain about.
    param([string]$Output)
    (@("$Output" -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'Ok.' }) -join ' ')
}

function Get-SelectedAdapter { $ui.DgNet.SelectedItem }

function Update-NetButtons {
    $a = Get-SelectedAdapter
    $ui.BtnNetEdit.IsEnabled = [bool]$a
    $ui.BtnNetToggle.IsEnabled = [bool]$a
    $ui.BtnNetToggle.Content = if ($a -and $a.Status -eq 'disabled') { 'Enable' } else { 'Disable' }
}

function Update-NetGrid {
    try {
        $rows = @(Get-LocalAdapters)
        $ui.DgNet.ItemsSource = $rows
        Update-NetButtons
        $ui.TxtNetNote.Text = if (Test-IsElevated) { 'This app has administrator rights: changes apply without a prompt.' }
                              else { 'Windows will ask for administrator approval when you apply a change.' }
        Set-Status "$($rows.Count) adapter(s) on this computer."
    }
    catch { Set-Status "Could not read the adapters: $($_.Exception.Message)" 'error' }
}

function Invoke-AdapterChange {
    # Runs the commands and reports how it went. $Done is the message for
    # success. Whether it worked is left in $script:NetChangeWorked.
    param([string[]]$Commands, [string]$Done)
    $script:NetChangeWorked = $false
    try {
        Set-Status 'Applying...'
        $said = Get-NetshComplaint (Invoke-Netsh $Commands)
        Update-NetGrid
        if ($said) { Set-Status "netsh reported: $said" 'error'; return }
        Set-Status $Done 'ok'
        $script:NetChangeWorked = $true
    }
    catch {
        $why = $_.Exception.GetBaseException()
        if ($why -is [System.ComponentModel.Win32Exception] -and $why.NativeErrorCode -eq 1223) {
            Set-Status 'Nothing was changed: the administrator prompt was cancelled.'
        }
        else { Set-Status "Could not apply the change: $($why.Message)" 'error' }
    }
}

function Show-NetEditor {
    param($Adapter)
    if (-not $Adapter) { return }
    if ($Adapter.Status -eq 'disabled') { Set-Status "$($Adapter.Name) is disabled. Enable it first." 'error'; return }
    $script:NetEdit = $Adapter
    $first = @("$($Adapter.Address)" -split ',\s*' | Where-Object { $_ })[0]
    $ip = ''; $mask = ''
    if ($first) {
        $ip = ($first -split '/')[0]
        if ($first -match '/(\d+)$') { try { $mask = ConvertTo-SubnetMask $Matches[1] } catch { } }
    }
    $dns = @("$($Adapter.Dns)" -split ',\s*' | Where-Object { $_ })
    $ui.TxtNetEditName.Text = "IP settings   of $($Adapter.Name)"
    $ui.ChkNetDhcp.IsChecked = ($Adapter.Source -ne 'manual')
    $ui.TxtNetIp.Text = $ip
    $ui.TxtNetMask.Text = $mask
    $ui.TxtNetGw.Text = @("$($Adapter.Gateway)" -split ',\s*')[0]
    $ui.ChkNetDnsAuto.IsChecked = ($Adapter.DnsManual -ne $true -and $Adapter.Source -ne 'manual')
    $ui.TxtNetDns1.Text = if ($dns.Count -gt 0) { $dns[0] } else { '' }
    $ui.TxtNetDns2.Text = if ($dns.Count -gt 1) { $dns[1] } else { '' }
    Update-NetEditorBoxes
    $ui.NetEditor.Visibility = 'Visible'
    Set-Status "Changing $($Adapter.Name). Apply writes it to this computer; esc cancels."
}

function Update-NetEditorBoxes {
    # Boxes that do not apply are greyed out. A fixed address cannot have automatic DNS.
    $dhcp = [bool]$ui.ChkNetDhcp.IsChecked
    if (-not $dhcp) { $ui.ChkNetDnsAuto.IsChecked = $false }
    $ui.ChkNetDnsAuto.IsEnabled = $dhcp
    foreach ($box in $ui.TxtNetIp, $ui.TxtNetMask, $ui.TxtNetGw) { $box.IsEnabled = -not $dhcp }
    $dnsAuto = [bool]$ui.ChkNetDnsAuto.IsChecked
    foreach ($box in $ui.TxtNetDns1, $ui.TxtNetDns2) { $box.IsEnabled = -not $dnsAuto }
}

function Close-NetEditor {
    $ui.NetEditor.Visibility = 'Collapsed'
    $script:NetEdit = $null
    Set-Status 'Ready.'
}

function Save-NetEdit {
    $a = $script:NetEdit
    if (-not $a) { return }
    try {
        $commands = @(Get-NetshCommands $a @{
            Dhcp = [bool]$ui.ChkNetDhcp.IsChecked; Ip = $ui.TxtNetIp.Text; Mask = $ui.TxtNetMask.Text; Gateway = $ui.TxtNetGw.Text
            DnsAuto = [bool]$ui.ChkNetDnsAuto.IsChecked; Dns1 = $ui.TxtNetDns1.Text; Dns2 = $ui.TxtNetDns2.Text
        })
    }
    catch { Set-Status $_.Exception.Message 'error'; return }
    if ($commands.Count -eq 0) { $ui.NetEditor.Visibility = 'Collapsed'; $script:NetEdit = $null; Set-Status 'Nothing was changed.'; return }
    $text = "Change the IPv4 settings of '$($a.Name)'?`n`n" + (($commands | ForEach-Object { "netsh $_" }) -join "`n")
    if ($a.Status -eq 'up') { $text += "`n`nThis adapter is connected. If it is the one this computer is using, the connection may drop for a moment." }
    if (-not (Confirm-Action -Text $text -Title 'Confirm' -Icon 'Warning')) { return }
    $name = $a.Name
    Invoke-AdapterChange $commands "IPv4 settings of $name changed."
    if ($script:NetChangeWorked) { $ui.NetEditor.Visibility = 'Collapsed'; $script:NetEdit = $null }
}

function Switch-Adapter {
    # Disables an adapter that is on, or enables one that is off.
    param($Adapter)
    if (-not $Adapter) { return }
    $name = [string]$Adapter.Name
    if ($name -notmatch '^[A-Za-z0-9 _.()#-]+$') { Set-Status "The adapter name '$name' has characters this tool will not pass on to netsh." 'error'; return }
    if ($Adapter.Status -eq 'disabled') {
        Invoke-AdapterChange @("interface set interface name=`"$name`" admin=enabled") "$name enabled."
        return
    }
    $text = "Disable '$name'?"
    if ($Adapter.Status -eq 'up') { $text += "`n`nIt is connected. If it is the one this computer is using, the network connection will be lost until it is enabled again." }
    if (-not (Confirm-Action -Text $text -Title 'Confirm' -Icon 'Warning')) { return }
    Invoke-AdapterChange @("interface set interface name=`"$name`" admin=disabled") "$name disabled."
}

function Open-NetworkConnections {
    # ncpa.cpl is the classic Network Connections window. Windows opens it only
    # for the account signed in to the desktop, so it is started the ordinary
    # way, and not at all when this app is running as somebody else.
    $me = Get-AppUser
    $desktop = Get-DesktopUser
    if ($desktop -and $desktop -ne $me) {
        Set-Status "Windows opens Network Connections only for the account signed in to this PC ($desktop), and this app is running as $me. Use Change IP Settings and Disable here instead." 'error'
        return
    }
    try {
        Start-Program -File (Join-Path $env:SystemRoot 'System32\control.exe') -Arguments 'ncpa.cpl'
        Set-Status 'Network Connections opened. Windows asks for administrator approval there when you change an adapter.'
    }
    catch { Set-Status "Could not open Network Connections: $($_.Exception.GetBaseException().Message)" 'error' }
}

$ui.DgNet.Add_SelectionChanged({ Update-NetButtons })
$ui.DgNet.Add_MouseDoubleClick({ Show-NetEditor (Get-SelectedAdapter) })
$ui.BtnNetEdit.Add_Click({ Show-NetEditor (Get-SelectedAdapter) })
$ui.BtnNetToggle.Add_Click({ Switch-Adapter (Get-SelectedAdapter) })
$ui.BtnNetOpen.Add_Click({ Open-NetworkConnections })
$ui.BtnNetRefresh.Add_Click({ Update-NetGrid })
$ui.ChkNetDhcp.Add_Click({ Update-NetEditorBoxes })
$ui.ChkNetDnsAuto.Add_Click({ Update-NetEditorBoxes })
$ui.BtnNetApply.Add_Click({ Save-NetEdit })
$ui.BtnNetCancel.Add_Click({ Close-NetEditor })
$ui.NetEditor.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { Close-NetEditor } })

# ------------------------------------------------------------ browse the OUs --
# The directory's containers as a tree, the way AD Users and Computers shows
# them. Selecting one lists what is directly inside it: its sub-containers
# first, then its users, computers, groups and contacts. A sub-container can
# be opened from that list as well, so the directory can be walked from either
# side. A container's contents are read when it is first opened, not before.

$script:OuRows = @()
$script:OuNode = $null                # the container whose contents are showing
$script:OuLoading = 'loading...'      # stands in for a container's contents until it is opened
$script:OuAbout = @{}                 # distinguished name -> description, for the containers seen so far
$script:Pins = @()                    # this domain's pinned containers, as the list shows them
$script:PinsAll = @()                 # every domain's, as the file holds them

function New-OuNode {
    param([string]$Name, [string]$Dn)
    $node = New-Object System.Windows.Controls.TreeViewItem
    $node.Header = $Name
    $node.Tag = $Dn
    $node.ToolTip = $Dn
    [void]$node.Items.Add($script:OuLoading)      # so it can be opened: there may be something inside
    $node
}

function Get-OuChildren {
    # The containers directly inside one. Ones the directory marks as "advanced
    # view only" are left out, as AD Users and Computers does by default.
    param([string]$Dn)
    $s = New-Searcher -Filter '(&(|(objectClass=organizationalUnit)(objectClass=container)(objectClass=builtinDomain))(!(showInAdvancedViewOnly=TRUE)))' `
         -Props @('name', 'distinguishedname', 'description') -Base $Dn -Scope OneLevel
    $s.SizeLimit = 0
    $s.PageSize = 500
    @($s.FindAll() | ForEach-Object {
        [pscustomobject]@{ Name = [string](Get-Prop $_ 'name'); Dn = [string](Get-Prop $_ 'distinguishedname'); Description = [string](Get-Prop $_ 'description') }
    } | Sort-Object Name)
}

function Expand-OuNode {
    # Fills in a container's children the first time it is opened.
    param($Node)
    if (-not ($Node -is [System.Windows.Controls.TreeViewItem])) { return }
    if ($Node.Items.Count -ne 1 -or -not ($Node.Items[0] -is [string])) { return }      # already read
    try {
        $children = @(Get-OuChildren ([string]$Node.Tag))
        $Node.Items.Clear()
        foreach ($c in $children) {
            $script:OuAbout[$c.Dn] = $c.Description
            [void]$Node.Items.Add((New-OuNode $c.Name $c.Dn))
        }
    }
    catch { Set-Status "Could not read what is inside $($Node.Header): $($_.Exception.Message)" 'error' }
}

function Initialize-OuTree {
    $ui.TvOus.Items.Clear()
    $root = New-OuNode $script:DnsRoot $script:DefaultNC
    [void]$ui.TvOus.Items.Add($root)
    Expand-OuNode $root
    $root.IsExpanded = $true
    $script:OuRows = @()
    $script:OuNode = $null
    $ui.TxtOuName.Text = 'Select a container on the left.'
    $ui.TxtOuDn.Text = ''
    $ui.TxtOuFilter.Text = ''
    Update-OuGrid
    $ui.TxtOuCount.Text = ''
    $ui.BtnOuUp.IsEnabled = $false
    Read-Pins
    Update-PinList
    Set-Status "$($root.Items.Count) container(s) under $($script:DnsRoot)." 'ok'
}

function Get-OuObjects {
    # The users, computers, groups and contacts directly inside a container.
    param([string]$Dn)
    $s = New-Searcher -Filter '(&(|(objectCategory=person)(objectCategory=computer)(objectCategory=group))(!(showInAdvancedViewOnly=TRUE)))' `
         -Props @('name', 'samaccountname', 'description', 'objectclass', 'useraccountcontrol', 'distinguishedname') -Base $Dn -Scope OneLevel
    $s.SizeLimit = 0
    $s.PageSize = 500
    @($s.FindAll() | ForEach-Object {
        $classes = @($_.Properties['objectclass'] | ForEach-Object { "$_" })
        $kind = if ($classes -contains 'computer') { 'computer' } elseif ($classes -contains 'group') { 'group' } elseif ($classes -contains 'contact') { 'contact' } else { 'user' }
        $type = $kind
        $uac = Get-Prop $_ 'useraccountcontrol'
        if ($null -ne $uac -and ([int]$uac -band 2)) { $type = "$kind, disabled" }
        [pscustomobject]@{
            Name = [string](Get-Prop $_ 'name'); Type = $type; Kind = $kind
            Account = [string](Get-Prop $_ 'samaccountname'); Description = [string](Get-Prop $_ 'description')
            Dn = [string](Get-Prop $_ 'distinguishedname'); Node = $null
        }
    } | Sort-Object Name)
}

function Update-OuGrid {
    # Applies the filter box to the list.
    $f = $ui.TxtOuFilter.Text
    $shown = @($script:OuRows | Where-Object { -not $f -or $_.Name -like "*$f*" -or $_.Account -like "*$f*" -or $_.Description -like "*$f*" -or $_.Type -like "*$f*" })
    $ui.DgOu.ItemsSource = $shown
    $ui.BtnOuOpen.IsEnabled = $false
    $count = "$(@($script:OuRows).Count) item(s)"
    if ($f) { $count = "$($shown.Count) of $count" }
    $ui.TxtOuCount.Text = $count
}

function Show-OuContents {
    # Lists what is directly inside a container: sub-containers, then objects.
    param($Node)
    if (-not ($Node -is [System.Windows.Controls.TreeViewItem])) { return }
    try {
        Set-Status "Reading $($Node.Header)..."
        Expand-OuNode $Node                         # its sub-containers, if they have not been read yet
        $objects = @(Get-OuObjects ([string]$Node.Tag))
        $boxes = @($Node.Items | Where-Object { $_ -is [System.Windows.Controls.TreeViewItem] } | ForEach-Object {
            $dn = [string]$_.Tag
            $type = 'container'; if ($dn -like 'OU=*') { $type = 'OU' }
            [pscustomobject]@{
                Name = [string]$_.Header; Type = $type; Kind = 'container'
                Account = ''; Description = [string]$script:OuAbout[$dn]; Dn = $dn; Node = $_
            }
        })
        $script:OuRows = @($boxes) + @($objects)
        $script:OuNode = $Node
        $ui.TxtOuName.Text = [string]$Node.Header
        $ui.TxtOuDn.Text = "DN: $($Node.Tag)"
        $ui.TxtOuFilter.Text = ''
        Update-OuGrid
        $ui.BtnOuUp.IsEnabled = ($Node.Parent -is [System.Windows.Controls.TreeViewItem])
        Update-PinMark
        Set-Status "$($boxes.Count) container(s) and $($objects.Count) object(s) in $($Node.Header)." 'ok'
    }
    catch { Set-Status "Could not read $($Node.Header): $($_.Exception.Message)" 'error' }
}

function Show-OuNode {
    # Goes to a container: lists what is in it, and shows where it is in the tree.
    param($Node)
    if (-not ($Node -is [System.Windows.Controls.TreeViewItem])) { return }
    for ($up = $Node.Parent; $up -is [System.Windows.Controls.TreeViewItem]; $up = $up.Parent) { $up.IsExpanded = $true }
    Show-OuContents $Node
    $Node.IsSelected = $true
    try { $Node.BringIntoView() } catch { }
}

function Find-OuNode {
    # The tree's node for a container, opening the tree down to it on the way.
    # $null when the tree has no way there (a hidden parent, or another domain).
    param([string]$Dn)
    if ($ui.TvOus.Items.Count -eq 0) { return $null }
    $root = $ui.TvOus.Items[0]
    $chain = @()                                    # the containers from just under the domain down to this one
    for ($d = $Dn; $d -and $d -ne [string]$root.Tag; $d = Get-DnParent $d) { $chain = @($d) + $chain }
    if ($d -ne [string]$root.Tag) { return $null }
    $node = $root
    foreach ($step in $chain) {
        Expand-OuNode $node
        $next = $node.Items | Where-Object { ($_ -is [System.Windows.Controls.TreeViewItem]) -and ([string]$_.Tag -eq $step) } | Select-Object -First 1
        if (-not $next) { return $null }
        $node = $next
    }
    $node
}

function Open-DirectoryObject {
    # Opens a row of the list: a sub-container is gone into, anything else is
    # taken to the page that works on its kind.
    param($Row)
    if (-not $Row) { return }
    switch ($Row.Kind) {
        'container' { Show-OuNode $Row.Node }
        'user'      { $ui.NavUsers.IsChecked = $true; $ui.ResetArea.Visibility = 'Collapsed'; Load-User $Row.Account }
        'computer'  { $ui.NavComputers.IsChecked = $true; Load-Computer $Row.Dn }
        'group'     { $ui.NavGroups.IsChecked = $true; Load-Group ([pscustomobject]@{ Name = $Row.Name; Sam = $Row.Account; Desc = $Row.Description; Dn = $Row.Dn }) }
        default     { Set-Status "$($Row.Name) is a $($Row.Kind); there is no page here for those." 'error' }
    }
}

# pinned containers: kept at the top of the left pane, and between sessions
function Get-PinWhere {
    # What a pin shows beside its name, to tell same-named containers apart:
    # the container it is in, or the domain for one at the top.
    param([string]$Dn)
    $parent = Get-DnParent $Dn
    if ($parent -eq $script:DefaultNC) { return $script:DnsRoot }
    Get-DnName $parent
}

function Read-Pins {
    $script:PinsAll = @()
    try {
        $file = Get-PinFile
        if ($file -and (Test-Path -LiteralPath $file)) {
            $data = ConvertFrom-Json ([System.IO.File]::ReadAllText($file))
            $script:PinsAll = @($data | ForEach-Object { $_ } | Where-Object { $_.Dn -and $_.Domain } | ForEach-Object {
                [pscustomobject]@{ Domain = [string]$_.Domain; Name = [string]$_.Name; Dn = [string]$_.Dn }
            })
        }
    } catch { }      # an unreadable file is the same as no pins
    $script:Pins = @($script:PinsAll | Where-Object { $_.Domain -eq $script:DnsRoot } | ForEach-Object {
        [pscustomobject]@{ Name = $_.Name; Dn = $_.Dn; Where = (Get-PinWhere $_.Dn) }
    })
}

function Save-Pins {
    # Writes this domain's pins back, leaving other domains' as they were. What
    # went wrong, if anything, is left in $script:PinSaveError.
    $others = @($script:PinsAll | Where-Object { $_.Domain -ne $script:DnsRoot })
    $mine = @($script:Pins | ForEach-Object { [pscustomobject]@{ Domain = $script:DnsRoot; Name = $_.Name; Dn = $_.Dn } })
    $script:PinsAll = @($others) + @($mine)
    $script:PinSaveError = ''
    try {
        $file = Get-PinFile
        $folder = Split-Path -Parent $file
        if ($folder -and -not (Test-Path -LiteralPath $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject @($script:PinsAll) -Depth 3))
    }
    catch { $script:PinSaveError = $_.Exception.Message }
}

function Update-PinMark {
    # Marks the pin that is open, and words the Pin button for the container showing.
    $here = ''; if ($script:OuNode) { $here = [string]$script:OuNode.Tag }
    $pin = $script:Pins | Where-Object { $_.Dn -eq $here } | Select-Object -First 1
    $ui.LbPins.SelectedItem = $pin
    $ui.BtnOuPin.IsEnabled = [bool]$script:OuNode
    $ui.BtnOuPin.Content = if ($pin) { 'Unpin' } else { 'Pin' }
}

function Update-PinList {
    # Shows the pins, and hides the whole area when there are none.
    $ui.LbPins.ItemsSource = @($script:Pins)
    $ui.PinArea.Visibility = if (@($script:Pins).Count) { 'Visible' } else { 'Collapsed' }
    Update-PinMark
}

function Set-PinStatus {
    # Reports a pin change, or why it could not be saved for next time.
    param([string]$Done)
    if ($script:PinSaveError) { Set-Status "Done for now, but it could not be saved for next time: $($script:PinSaveError)" 'error' }
    else { Set-Status $Done 'ok' }
}

function Remove-Pin {
    param($Pin)
    if (-not $Pin) { return }
    $script:Pins = @($script:Pins | Where-Object { $_.Dn -ne $Pin.Dn })
    Save-Pins
    Update-PinList
    Set-PinStatus "$($Pin.Name) unpinned."
}

function Switch-OuPin {
    # Pins the container that is showing, or unpins it if it is pinned already.
    $node = $script:OuNode
    if (-not $node) { return }
    $dn = [string]$node.Tag
    $pin = $script:Pins | Where-Object { $_.Dn -eq $dn } | Select-Object -First 1
    if ($pin) { Remove-Pin $pin; return }
    $script:Pins = @($script:Pins) + [pscustomobject]@{ Name = [string]$node.Header; Dn = $dn; Where = (Get-PinWhere $dn) }
    Save-Pins
    Update-PinList
    Set-PinStatus "$($node.Header) pinned. It stays at the top of the left pane."
}

function Open-Pin {
    # Goes to a pinned container. If the tree has no way to it, its contents are
    # still listed, just without a place in the tree.
    param($Pin)
    if (-not $Pin) { return }
    $node = Find-OuNode $Pin.Dn
    if (-not $node) { $node = New-OuNode $Pin.Name $Pin.Dn }
    Show-OuNode $node
    if (-not [object]::ReferenceEquals($script:OuNode, $node)) {
        Set-Status "$($Pin.Name) could not be read. If it no longer exists, select it under Pinned and press Delete to unpin it." 'error'
    }
}

$ui.TvOus.AddHandler([System.Windows.Controls.TreeViewItem]::ExpandedEvent,
    [System.Windows.RoutedEventHandler]{ param($s, $e) Expand-OuNode $e.OriginalSource })
$ui.TvOus.Add_SelectedItemChanged({
    $node = $ui.TvOus.SelectedItem
    if ($node -and -not [object]::ReferenceEquals($node, $script:OuNode)) { Show-OuContents $node }
})
$ui.TxtOuFilter.Add_TextChanged({ Update-OuGrid })
$ui.DgOu.Add_SelectionChanged({ $ui.BtnOuOpen.IsEnabled = [bool]$ui.DgOu.SelectedItem })
$ui.DgOu.Add_MouseDoubleClick({ Open-DirectoryObject $ui.DgOu.SelectedItem })
$ui.BtnOuOpen.Add_Click({ Open-DirectoryObject $ui.DgOu.SelectedItem })
$ui.BtnOuUp.Add_Click({ if ($script:OuNode) { Show-OuNode $script:OuNode.Parent } })
$ui.BtnOuPin.Add_Click({ Switch-OuPin })
$ui.BtnTreeReload.Add_Click({ Initialize-OuTree })
$ui.LbPins.Add_SelectionChanged({
    $pin = $ui.LbPins.SelectedItem
    $here = ''; if ($script:OuNode) { $here = [string]$script:OuNode.Tag }
    if ($pin -and $pin.Dn -ne $here) { Open-Pin $pin }
})
$ui.LbPins.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Delete') { Remove-Pin $ui.LbPins.SelectedItem } })

# ----------------------------------------------------- password generator --
function Update-GenPassword {
    $ui.TxtGenOut.Text = New-RandomPassword -Length ([int]$ui.SldLen.Value) `
        -Symbols ([bool]$ui.ChkSymbols.IsChecked) -NoAmbiguous ([bool]$ui.ChkNoAmbiguous.IsChecked)
}
$ui.SldLen.Add_ValueChanged({ $ui.TxtLenLabel.Text = [string][int]$ui.SldLen.Value })
$ui.BtnGenerate.Add_Click({ Update-GenPassword })
$ui.BtnCopyGen.Add_Click({
    if ($ui.TxtGenOut.Text) { Set-ClipboardText $ui.TxtGenOut.Text; Set-Status 'Password copied to clipboard.' 'ok' }
})

# --------------------------------------------------------------- navigation --
function Show-Panel { param([string]$Name)
    foreach ($p in 'PanelUsers','PanelComputers','PanelGroups','PanelTree','PanelPorts','PanelNet','PanelPwGen') {
        $ui[$p].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' }
    }
}
$ui.NavUsers.Add_Checked({ Show-Panel 'PanelUsers' })
$ui.NavComputers.Add_Checked({ Show-Panel 'PanelComputers'; $ui.TxtCompSearch.Focus() | Out-Null })
$ui.NavGroups.Add_Checked({ Show-Panel 'PanelGroups' })
$ui.NavTree.Add_Checked({ Show-Panel 'PanelTree'; if ($ui.TvOus.Items.Count -eq 0) { Initialize-OuTree } })
$ui.NavNet.Add_Checked({ Show-Panel 'PanelNet'; Update-NetGrid })
$ui.NavPorts.Add_Checked({ Show-Panel 'PanelPorts'; if (-not $ui.TxtPortHosts.Text -and $script:DcName) { $ui.TxtPortHosts.Text = $script:DcName }; if (-not $ui.TxtPortPorts.Text) { $ui.TxtPortPorts.Text = $script:PortPresets.Ad } })
$ui.NavPwGen.Add_Checked({ Show-Panel 'PanelPwGen'; if (-not $ui.TxtGenOut.Text) { Update-GenPassword } })

# ------------------------------------------------------------------ startup --
$ui.TxtDomain.Text = $script:DnsRoot

# Which domain controller this session is using, in the title line.
Update-DcLabel
$ui.TxtDc.ToolTip = "The domain controller answering right now. Press 'change' to pick a specific one."
if ($script:DcName) { $ui.TxtStatus.Text = "Ready. Connected to $($script:DcName)." }
$ui.BtnDcChange.Add_Click({ Show-DcPicker })
$ui.BtnDcUse.Add_Click({ Invoke-DcPick })
$ui.BtnDcCancel.Add_Click({ $ui.DcPicker.Visibility = 'Collapsed'; Set-Status 'Ready.' })
$ui.LbDcs.Add_MouseDoubleClick({ Invoke-DcPick })
$ui.TxtDcFilter.Add_TextChanged({ if ($ui.DcPicker.Visibility -eq 'Visible') { Update-DcPickerList } })
$ui.LbDcs.Add_KeyDown({ param($s, $e)
    if ($e.Key -eq 'Return') { Invoke-DcPick } elseif ($e.Key -eq 'Escape') { $ui.DcPicker.Visibility = 'Collapsed' }
})
$ui.TxtWhoAmI.Text = "Signed in as $env:USERDOMAIN\$env:USERNAME"     # kept short: the title line also names the DC

$Window.Title = "AD Quick Admin $($script:AppVersion)"

$ui.TxtSearch.Focus() | Out-Null
if (-not $NoShow) { $Window.ShowDialog() | Out-Null }
