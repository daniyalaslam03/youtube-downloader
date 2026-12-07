<#
.SYNOPSIS
    Updates the third-party executables bundled with YouTube Downloader.

.DESCRIPTION
    Downloads the pinned versions of yt-dlp, Node.js (Windows x64) and the
    Gyan FFmpeg "essentials" static build from their official sources, checks
    each downloaded executable by running its version flag, backs up the
    files currently in <root>\bin, and replaces them.

    The pinned versions below mirror THIRD-PARTY-NOTICES.md next to this
    script. Versions and URLs are declared once in $Versions / $Urls so a
    future upgrade only requires editing those two hashtables.

    Written for Windows PowerShell 5.1. The application engine starts this
    script with administrator rights, so this script never uses Start-Process
    or requests elevation itself.

    On any failure, binaries that were already replaced are restored from
    bin\update-backup. The exit code is 0 on full success and 1 on failure.
#>

$ErrorActionPreference = 'Stop'

# Older .NET Framework defaults can still negotiate TLS 1.0 for web requests.
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}
catch {
    # Best effort only; a modern system does not need this.
}

# ---------------------------------------------------------------------------
# PINNED VERSIONS AND OFFICIAL SOURCE URLS
# Keep these in sync with THIRD-PARTY-NOTICES.md.
# ---------------------------------------------------------------------------
$Versions = @{
    YtDlp  = '2026.11.23'   # yt-dlp standalone Windows executable
    FFmpeg = '8.1.2'        # Gyan essentials static build (GPLv3)
    Node   = 'v24.21.0'     # Node.js LTS, Windows x64
}

$Urls = @{
    # yt-dlp GitHub release: a single, standalone yt-dlp.exe asset.
    YtDlp = "https://github.com/yt-dlp/yt-dlp/releases/download/$($Versions.YtDlp)/yt-dlp.exe"

    # Gyan hosts versioned essentials archives on his official GyanD/codexffmpeg
    # release mirror; gyan.dev itself only advertises a moving "latest" link.
    # Change the asset name here if the upstream naming changes.
    FFmpeg = "https://github.com/GyanD/codexffmpeg/releases/download/$($Versions.FFmpeg)/ffmpeg-$($Versions.FFmpeg)-essentials_build.zip"

    # Official Node.js binary distribution for Windows x64.
    Node = "https://nodejs.org/dist/$($Versions.Node)/node-$($Versions.Node)-win-x64.zip"
}

# One entry per executable that must end up in <root>\bin.
# Kind 'Exe' = standalone download, 'Zip' = extract the named files from the archive.
$Tools = @(
    @{ Name = 'yt-dlp'; Exe = 'yt-dlp.exe'; UrlKey = 'YtDlp';  Kind = 'Exe'; VersionArgs = @('--version'); ExpectedVersion = $Versions.YtDlp;  MinBytes = 1MB;  ZipExe = @() }
    @{ Name = 'node';   Exe = 'node.exe';   UrlKey = 'Node';   Kind = 'Zip'; VersionArgs = @('--version'); ExpectedVersion = $Versions.Node;   MinBytes = 1MB;  ZipExe = @('node.exe'); IncludeDlls = $true }
    @{ Name = 'ffmpeg'; Exe = 'ffmpeg.exe'; UrlKey = 'FFmpeg'; Kind = 'Zip'; VersionArgs = @('-version');   ExpectedVersion = $Versions.FFmpeg; MinBytes = 10MB; ZipExe = @('ffmpeg.exe','ffprobe.exe') }
    @{ Name = 'ffprobe';Exe = 'ffprobe.exe';UrlKey = 'FFmpeg'; Kind = 'Zip'; VersionArgs = @('-version');   ExpectedVersion = $Versions.FFmpeg; MinBytes = 10MB; ZipExe = @('ffmpeg.exe','ffprobe.exe') }
)

# ---------------------------------------------------------------------------
# PATHS AND RUN STATE
# ---------------------------------------------------------------------------
$Root = $PSScriptRoot
if ([string]::IsNullOrEmpty($Root)) {
    $Root = Split-Path -Parent $MyInvocation.MyCommand.Path
}

