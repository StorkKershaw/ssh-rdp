#Requires -Version 5.1
<#
.SYNOPSIS
    Set up Remote Desktop over an SSH tunnel.

.DESCRIPTION
    -Role Server (the machine connected to; run as Administrator)
        Installs and starts OpenSSH Server, turns Remote Desktop on, and
        disables the inbound Remote Desktop firewall rules, so RDP is
        reachable only through SSH: the tunnel arrives on loopback, which
        Windows Firewall does not filter. With -PublicKey, the key is
        authorized and password logins over SSH are turned off.

    -Role Client (the machine connecting)
        Installs ssh-rdp (https://github.com/StorkKershaw/ssh-rdp) and adds
        a Host entry to ~/.ssh/config that forwards a local port to RDP and
        hands ssh-rdp the RDP options once connected, plus a Start menu
        entry for it. Connecting is then

            ssh-rdp <Alias>

        which runs ssh, opens mstsc through the tunnel, and closes the
        tunnel when mstsc exits.

    Both roles can be run again: they change only what differs. The file is
    ASCII-only, since Windows PowerShell 5.1 reads a file without a BOM in
    the ANSI code page.

.EXAMPLE
    .\Install-RDPOverSSH.ps1 -Role Server -PublicKey (Get-Content id_ed25519.pub)

.EXAMPLE
    .\Install-RDPOverSSH.ps1 -Role Client -Alias office-pc -HostName 192.0.2.10 -User alice -Silent

.EXAMPLE
    # A Windows machine behind a Linux bastion: the bastion forwards to it.
    .\Install-RDPOverSSH.ps1 -Role Client -Alias lab-win -HostName bastion.example.com -User alice `
        -RdpHost lab-win.internal -RdpUser Administrator -LocalPort 20000
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Server', 'Client')]
    [string]
    $Role,

    # Both: the port sshd listens on.
    [ValidateRange(1, 65535)]
    [int]
    $SshPort = 22,

    # Server
    [string]
    $PublicKey,
    # Leave the inbound Remote Desktop rules as they are, so the LAN can
    # still connect directly.
    [switch]
    $KeepRdpFirewallOpen,

    # Client
    [string]
    $Alias,
    [string]
    $HostName,
    [string]
    $User = $env:USERNAME,
    [string]
    $ProxyJump,
    [string]
    $IdentityFile,
    # The RDP server as seen from the SSH server: itself by default, or a
    # machine behind it.
    [string]
    $RdpHost = 'localhost',
    [ValidateRange(1, 65535)]
    [int]
    $RdpPort = 3389,
    # The Windows account to sign in with, when it is not the SSH user.
    [string]
    $RdpUser,
    # Skip the warning about the RDP server's certificate, which is
    # self-signed by default. The SSH host key vouches for the SSH server
    # only, so leave this off when -RdpHost is another machine: the hop from
    # the SSH server to it is outside the tunnel, and the warning is then
    # what would reveal someone in between.
    [switch]
    $Silent,
    # A window instead of full screen.
    [switch]
    $Windowed,
    # Not 3389, which this machine's own RDP server may hold. Give each host
    # its own port, so several tunnels can be up at once.
    [ValidateRange(1, 65535)]
    [int]
    $LocalPort = 13389
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Test-Administrator {
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    ([Security.Principal.WindowsPrincipal]$Identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Replaces the block between Begin and End markers in Lines, or inserts it at
# Index, so that running again updates it in place.
function Set-MarkedBlock {
    param (
        [string[]]
        $Lines,
        [string[]]
        $Block,
        [string]
        $Name,
        [int]
        $Index = -1
    )

    $Begin = "# >>> $Name >>>"
    $End = "# <<< $Name <<<"
    $Lines = @($Lines)
    $First = [Array]::IndexOf($Lines, $Begin)
    $Last = [Array]::IndexOf($Lines, $End)
    $Marked = @($Begin) + $Block + @($End)
    if ($First -ge 0 -and $Last -gt $First) {
        $Before = if ($First -gt 0) { $Lines[0..($First - 1)] } else { @() }
        $After = if ($Last -lt $Lines.Count - 1) { $Lines[($Last + 1)..($Lines.Count - 1)] } else { @() }
        return @($Before) + $Marked + @($After)
    }
    if ($Lines.Count -eq 0) {
        return $Marked
    }
    if ($Index -lt 0 -or $Index -ge $Lines.Count) {
        return $Lines + @('') + $Marked
    }
    $Before = if ($Index -gt 0) { $Lines[0..($Index - 1)] } else { @() }
    return @($Before) + $Marked + @('') + $Lines[$Index..($Lines.Count - 1)]
}

# UTF-8 without a BOM, which OpenSSH would read as part of the first line.
function Write-TextFile {
    param (
        [string]
        $Path,
        [string[]]
        $Lines
    )

    [IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
}

function Install-Server {
    if (-not (Test-Administrator)) {
        Write-Error 'Please run this script as Administrator.'
        exit 1
    }

    # Only when sshd is missing: the capability cmdlets are slow, and
    # Add-WindowsCapability may not return for a long time after the install
    # itself has finished.
    if (-not (Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
        Write-Output 'Installing OpenSSH Server...'
        $Capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
        if ($PSCmdlet.ShouldProcess($Capability.Name, 'Add-WindowsCapability')) {
            Add-WindowsCapability -Online -Name $Capability.Name | Out-Null
        }
    }
    if ((Get-Service -Name sshd).StartType -ne 'Automatic' -and $PSCmdlet.ShouldProcess('sshd', 'Set startup type to Automatic')) {
        Set-Service -Name sshd -StartupType Automatic
    }
    # sshd writes its default sshd_config on its first start.
    $SshdConfig = "$env:ProgramData\ssh\sshd_config"
    if (-not (Test-Path $SshdConfig) -and $PSCmdlet.ShouldProcess('sshd', 'Start-Service')) {
        Start-Service -Name sshd
    }

    Write-Output "Configuring sshd (port $SshPort)..."
    $Settings = @("Port $SshPort")
    # Only with a key in place, so this cannot lock the only way in out.
    if ($PublicKey) {
        $Settings += 'PasswordAuthentication no', 'KbdInteractiveAuthentication no'
    }
    $Current = @(if (Test-Path $SshdConfig) { [IO.File]::ReadAllLines($SshdConfig) })
    # Port adds a listener each time it appears, so the others are commented out.
    $Lines = @($Current | ForEach-Object { if ($_ -match '^\s*Port\s') { "# $_" } else { $_ } })
    # sshd takes the first value of a keyword, and the default config ends in
    # a Match block that whatever is appended would fall into, so the block
    # goes before the first non-comment line.
    $Index = 0
    while ($Index -lt $Lines.Count -and $Lines[$Index] -match '^\s*(#|$)') { $Index++ }
    $Lines = Set-MarkedBlock -Lines $Lines -Block $Settings -Name 'Install-RDPOverSSH' -Index $Index
    if (($Current -join "`n") -ne ($Lines -join "`n") -and $PSCmdlet.ShouldProcess($SshdConfig, 'Update')) {
        $Backup = "$SshdConfig.bak"
        Copy-Item $SshdConfig $Backup -Force
        Write-TextFile -Path $SshdConfig -Lines $Lines
        & "$env:WINDIR\System32\OpenSSH\sshd.exe" -t -f $SshdConfig
        if ($LASTEXITCODE -ne 0) {
            Copy-Item $Backup $SshdConfig -Force
            Write-Error "sshd rejected the new config, so $SshdConfig was restored."
            exit 1
        }
    }
    if ((Test-Path $SshdConfig) -and (Select-String -Path $SshdConfig -Pattern '^\s*AllowTcpForwarding\s+(no|remote)\b' -Quiet)) {
        Write-Warning "$SshdConfig disables local forwarding (AllowTcpForwarding), which the tunnel needs."
    }

    # The capability creates this rule for port 22; a custom port needs it moved.
    $RuleName = 'OpenSSH-Server-In-TCP'
    $Rule = Get-NetFirewallRule -Name $RuleName -ErrorAction SilentlyContinue
    if (-not $Rule -and $PSCmdlet.ShouldProcess($RuleName, 'New-NetFirewallRule')) {
        $Rule = New-NetFirewallRule -Name $RuleName -DisplayName 'OpenSSH Server (sshd)' `
            -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort $SshPort
    }
    if ($Rule -and ($Rule | Get-NetFirewallPortFilter).LocalPort -ne "$SshPort" -and
        $PSCmdlet.ShouldProcess($RuleName, "Set port to $SshPort")) {
        $Rule | Set-NetFirewallRule -LocalPort $SshPort
    }
    # Recent Windows creates the rule for the Private profile only, which a
    # network Windows took as Public leaves closed. The network, rather than
    # the rule, is what to change, so this only says so.
    if ($Rule -and $Rule.Profile -ne 'Any') {
        Get-NetConnectionProfile | Where-Object { -not ($Rule.Profile.ToString() -match $_.NetworkCategory) } | ForEach-Object {
            Write-Warning ("sshd is not reachable over '$($_.InterfaceAlias)', a $($_.NetworkCategory) network; " +
                "the firewall rule covers $($Rule.Profile) only. On a trusted network, run: " +
                "Set-NetConnectionProfile -InterfaceAlias '$($_.InterfaceAlias)' -NetworkCategory Private")
        }
    }

    if ($PublicKey) {
        Write-Output 'Authorizing public key...'
        # sshd reads keys of Administrators members from here, not from
        # ~/.ssh/authorized_keys, and only while no one else can write it.
        $AuthorizedKeys = "$env:ProgramData\ssh\administrators_authorized_keys"
        $Keys = @(if (Test-Path $AuthorizedKeys) { @([IO.File]::ReadAllLines($AuthorizedKeys)) })
        if ($Keys -contains $PublicKey.Trim()) {
            Write-Output 'The public key is already authorized.'
        }
        elseif ($PSCmdlet.ShouldProcess($AuthorizedKeys, 'Add public key')) {
            Write-TextFile -Path $AuthorizedKeys -Lines (@($Keys | Where-Object { $_ }) + $PublicKey.Trim())
        }
        if ((Test-Path $AuthorizedKeys) -and $PSCmdlet.ShouldProcess($AuthorizedKeys, 'Restrict to Administrators and SYSTEM')) {
            # By SID, since the group names are localized.
            icacls.exe $AuthorizedKeys /inheritance:r /grant '*S-1-5-32-544:F' /grant '*S-1-5-18:F' | Out-Null
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        }
    }

    if ($PSCmdlet.ShouldProcess('sshd', 'Restart-Service')) {
        Restart-Service -Name sshd
    }

    Write-Output 'Enabling Remote Desktop...'
    $TerminalServer = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
    if ((Get-ItemPropertyValue $TerminalServer -Name fDenyTSConnections) -ne 0 -and
        $PSCmdlet.ShouldProcess('Remote Desktop', 'Enable')) {
        Set-ItemProperty -Path $TerminalServer -Name fDenyTSConnections -Value 0
    }
    # Network Level Authentication stays on: it checks the password before a
    # session is created, and mstsc handles it through the tunnel as well.
    if ((Get-ItemPropertyValue "$TerminalServer\WinStations\RDP-Tcp" -Name UserAuthentication) -ne 1 -and
        $PSCmdlet.ShouldProcess('Remote Desktop', 'Require Network Level Authentication')) {
        Set-ItemProperty -Path "$TerminalServer\WinStations\RDP-Tcp" -Name UserAuthentication -Value 1
    }

    if (-not $KeepRdpFirewallOpen) {
        Write-Output 'Closing Remote Desktop to the network...'
        # By resource string, since the group's display name is localized.
        $Rules = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction SilentlyContinue |
            Where-Object { $_.Direction -eq 'Inbound' -and $_.Enabled -eq 'True' })
        if ($Rules.Count -and $PSCmdlet.ShouldProcess('Remote Desktop inbound firewall rules', 'Disable')) {
            $Rules | Disable-NetFirewallRule
        }
    }

    Write-Output "Done. Connect from the client through SSH on port $SshPort."
}

