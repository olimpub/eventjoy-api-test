# Downloads yt-dlp + static ffmpeg for Linux x64 into repo tools/linux/ (not committed — large binaries).
# Used by publish-api-dual-env.ps1 before zip deploy to Azure Functions (Linux).
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$OutDir = Join-Path $RepoRoot 'tools\linux'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$YtDlpPath = Join-Path $OutDir 'yt-dlp'
$FfmpegPath = Join-Path $OutDir 'ffmpeg'
$FfprobePath = Join-Path $OutDir 'ffprobe'

function Ensure-File($url, $dest, $label) {
    if ((Test-Path -LiteralPath $dest) -and -not $Force) {
        Write-Host "OK (cached): $label"
        return
    }
    Write-Host "Download: $label"
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
}

Ensure-File 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_linux' $YtDlpPath 'yt-dlp_linux'

if (-not (Test-Path -LiteralPath $FfmpegPath) -or $Force) {
    $tar = Get-Command tar -ErrorAction SilentlyContinue
    if (-not $tar) { throw 'tar required to extract static ffmpeg (Windows 10+ tar or Git for Windows).' }

    $work = Join-Path ([IO.Path]::GetTempPath()) "ej-ffmpeg-$(New-Guid).n"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        $archive = Join-Path $work 'ffmpeg.tar.xz'
        $ffUrl = 'https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-amd64-static.tar.xz'
        Write-Host 'Download: ffmpeg static (amd64)'
        Invoke-WebRequest -Uri $ffUrl -OutFile $archive -UseBasicParsing

        Push-Location $work
        & tar -xf $archive
        if ($LASTEXITCODE -ne 0) { throw "tar extract failed ($LASTEXITCODE)" }

        $binDir = Get-ChildItem -Directory -Filter 'ffmpeg-*-amd64-static' | Select-Object -First 1
        if (-not $binDir) { throw 'ffmpeg static folder not found after extract' }

        Copy-Item -LiteralPath (Join-Path $binDir.FullName 'ffmpeg') -Destination $FfmpegPath -Force
        Copy-Item -LiteralPath (Join-Path $binDir.FullName 'ffprobe') -Destination $FfprobePath -Force
        Write-Host 'OK: ffmpeg + ffprobe'
    }
    finally {
        Pop-Location -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
else {
    Write-Host 'OK (cached): ffmpeg'
}

foreach ($p in @($YtDlpPath, $FfmpegPath, $FfprobePath)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "Missing $p" }
}

Write-Host "AP YouTube tools ready in $OutDir" -ForegroundColor Green