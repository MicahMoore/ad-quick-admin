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
        Title="AD Quick Admin" Height="760" Width="1160"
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
        <RadioButton x:Name="NavGroups" Style="{StaticResource NavItem}" Content="Group Lookup"/>
        <!-- a labelled rule, like the zones in a terminal sidebar -->
        <DockPanel Margin="16,16,0,6">
          <Border DockPanel.Dock="Left" Width="16" Height="1" Background="{StaticResource Dim}"
                  VerticalAlignment="Center"/>
          <TextBlock DockPanel.Dock="Left" Text="Tools" Foreground="{StaticResource Dim}" Margin="8,0,8,0"/>
          <Border Height="1" Background="{StaticResource Dim}" VerticalAlignment="Center"/>
        </DockPanel>
        <RadioButton x:Name="NavPorts" Style="{StaticResource NavItem}" Content="Port Test"/>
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
            <ColumnDefinition Width="320" MinWidth="180"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*" MinWidth="320"/>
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
                  <TextBlock x:Name="ChipEnabledText"/>
                </Border>
                <Border x:Name="ChipLocked" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipLockedText"/>
                </Border>
                <Border x:Name="ChipPwd" Padding="8,2" Margin="0,0,8,4">
                  <TextBlock x:Name="ChipPwdText"/>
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

              <TabControl Grid.Row="5" Margin="0,8,0,0">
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
                        <DataGridTextColumn Header="Attribute" Binding="{Binding Name}" Width="250"/>
                        <DataGridTextColumn Header="Value" Binding="{Binding Value}" Width="*"/>
                        <DataGridTextColumn Header="" Binding="{Binding Access}" Width="84"/>
                      </DataGrid.Columns>
                    </DataGrid>
                  </DockPanel>
                </TabItem>
                <TabItem Header="Groups">
                  <DockPanel Margin="0,10,0,0">
                    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,8" LastChildFill="False">
                      <Button x:Name="BtnLeaveGroups" DockPanel.Dock="Right" Style="{StaticResource BtnDanger}"
                              Content="Remove from Selected" IsEnabled="False"/>
                      <TextBlock x:Name="TxtUserGroupCount" DockPanel.Dock="Left" Text="" VerticalAlignment="Center"
                                 Foreground="{StaticResource Dim}"/>
                    </DockPanel>
                    <ListBox x:Name="LbGroups" FontSize="12" SelectionMode="Extended" DisplayMemberPath="Name"
                             ScrollViewer.HorizontalScrollBarVisibility="Disabled"/>
                  </DockPanel>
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
            <ColumnDefinition Width="350" MinWidth="200"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*" MinWidth="320"/>
          </Grid.ColumnDefinitions>
          <GridSplitter x:Name="SplitGroups" Grid.Column="1" Style="{StaticResource PaneSplitter}" Margin="6,0"/>

          <!-- group results (multi-select) -->
          <Border Grid.Column="0" Style="{StaticResource Card}">
            <DockPanel>
              <TextBlock DockPanel.Dock="Top" x:Name="TxtGroupCount" Text="Results  (Ctrl/Shift-click to multi-select)"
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
                      <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="*"/>
                      <DataGridTextColumn Header="Account" Binding="{Binding Account}" Width="160"/>
                      <DataGridTextColumn Header="Email" Binding="{Binding Email}" Width="250"/>
                      <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="70"/>
                    </DataGrid.Columns>
                  </DataGrid>
                </TabItem>
                <TabItem Header="Add Members">
                  <DockPanel Margin="0,10,0,0">
                    <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                      <Button x:Name="BtnAddSearch" DockPanel.Dock="Right" Style="{StaticResource BtnGhost}"
                              Content="Find People" Margin="8,0,0,0"/>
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
            <DataGridTextColumn Header="Host" Binding="{Binding Host}" Width="260"/>
            <DataGridTextColumn Header="Address" Binding="{Binding Address}" Width="170"/>
            <DataGridTextColumn Header="Port" Binding="{Binding Port}" Width="80"/>
            <DataGridTextColumn Header="Result" Binding="{Binding Result}" Width="*">
              <DataGridTextColumn.ElementStyle>
                <Style TargetType="TextBlock">
                  <Style.Triggers>
                    <DataTrigger Binding="{Binding Result}" Value="open">
                      <Setter Property="Foreground" Value="#8FD68F"/>
                    </DataTrigger>
                  </Style.Triggers>
                </Style>
              </DataGridTextColumn.ElementStyle>
            </DataGridTextColumn>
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
        $ui.TxtMeta.Text = "Last logon: $lastLogon     Password set: $pwdSet     Bad pwd count: $bad"
        $ui.TxtDn.Text = "DN: $dn"      # the whole distinguished name: the account's own name, then where it lives

        # attributes table: every attribute this object may have, the way the
        # Attribute Editor in AD Users and Computers lists them. Ones with no
        # value show <not set>. The directory itself says which attributes exist
        # for the object (allowedAttributes) and which of them this account may
        # write (allowedAttributesEffective).
        $setNames = @{}
        foreach ($n in $r.Properties.PropertyNames) { $setNames[([string]$n).ToLowerInvariant()] = [string]$n }
        $proper = @{}                   # lower-case name -> the name as the schema spells it
        $script:AttrWritable = @{}      # lower-case names this account may change
        try {
            $ue = Get-UserEntry $dn
            $ue.RefreshCache(@('allowedAttributes', 'allowedAttributesEffective'))
            foreach ($a in $ue.Properties['allowedAttributes']) { $proper[([string]$a).ToLowerInvariant()] = [string]$a }
            foreach ($a in $ue.Properties['allowedAttributesEffective']) { $script:AttrWritable[([string]$a).ToLowerInvariant()] = $true }
            $ue.Dispose()
        } catch { }     # without those lists, only attributes that have values are shown
        $keys = @(@($setNames.Keys) + @($proper.Keys) | Sort-Object -Unique)
        $script:AttrList = foreach ($k in $keys) {
            $isSet = $setNames.ContainsKey($k)
            $value = '<not set>'
            if ($isSet) { $value = (@($r.Properties[$setNames[$k]] | ForEach-Object { Format-LdapValue $k $_ }) -join ';  ') }
            $name = $k
            if ($proper.ContainsKey($k)) { $name = $proper[$k] }
            $access = ''
            if ($script:AttrWritable.Count -and -not $script:AttrWritable.ContainsKey($k)) { $access = 'read-only' }
            [pscustomobject]@{ Name = $name; Value = $value; Access = $access; IsSet = $isSet }
        }
        $ui.TxtAttrFilter.Text = ''
        Update-AttrGrid

        # groups
        $groups = @()
        if ($r.Properties.Contains('memberof')) {
            $groups = @($r.Properties['memberof'] | ForEach-Object {
                [pscustomobject]@{ Name = (Get-DnName "$_"); Dn = "$_" }
            } | Sort-Object Name)
        }
        $ui.LbGroups.ItemsSource = $groups
        $ui.TxtUserGroupCount.Text = "$($groups.Count) group(s).  Ctrl/Shift-click to select several."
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
# The Attributes tab lists every attribute the account may have. Double-click
# one (or select it and press Edit) to change it, as in the Attribute Editor of
# AD Users and Computers.