$BinDir    = Join-Path $Root 'bin'
$BackupDir = Join-Path $BinDir 'update-backup'
$TempRoot  = if ($env:TEMP) { $env:TEMP } else { [IO.Path]::GetTempPath() }
$TempDir   = Join-Path $TempRoot ('YouTubeDownloaderUpdate-' + [guid]::NewGuid().ToString('N'))
$StageDir  = Join-Path $TempDir 'staged'

$script:DownloadCache = @{}
$script:ExtractCache  = @{}
$script:StagedByTool  = @{}
$script:BackupItems   = @()
$script:InstalledNames = @()
$script:ToolStatus    = @{}
foreach ($tool in $Tools) {
    $script:ToolStatus[$tool.Name] = 'Pending'
}

# ---------------------------------------------------------------------------
# HELPERS
# ---------------------------------------------------------------------------
function Write-Heading([string]$Text) {
    Write-Host ''
    Write-Host $Text -ForegroundColor Cyan
}

function Write-Good([string]$Text) {
    Write-Host $Text -ForegroundColor Green
}

function Write-Bad([string]$Text) {
    Write-Host $Text -ForegroundColor Red
}

function Write-WarningText([string]$Text) {
    Write-Host $Text -ForegroundColor Yellow
}

function Write-Note([string]$Text) {
    Write-Host $Text -ForegroundColor Gray
}

# Runs an executable with its version flag and returns its first output line
# and exit code. Native stderr is tolerated, and the caller's error preference
# is restored even if the executable cannot be started.
function Invoke-VersionProbe {
    param(
        [string]$Path,
        [string[]]$Arguments
    )

    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $output = @()
    $code = -1

    try {
        $output = @(& $Path @Arguments 2>&1)
        $code = $LASTEXITCODE
    }
    catch {
        $output = @($_.Exception.Message)
        $code = -1
    }
    finally {
        $ErrorActionPreference = $previousPreference
    }

    $firstLine = ''
    foreach ($line in $output) {
        $text = [string]$line
        if (![string]::IsNullOrWhiteSpace($text)) {
            $firstLine = $text.Trim()
            break
        }
    }

    # Validation rule: the version flag must exit with code 0.
    return [pscustomobject]@{
        Success  = ($code -eq 0)
        ExitCode = $code
        Text     = $firstLine
    }
}

function Get-InstalledVersion {
    param(
        [string]$Path,
        [string[]]$VersionArgs
    )

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        return 'Not installed'
    }

    $probe = Invoke-VersionProbe -Path $Path -Arguments $VersionArgs
    if (!$probe.Success) {
        return "Unknown (exit code $($probe.ExitCode))"
    }
    if ([string]::IsNullOrWhiteSpace($probe.Text)) {
        return 'Unknown (no version output)'
    }
    return $probe.Text
}

function Get-RemoteFile {
    param(
        [string]$Url,
        [string]$DestinationDir,
        [int]$MinBytes
    )

    if ($script:DownloadCache.ContainsKey($Url)) {
        return $script:DownloadCache[$Url]
    }

    $fileName = [IO.Path]::GetFileName(([uri]$Url).AbsolutePath)
    $destination = Join-Path $DestinationDir $fileName

    Write-Note "  Downloading $fileName ..."
    try {
        Invoke-WebRequest -Uri $Url -OutFile $destination -UseBasicParsing
    }
    catch {
        throw "Could not download '$fileName'. $($_.Exception.Message)"
    }

    if (!(Test-Path -LiteralPath $destination -PathType Leaf)) {
        throw "Download did not produce a file: $destination"
    }

    $length = (Get-Item -LiteralPath $destination).Length
    if ($length -lt $MinBytes) {
        throw "Downloaded file is unexpectedly small ($length bytes): $fileName"
    }

    Write-Note "  Received $fileName ($([math]::Round($length / 1MB, 1)) MB)"
    $script:DownloadCache[$Url] = $destination
    return $destination
}

