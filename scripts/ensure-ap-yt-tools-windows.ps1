# Downloads yt-dlp.exe + ffmpeg/ffprobe for Windows x64 into repo tools/win/ (not committed — large binaries).
# Used for local `func start` on Windows; dotnet build copies them to bin output tools\.
param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$OutDir = Join-Path $RepoRoot 'tools\win'
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$YtDlpPath = Join-Path $OutDir 'yt-dlp.exe'
$FfmpegPath = Join-Path $OutDir 'ffmpeg.exe'
$FfprobePath = Join-Path $OutDir 'ffprobe.exe'

function Ensure-File($url, $dest, $label) {
    if ((Test-Path -LiteralPath $dest) -and -not $Force) {
        Write-Host "OK (cached): $label"
        return
    }
    Write-Host "Download: $label"
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
}

Ensure-File 'https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp.exe' $YtDlpPath 'yt-dlp.exe'

if (-not (Test-Path -LiteralPath $FfmpegPath) -or $Force) {
    $workSuffix = [Guid]::NewGuid().ToString('N')
    $work = Join-Path ([IO.Path]::GetTempPath()) "ej-ffmpeg-win-$workSuffix"
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    try {
        $archive = Join-Path $work 'ffmpeg.zip'
        $ffUrl = 'https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip'
        Write-Host 'Download: ffmpeg win64 (BtbN gpl)'
        Invoke-WebRequest -Uri $ffUrl -OutFile $archive -UseBasicParsing

        $extractDir = Join-Path $work 'extract'
        Expand-Archive -LiteralPath $archive -DestinationPath $extractDir -Force

        $binDir = Get-ChildItem -Path $extractDir -Recurse -Directory -Filter 'bin' |
            Where-Object { Test-Path (Join-Path $_.FullName 'ffmpeg.exe') } |
            Select-Object -First 1
        if (-not $binDir) { throw 'ffmpeg bin folder not found after extract' }

        Copy-Item -LiteralPath (Join-Path $binDir.FullName 'ffmpeg.exe') -Destination $FfmpegPath -Force
        Copy-Item -LiteralPath (Join-Path $binDir.FullName 'ffprobe.exe') -Destination $FfprobePath -Force
        Write-Host 'OK: ffmpeg.exe + ffprobe.exe'
    }
    finally {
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