function Update-AttrGrid {
    # Applies the filter box and the "Show unset too" box to the table.
    $f = $ui.TxtAttrFilter.Text
    $all = [bool]$ui.ChkAttrAll.IsChecked
    $ui.DgAttrs.ItemsSource = @($script:AttrList | Where-Object {
        ($all -or $_.IsSet) -and (-not $f -or $_.Name -like "*$f*" -or $_.Value -like "*$f*")
    })
    $ui.BtnAttrEdit.IsEnabled = $false
}
$ui.TxtAttrFilter.Add_TextChanged({ Update-AttrGrid })
$ui.ChkAttrAll.Add_Click({ Update-AttrGrid })

function Get-SelectedAttr {
    if ($ui.DgAttrs.SelectedCells.Count) { return $ui.DgAttrs.SelectedCells[0].Item }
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
    param($Row)
    if (-not $Row -or -not $script:CurrentDn) { return }
    $name = [string]$Row.Name
    $key  = $name.ToLowerInvariant()
    try {
        if ($script:AttrWritable.Count -and -not $script:AttrWritable.ContainsKey($key)) {
            Set-Status "$name is read-only: the directory does not let this account change it." 'error'
            return
        }
        Set-Status "Reading $name..."
        $schema = Get-AttrSchema $name
        if ($schema.Kind -eq 'binary') { Set-Status "$name holds binary data, which this editor cannot change." 'error'; return }
        if ($schema.Kind -eq 'time')   { Set-Status "$name is a date-and-time attribute, which this editor cannot change yet." 'error'; return }
        if ($schema.Kind -eq 'other')  { Set-Status "$name holds a kind of value this editor cannot change." 'error'; return }

        # the values as they are stored, not as the table formats them
        $s = New-Searcher -Filter '(objectClass=*)' -Props @($name) -Base $script:CurrentDn -Scope Base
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

        $script:AttrEdit = @{ Name = $name; Key = $key; Kind = $schema.Kind; Single = $schema.Single; Old = $old }
        $ui.TxtAttrEditName.Text = "$name   on $($script:CurrentSam)"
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
        if (-not (Confirm-Action -Text ("Change $($e.Name) on $($script:CurrentSam)?`n`nFrom:  $oldText`n`nTo:      $newText") -Title 'Confirm' -Icon 'Warning')) { return }

        Set-Status "Writing $($e.Name)..."
        $entry = Get-UserEntry $script:CurrentDn
        if ($new.Count -eq 0)     { $entry.Properties[$e.Name].Clear() }
        elseif ($new.Count -eq 1) { $entry.Properties[$e.Name].Value = $new[0].Value }
        else                      { $entry.Properties[$e.Name].Value = [object[]]@($new | ForEach-Object { $_.Value }) }
        $entry.CommitChanges()

        $ui.AttrEditor.Visibility = 'Collapsed'
        $script:AttrEdit = $null
        # show the account as the directory now has it (the logon name itself may be what changed)
        $sam = $script:CurrentSam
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

function Invoke-GroupSearch {
    $q = $ui.TxtGroupSearch.Text.Trim()
    if (-not $q) { return }
    try {
        Set-Status "Searching groups for '$q'..."
        $e = ConvertTo-LdapSafe $q
        # substring match on the whole phrase, OR every word appearing anywhere in the name.
        # "Test Group" therefore finds "Sales-Test Group folder permissions".
        $words   = @($e -split '\s+' | Where-Object { $_ })
        $perWord = -join ($words | ForEach-Object { "(cn=*$_*)" })
        $filter  = "(&(objectCategory=group)(|(cn=*$e*)(sAMAccountName=*$e*)(&$perWord)))"
        $s = New-Searcher -Filter $filter -Props @('name','samaccountname','description','distinguishedname')
        $s.SizeLimit = 200
        $results = @($s.FindAll() | ForEach-Object {
            [pscustomobject]@{
                Name = [string](Get-Prop $_ 'name')
                Sam  = [string](Get-Prop $_ 'samaccountname')
                Desc = [string](Get-Prop $_ 'description')
                Dn   = [string](Get-Prop $_ 'distinguishedname')
            }
        } | Sort-Object Name)
        $ui.LbGroupResults.ItemsSource = $results
        $ui.TxtGroupCount.Text = "Results ($($results.Count))  (Ctrl/Shift-click to multi-select)"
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

# user page, Groups tab: take the account out of the groups selected there
function Remove-UserFromGroups {
    param($Groups)
    $groups = @($Groups)
    if (-not $script:CurrentDn -or $groups.Count -eq 0) { return }
    $names = ($groups | Select-Object -First 8 | ForEach-Object { $_.Name }) -join ', '
    if ($groups.Count -gt 8) { $names += ", and $($groups.Count - 8) more" }
    if (-not (Confirm-Action -Text "Remove $($script:CurrentSam) from $($groups.Count) group(s)?`n`n$names" -Title 'Confirm' -Icon 'Warning')) { return }
    $removed = 0; $failed = @()
    foreach ($g in $groups) {
        try { Remove-GroupMember -GroupDn $g.Dn -MemberDn $script:CurrentDn; $removed++ }
        catch { $failed += "$($g.Name): $($_.Exception.Message)" }
    }
    $sam = $script:CurrentSam
    Load-User $sam
    if ($failed.Count) { Set-Status "$sam removed from $removed group(s); $($failed.Count) failed - $($failed[0])" 'error' }
    else { Set-Status "$sam removed from $removed group(s)." 'ok' }
}

$ui.LbGroups.Add_SelectionChanged({ $ui.BtnLeaveGroups.IsEnabled = ($ui.LbGroups.SelectedItems.Count -gt 0) })
$ui.BtnLeaveGroups.Add_Click({ Remove-UserFromGroups @($ui.LbGroups.SelectedItems) })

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
        Set-Status "Searching people for '$q'..."
        $e = ConvertTo-LdapSafe $q
        $s = New-Searcher -Filter "(&(objectCategory=person)(objectClass=user)(|(anr=$e)(mail=$e*)(sAMAccountName=$e*)))" `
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
            $ge = New-DirEntry $script:CurrentGroup.Dn
            [void]$ge.Properties['member'].Add($p.Dn)
            $ge.CommitChanges()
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

# ---------------------------------------------------------------- port test --
# "Can this machine reach that port?" for one or more hosts, like
# Test-NetConnection, but several at once.

$script:PortPresets = @{
    Ad     = '53, 88, 135, 389, 445, 464, 636, 3268, 3269'
    Web    = '80, 443'
    Remote = '22, 3389, 5985, 5986'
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
    foreach ($p in 'PanelUsers','PanelGroups','PanelPorts','PanelPwGen') {
        $ui[$p].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' }
    }
}
$ui.NavUsers.Add_Checked({ Show-Panel 'PanelUsers' })
$ui.NavGroups.Add_Checked({ Show-Panel 'PanelGroups' })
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