function Get-ExtractedDirectory {
    param(
        [string]$ZipPath,
        [string]$CacheKey,
        [string]$DestinationDir
    )

    if ($script:ExtractCache.ContainsKey($CacheKey)) {
        return $script:ExtractCache[$CacheKey]
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $destination = Join-Path $DestinationDir ('unpacked-' + $CacheKey)

    Write-Note "  Extracting $([IO.Path]::GetFileName($ZipPath)) ..."
    try {
        [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $destination)
    }
    catch {
        throw "Could not extract '$([IO.Path]::GetFileName($ZipPath))'. $($_.Exception.Message)"
    }

    $script:ExtractCache[$CacheKey] = $destination
    return $destination
}

function Find-ArchiveFile {
    param(
        [string]$Directory,
        [string]$FileName
    )

    $foundFiles = @(Get-ChildItem -LiteralPath $Directory -Recurse -File -Filter $FileName -ErrorAction SilentlyContinue)
    if ($foundFiles.Count -eq 0) {
        throw "Required file '$FileName' was not found in the downloaded archive."
    }
    return $foundFiles[0].FullName
}

function Get-SidecarDlls {
    param([string]$ExePath)

    $directory = Split-Path -Parent $ExePath
    return @(Get-ChildItem -LiteralPath $directory -File -Filter '*.dll' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
}

function Restore-Backups {
    foreach ($name in $script:InstalledNames) {
        $target = Join-Path $BinDir $name
        $backup = $null
        foreach ($item in $script:BackupItems) {
            if ($item.Name -eq $name) {
                $backup = $item
                break
            }
        }

        try {
            if ($backup -and $backup.ExistedBefore -and (Test-Path -LiteralPath $backup.BackupPath -PathType Leaf)) {
                $restoreTemp = $target + '.restore-tmp-' + [guid]::NewGuid().ToString('N')
                Copy-Item -LiteralPath $backup.BackupPath -Destination $restoreTemp -Force
                Move-Item -LiteralPath $restoreTemp -Destination $target -Force
                Write-Note "  Restored $name"
            }
            elseif (Test-Path -LiteralPath $target -PathType Leaf) {
                Remove-Item -LiteralPath $target -Force
                Write-Note "  Removed new $name (there was no previous version)"
            }
        }
        catch {
            Write-Bad "  Could not restore $name automatically: $($_.Exception.Message)"
            if ($backup) {
                Write-WarningText "  A backup is available at: $($backup.BackupPath)"
            }
        }
    }
}

# ---------------------------------------------------------------------------
# MAIN
# ---------------------------------------------------------------------------
$exitCode = 1
$previousProgress = $ProgressPreference
$ProgressPreference = 'SilentlyContinue'

try {
    Write-Host '=================================================' -ForegroundColor Cyan
    Write-Host '     YOUTUBE DOWNLOADER - DEPENDENCY UPDATER' -ForegroundColor Cyan
    Write-Host '=================================================' -ForegroundColor Cyan

    foreach ($directory in @($BinDir, $BackupDir, $TempDir, $StageDir)) {
        if (!(Test-Path -LiteralPath $directory -PathType Container)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
    }

    Write-Heading 'Currently installed versions'
    foreach ($tool in $Tools) {
        $installedPath = Join-Path $BinDir $tool.Exe
        $installedVersion = Get-InstalledVersion -Path $installedPath -VersionArgs $tool.VersionArgs
        Write-Host ("  {0,-8} : {1}" -f $tool.Name, $installedVersion) -ForegroundColor Gray
    }
    Write-Note "Target versions: yt-dlp $($Versions.YtDlp) | FFmpeg/FFprobe $($Versions.FFmpeg) (Gyan essentials) | Node $($Versions.Node)"

    Write-Heading 'Downloading and validating new binaries'
    foreach ($tool in $Tools) {
        Write-Host "[$($tool.Name)]" -ForegroundColor Cyan

        $url = $Urls[$tool.UrlKey]
        $downloaded = Get-RemoteFile -Url $url -DestinationDir $TempDir -MinBytes $tool.MinBytes

        $exeSource = $downloaded
        $extraFiles = @()
        if ($tool.Kind -eq 'Zip') {
            $unpacked = Get-ExtractedDirectory -ZipPath $downloaded -CacheKey $tool.UrlKey -DestinationDir $TempDir
            $exeSource = Find-ArchiveFile -Directory $unpacked -FileName $tool.Exe
            if ($tool.IncludeDlls) {
                # Node normally ships a self-contained node.exe, but copy any
                # DLL placed beside it if a future release needs one.
                $extraFiles = @(Get-SidecarDlls -ExePath $exeSource)
            }
        }

        $stagedExe = Join-Path $StageDir $tool.Exe
        Copy-Item -LiteralPath $exeSource -Destination $stagedExe -Force

        $stagedFiles = @()
        $stagedFiles += $stagedExe
        foreach ($extra in $extraFiles) {
            $extraName = [IO.Path]::GetFileName($extra)
            Copy-Item -LiteralPath $extra -Destination (Join-Path $StageDir $extraName) -Force
            $stagedFiles += (Join-Path $StageDir $extraName)
        }
        $script:StagedByTool[$tool.Name] = $stagedFiles

        $probe = Invoke-VersionProbe -Path $stagedExe -Arguments $tool.VersionArgs
        if (!$probe.Success) {
            throw "Validation failed: $($tool.Exe) exited with code $($probe.ExitCode) when run with '$($tool.VersionArgs -join ' ')'. No files were replaced."
        }

        Write-Good "  $($tool.Exe) runs successfully: $($probe.Text)"
        if ($probe.Text -notlike "*$($tool.ExpectedVersion)*") {
            Write-WarningText "  Heads up: expected version $($tool.ExpectedVersion) was not found in that output."
        }
    }

    Write-Heading 'Backing up current binaries'
    foreach ($tool in $Tools) {
        $currentPath = Join-Path $BinDir $tool.Exe
        $backupPath = Join-Path $BackupDir $tool.Exe
        $existedBefore = (Test-Path -LiteralPath $currentPath -PathType Leaf)

        if ($existedBefore) {
            Copy-Item -LiteralPath $currentPath -Destination $backupPath -Force
            Write-Note "  Backed up $($tool.Exe)"
        }
        else {
            Write-Note "  No existing $($tool.Exe) to back up"
        }

        $script:BackupItems += [pscustomobject]@{
            Name          = $tool.Exe
            BackupPath    = $backupPath
            ExistedBefore = $existedBefore
        }
    }

    Write-Heading 'Installing new binaries'
    foreach ($tool in $Tools) {
        foreach ($source in $script:StagedByTool[$tool.Name]) {
            $name = [IO.Path]::GetFileName($source)
            $target = Join-Path $BinDir $name
            $installTemp = Join-Path $BinDir ($name + '.update-tmp-' + [guid]::NewGuid().ToString('N'))

            Copy-Item -LiteralPath $source -Destination $installTemp -Force
            Move-Item -LiteralPath $installTemp -Destination $target -Force

            if ($script:InstalledNames -notcontains $name) {
                $script:InstalledNames += $name
            }
            Write-Good "  Installed $name"
        }
    }

    Write-Heading 'Verifying installed binaries'
    foreach ($tool in $Tools) {
        $installedPath = Join-Path $BinDir $tool.Exe
        $probe = Invoke-VersionProbe -Path $installedPath -Arguments $tool.VersionArgs
        if (!$probe.Success) {
            throw "Post-install verification failed for $($tool.Exe) (exit code $($probe.ExitCode))."
        }
        $script:ToolStatus[$tool.Name] = 'Updated'
        Write-Good "  $($tool.Exe): $($probe.Text)"
    }

    Write-Host ''
    Write-Good 'All dependencies were updated successfully.'
    $exitCode = 0
}
catch {
    Write-Host ''
    Write-Bad "Update failed: $($_.Exception.Message)"
    Write-WarningText 'Attempting to restore the previous binaries from bin\update-backup ...'
    Restore-Backups

    foreach ($tool in $Tools) {
        if ($script:ToolStatus[$tool.Name] -ne 'Updated') {
            $script:ToolStatus[$tool.Name] = 'Failed'
        }
    }
    $exitCode = 1
}
finally {
    $ProgressPreference = $previousProgress
    if (Test-Path -LiteralPath $TempDir -PathType Container) {
        try {
            Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        catch {
            # Temporary files are non-critical; never mask the real result.
        }
    }
}

Write-Heading 'Summary'
foreach ($tool in $Tools) {
    $state = $script:ToolStatus[$tool.Name]
    $line = "  {0,-8} : {1}" -f $tool.Name, $state
    if ($state -eq 'Updated') {
        Write-Good $line
    }
    elseif ($state -eq 'Failed') {
        Write-Bad $line
    }
    else {
        Write-WarningText $line
    }
}

if ($exitCode -eq 0) {
    Write-Good "`nUpdate complete. The new executables are in $BinDir."
}
else {
    Write-WarningText "`nUpdate did not complete. Previous binaries were restored where possible."
}

exit $exitCode
