# Install or update Kova for this user, in Windows PowerShell 5.1 or PowerShell 7.
#   irm https://github.com/kovalang-org/kova/releases/latest/download/install.ps1 | iex
# KOVA_VERSION selects a release instead of the latest. KOVA_DOWNLOAD_URL can name
# an HTTPS mirror or a local directory containing the zip and SHA256SUMS.
# Only use a source you trust: the installer runs the downloaded program. The
# checksum catches corruption, not a compromised server supplying both files.
# KOVA_INSTALL selects a private parent for versions. To uninstall, remove
# Kova's directory from your user Path, then delete the versions you installed.

# Run in a child scope even under Invoke-Expression. A truncated script does nothing.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $os = [Environment]::OSVersion
    if ($os.Platform -ne 'Win32NT' -or -not [Environment]::Is64BitOperatingSystem -or $os.Version.Build -lt 22000) {
        throw 'Kova needs 64-bit Windows 11 or Windows Server 2025 or later.'
    }
    if ($os.Version.Build -lt 26100 -and (Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) {
        throw 'Kova needs Windows Server 2025 or later.'
    }
    # An emulated PowerShell can report its own processor instead of the computer's.
    if (!('Kova.Machine' -as [type])) {
        Add-Type -Namespace Kova -Name Machine -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll")]
public static extern bool IsWow64Process2(IntPtr process, out ushort emulated, out ushort native);
'@
    }
    $emulated = [uint16]0
    $native = [uint16]0
    if (![Kova.Machine]::IsWow64Process2([IntPtr](-1), [ref]$emulated, [ref]$native)) {
        throw 'Could not determine the Windows processor.'
    }
    $arch = switch ($native) {
        0x8664 { 'x86_64' }
        0xaa64 { 'arm64' }
        default { throw "Kova needs x86-64 or arm64 Windows; this computer reports $native." }
    }
    $top = "kova-windows-$arch"
    $requested = $env:KOVA_VERSION -replace '^v',''
    if ($env:KOVA_VERSION -and $requested -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'KOVA_VERSION must be a version number, for example 0.2.0.'
    }
    $base = $env:KOVA_DOWNLOAD_URL
    if (!$base) {
        $base = 'https://github.com/kovalang-org/kova/releases'
        if ($requested) { $base += '/download/v' + $requested }
        else { $base += '/latest/download' }
    }
    $root = $env:KOVA_INSTALL
    if (!$root) { $root = "$env:LOCALAPPDATA\Programs\kova" }
    if ($root -notmatch '^[a-z]:\\' -or $root -match '[;%]') {
        throw 'Set KOVA_INSTALL to an absolute local directory without ; or %.'
    }
    # Leave room under MAX_PATH for staging and the longest file in the archive.
    if ([IO.Path]::GetFullPath($root).Length -gt 115) {
        throw 'Install path too long. Set KOVA_INSTALL to a shorter directory (up to 115 characters).'
    }
    $versions = [IO.Directory]::CreateDirectory("$root\versions").FullName
    $work = [IO.Directory]::CreateDirectory("$versions\.install.$([IO.Path]::GetRandomFileName())").FullName

    function Download($name) {
        if ($base -match '^[a-z]:\\') {
            [IO.File]::Copy("$base\$name", "$work\$name")
            return
        }
        # Windows PowerShell's automatic redirects can leave HTTPS.
        Add-Type -AssemblyName System.Net.Http
        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $client = [Net.Http.HttpClient]::new($handler)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('Kova-Installer/1')
        $tls = [Net.ServicePointManager]::SecurityProtocol
        try {
            if ($PSVersionTable.PSVersion.Major -eq 5 -and $tls -ne 0) {
                [Net.ServicePointManager]::SecurityProtocol = 'Tls12'
            }
            $url = [uri]($base.TrimEnd('/') + '/' + $name)
            for ($i = 0; $i -le 5; $i++) {
                if ($url.Scheme -ne 'https') { throw 'Expected HTTPS for the download and every redirect.' }
                $response = $client.GetAsync($url).GetAwaiter().GetResult()
                try {
                    if ([int]$response.StatusCode -in 301,302,303,307,308) {
                        $url = [uri]::new($url, $response.Headers.Location)
                        continue
                    }
                    $null = $response.EnsureSuccessStatusCode()
                    [IO.File]::WriteAllBytes("$work\$name", $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
                    # HttpClient doesn't mark Internet downloads.
                    Set-Content -LiteralPath "$work\$name" -Stream Zone.Identifier -Encoding Ascii -Value "[ZoneTransfer]`r`nZoneId=3"
                    return
                } finally { $response.Dispose() }
            }
            throw 'Too many redirects.'
        } catch { throw "Could not download $name from ${base}: $_" }
        finally {
            $client.Dispose()
            if ($PSVersionTable.PSVersion.Major -eq 5) { [Net.ServicePointManager]::SecurityProtocol = $tls }
        }
    }

    function NotifyExplorer {
        if (!('Kova.EnvironmentChange' -as [type])) {
            Add-Type -Namespace Kova -Name EnvironmentChange -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("user32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern IntPtr SendMessageTimeout(IntPtr window, uint msg, UIntPtr wParam,
    string text, uint flags, uint timeout, out UIntPtr result);
'@
        }
        $result = [UIntPtr]::Zero
        # WM_SETTINGCHANGE to all top-level windows, skipping hung applications.
        if ([Kova.EnvironmentChange]::SendMessageTimeout([IntPtr]65535, 26, [UIntPtr]::Zero,
                'Environment', 2, 2000, [ref]$result) -eq [IntPtr]::Zero) { throw 'Notification timed out.' }
    }

    # Keep other entries verbatim, including unexpanded variables and empty entries.
    function UpdatedPath($old) {
        $other = @($old -split ';' -notmatch $pattern)
        if (!$old -or !$other.Count) { return $dir }
        $new = $dir + ';' + ($other -join ';')
        if ($new.Length -ge 32767 -or [Environment]::ExpandEnvironmentVariables($new).Length -ge 32767) { throw 'Path would be too long. Shorten it and try again.' }
        return $new
    }

    try {
        Write-Host "Downloading $top.zip"
        Download SHA256SUMS
        Download "$top.zip"
        $rows = @(Get-Content -LiteralPath "$work\SHA256SUMS" | Where-Object { $_ -match "^([0-9a-f]{64})\s+\*?$top\.zip$" })
        $hash = (Get-FileHash -LiteralPath "$work\$top.zip" -Algorithm SHA256).Hash
        if ($rows.Count -ne 1 -or $rows[0].Substring(0,64) -ne $hash) {
            throw "SHA-256 mismatch or missing checksum for $top.zip in SHA256SUMS. Nothing installed."
        }
        Add-Type -AssemblyName System.IO.Compression,System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead("$work\$top.zip")
        try {
            # Our zip has regular files only, under one exact root. Refuse drive names,
            # streams, backslashes, dot components, Unix links and Windows reparse points.
            foreach ($entry in $zip.Entries) {
                $type = ($entry.ExternalAttributes -shr 16) -band 0xf000
                if (!$entry.FullName.StartsWith("$top/", [StringComparison]::Ordinal) -or
                    $entry.FullName -match '[:\\]|//|[. /]$|[. ]/' -or
                    $type -notin 0,0x8000 -or ($entry.ExternalAttributes -band 0x400)) {
                    throw "Unexpected zip entry: $($entry.FullName)"
                }
            }
            [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zip, $work)
        } finally { $zip.Dispose() }
        # ZipFile doesn't carry the Mark of the Web to the extracted files as Explorer does.
        if ((Get-Item -LiteralPath "$work\$top.zip" -Stream *).Stream -contains 'Zone.Identifier') {
            $stream = @{ Stream = 'Zone.Identifier' }
            if ($PSVersionTable.PSVersion.Major -ge 6) { $stream.AsByteStream = $true }
            else { $stream.Encoding = 'Byte' }
            $mark = Get-Content -LiteralPath "$work\$top.zip" @stream -Raw
            Get-ChildItem -LiteralPath "$work\$top" -Recurse -File -Force | ForEach-Object {
                Set-Content -LiteralPath $_.FullName @stream -Value $mark
            }
        }
        $previous = Get-Command kova -ErrorAction SilentlyContinue
        $built = & "$work\$top\kova.exe" version
        if ($LASTEXITCODE -or $built -isnot [string] -or $built -notmatch '^kova (\d+\.\d+\.\d+) ') { throw 'The downloaded kova.exe did not run.' }
        $version = $Matches[1]
        if ($requested -and $version -ne $requested) { throw "Expected Kova $requested, got $version." }
        $dir = "$versions\$version-$($hash.Substring(0,16))"
        $pattern = '^' + [regex]::Escape($versions) + '\\\d+\.\d+\.\d+-[0-9a-f]{16}$'
        $session = UpdatedPath $env:Path

        # A concrete path, not a junction: a running compiler must still find its own runtime.
        # Serialize only the switch. Windows closes the lock even if this process dies.
        for ($attempt = 0; ; $attempt++) {
            try {
                $lock = [IO.File]::Open("$versions\.install.lock", 'OpenOrCreate', 'Write', 'None')
                break
            } catch [IO.IOException] {
                if (($_.Exception.HResult -band 65535) -ne 32 -or $attempt -ge 100) { throw }
                Start-Sleep -Milliseconds 100
            }
        }
        try {
            if ([IO.Directory]::Exists($dir)) {
                $exe = Get-FileHash -LiteralPath "$work\$top\kova.exe"
                if ($exe.Hash -ne (Get-FileHash -LiteralPath "$dir\kova.exe").Hash) {
                    throw "Damaged kova.exe. Remove $dir and try again."
                }
                & "$dir\kova.exe" verify
                if ($LASTEXITCODE) { throw "Damaged Kova install. Remove $dir and try again." }
            } else {
                & "$work\$top\kova.exe" verify
                if ($LASTEXITCODE) { throw 'Damaged Kova download. Nothing installed.' }
                # Windows can still have files open briefly after the verifier exits.
                for ($attempt = 0; ; $attempt++) {
                    try {
                        [IO.Directory]::Move("$work\$top", $dir)
                        break
                    } catch [IO.IOException], [UnauthorizedAccessException] {
                        if (($_.Exception.HResult -band 65535) -notin 5,32) { throw }
                        if ($attempt -ge 50) {
                            throw "Could not move the verified install to $dir. Close programs using $work and run the installer again. Your Path is unchanged. $_"
                        }
                        Start-Sleep -Milliseconds 100
                    }
                }
            }
            $key = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
            try {
                $old = $key.GetValue('Path', $null, 'DoNotExpandEnvironmentNames')
                $kind = if ($null -eq $old) { 'ExpandString' } else { $key.GetValueKind('Path') }
                if ($kind -notin 'String','ExpandString') { throw 'Expected a string in your user Path.' }
                $new = UpdatedPath $old
                if ($old -cne $new) { $key.SetValue('Path', $new, $kind) }
            } finally { $key.Dispose() }
            $env:Path = $session
        } finally { $lock.Dispose() }
        if ($old -cne $new) {
            try { NotifyExplorer } catch { Write-Warning "Could not notify Explorer: $_" }
        }
        Write-Host "Installed $built in $dir"
        Write-Host 'This terminal has the new Path. Open a new terminal in other apps; if needed, sign out and back in.'
        if ($previous -and $previous.Source -notmatch ($pattern.TrimEnd('$') + '\\kova\.exe$')) {
            Write-Warning "Another kova was already available ($($previous.Source)). Check Get-Command kova in a new terminal."
        }
        $command = Get-Command kova -ErrorAction SilentlyContinue
        if (!$command -or $command.Source -ne "$dir\kova.exe") {
            Write-Warning "Another command takes precedence. Run $dir\kova.exe directly."
        }
        Write-Host "You can delete older versions in $versions once no command or terminal uses them."
    } finally {
        try { [IO.Directory]::Delete($work, $true) }
        catch { Write-Warning "Could not remove temporary directory ${work}: $_" }
    }
}