# ssh-rdp (https://github.com/StorkKershaw/ssh-rdp) for the current user.
# Installed per user, since it writes its .rdp file next to its exe, which
# Program Files would refuse. Returns the path of ssh-rdp.exe.
function Install-SshRdp {
    # Its uninstall key is named after the installer's AppId, whose doubled
    # closing brace in installer.iss stays in the name ("{4FE5...}}_is1").
    $FindInstalled = {
        Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' |
            Where-Object { $_.PSChildName -like '{4FE582AE-7EE2-49EF-B41D-1459C14A9DF2}*' } |
            ForEach-Object { Join-Path $_.GetValue('InstallLocation') 'ssh-rdp.exe' } |
            Select-Object -First 1
    }
    $SshRdp = & $FindInstalled
    if ($SshRdp) {
        return $SshRdp
    }
    # A fixed release, checked against its hash before it runs, rather than
    # whatever the latest release is: a replaced installer would otherwise run
    # unseen on every machine set up with this script. Update both together.
    $Version = 'v0.0.15'
    $Sha256 = 'bfd05b7193963277efba000997a92555b4f472ddff1b368cb503866776c3861a'
    if (-not $PSCmdlet.ShouldProcess('ssh-rdp', "Install $Version")) {
        return "$env:LOCALAPPDATA\Programs\ssh-rdp\ssh-rdp.exe"
    }

    Write-Host "Installing ssh-rdp $Version..."
    # Windows PowerShell 5.1 may not offer TLS 1.2, which GitHub requires.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # In a directory of its own, since an installer loads DLLs from its directory.
    $Directory = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
    New-Item -Path $Directory -ItemType Directory | Out-Null
    try {
        $Installer = Join-Path $Directory "ssh-rdp.$Version.exe"
        Invoke-WebRequest -UseBasicParsing -OutFile $Installer `
            -Uri "https://github.com/StorkKershaw/ssh-rdp/releases/download/$Version/ssh-rdp.$Version.exe"
        # Through .NET rather than Get-FileHash, which Windows PowerShell fails
        # to load when started from PowerShell 7 with its PSModulePath.
        $Hasher = [Security.Cryptography.SHA256]::Create()
        try {
            $Stream = [IO.File]::OpenRead($Installer)
            try { $Actual = -join ($Hasher.ComputeHash($Stream) | ForEach-Object { $_.ToString('x2') }) }
            finally { $Stream.Dispose() }
        }
        finally { $Hasher.Dispose() }
        if ($Actual -ne $Sha256) {
            Write-Error "The ssh-rdp installer does not match its SHA256 ($Actual), so it was not run."
            exit 1
        }
        $Process = Start-Process $Installer -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CURRENTUSER' -Wait -PassThru
    }
    finally {
        Remove-Item -Path $Directory -Recurse -Force
    }
    if ($Process.ExitCode -ne 0) {
        Write-Error "The ssh-rdp installer exited with $($Process.ExitCode)."
        exit 1
    }
    return & $FindInstalled
}

function Install-Client {
    if (-not $Alias -or -not $HostName) {
        Write-Error 'The Client role needs -Alias and -HostName.'
        exit 1
    }
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        Write-Error 'ssh.exe is not on PATH. Install the OpenSSH Client capability.'
        exit 1
    }

    $SshRdp = Install-SshRdp

    $SshDirectory = "$HOME\.ssh"
    $SshConfig = "$SshDirectory\config"
    if (-not (Test-Path $SshDirectory) -and $PSCmdlet.ShouldProcess($SshDirectory, 'Create directory')) {
        New-Item -Path $SshDirectory -ItemType Directory | Out-Null
    }

    # What ssh-rdp reads from its pipe once ssh is connected. No --password:
    # the config is plain text, and without it mstsc asks for the password.
    $RdpOptions = @('--user', "`"$(if ($RdpUser) { $RdpUser } else { $User })`"",
        # localhost, since ssh-rdp lends the password to TERMSRV/localhost.
        '--address', "localhost:$LocalPort")
    if ($Silent) { $RdpOptions += '--silent' }
    if ($Windowed) { $RdpOptions += '--windowed' }

    $HostLines = @(
        "Host $Alias"
        "    HostName $HostName"
        "    User $User"
        "    Port $SshPort"
    )
    if ($ProxyJump) { $HostLines += "    ProxyJump $ProxyJump" }
    if ($IdentityFile) { $HostLines += "    IdentityFile $IdentityFile", '    IdentitiesOnly yes' }
    $HostLines += @(
        "    LocalForward localhost:$LocalPort ${RdpHost}:$RdpPort"
        # Fail rather than connect without the tunnel, such as when another
        # session holds the port.
        '    ExitOnForwardFailure yes'
        '    ServerAliveInterval 60'
        # Runs through cmd once connected, and hands the RDP options to the
        # ssh-rdp that started this ssh. %n is this alias, which ssh-rdp names
        # its pipe after.
        '    PermitLocalCommand yes'
        "    LocalCommand echo $($RdpOptions -join ' ') > \\.\pipe\ssh-rdp-%n"
    )

    $Current = @(if (Test-Path $SshConfig) { @([IO.File]::ReadAllLines($SshConfig)) })
    # Before any Host * that would otherwise set the same keywords first.
    $Index = 0
    while ($Index -lt $Current.Count -and $Current[$Index] -notmatch '^\s*(Host|Match)\s') { $Index++ }
    $Lines = Set-MarkedBlock -Lines $Current -Block $HostLines -Name "Install-RDPOverSSH $Alias" -Index $Index
    if (($Current -join "`n") -ne ($Lines -join "`n") -and $PSCmdlet.ShouldProcess($SshConfig, "Write Host $Alias")) {
        Write-TextFile -Path $SshConfig -Lines $Lines
    }

    # A Start menu entry per host, since ssh-rdp is not on PATH.
    $Shortcut = "$env:APPDATA\Microsoft\Windows\Start Menu\Programs\ssh-rdp\$Alias.lnk"
    if ($PSCmdlet.ShouldProcess($Shortcut, 'Create shortcut')) {
        New-Item -Path (Split-Path $Shortcut) -ItemType Directory -Force | Out-Null
        $Link = (New-Object -ComObject WScript.Shell).CreateShortcut($Shortcut)
        $Link.TargetPath = $SshRdp
        $Link.Arguments = $Alias
        $Link.IconLocation = $SshRdp
        $Link.Save()
    }

    Write-Output "Done. Connect from the Start menu (ssh-rdp > $Alias) or with:"
    Write-Output "  & '$SshRdp' $Alias"
    # ssh-rdp runs ssh without a console, where no prompt can be answered.
    Write-Output "ssh-rdp cannot answer SSH prompts: run 'ssh $Alias exit' once to accept the host key,"
    Write-Output 'and use a key without a passphrase or one loaded in ssh-agent.'
}

switch ($Role) {
    'Server' { Install-Server }
    'Client' { Install-Client }
}
