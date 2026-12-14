<#
.SYNOPSIS
  Step 2 dual-environment deploy skeleton for EventJoy.Api Azure Functions.

.DESCRIPTION
  Publishes EventJoy.Api (.NET 10 isolated worker) as a zip package to BOTH environments:
    - Test: eventjoy-apptest-api  (RG: eventjoy-apptest_group,  Region: West Europe,    URL: https://apitest.eventjoy.hu/api)
    - Prod: eventjoy-test-api     (RG: eventjoy-test-api_group, Region: Canada Central, URL: https://api.eventjoy.hu/api)

  Prerequisite:
    1. Run idempotent SQL migrations on BOTH databases (eventjoy-apptest + eventjoy-test):
       C:\Users\user\Projects\eventjoy-test\scripts\apply-ap-sql-dual-env.ps1
    2. Logged in with Azure CLI (`az login`) and correct subscription selected.
    3. Verify GitHub Actions parity (.github/workflows/deploy-test.yml on `test`, deploy-prod.yml on `main`).

.EXAMPLE
  # Dry run (builds & zips, prints az commands without deploying)
  .\scripts\publish-api-dual-env.ps1 -DryRun

.EXAMPLE
  # Deploy to Test only
  .\scripts\publish-api-dual-env.ps1 -Target Test

.EXAMPLE
  # Deploy to BOTH Test (West Europe) and Prod (Canada Central)
  .\scripts\publish-api-dual-env.ps1 -Target Both
#>
[CmdletBinding()]
param(
    [ValidateSet('Both', 'Test', 'Prod')]
    [string]$Target = 'Both',

    [switch]$DryRun,

    [switch]$SkipBuild
)

$ErrorActionPreference = 'Stop'

$RepoRoot   = Split-Path -Parent $PSScriptRoot
$PublishDir = Join-Path $RepoRoot 'artifacts\publish-dual-env'
$ZipPath    = Join-Path $RepoRoot 'artifacts\publish-dual-env.zip'

$Environments = @(
    [ordered]@{
        Key           = 'Test'
        FunctionApp   = 'eventjoy-apptest-api'
        ResourceGroup = 'eventjoy-apptest_group'
        Region        = 'West Europe'
        ApiUrl        = 'https://apitest.eventjoy.hu/api'
        SqlDatabase   = 'eventjoy-apptest'
        StorageAcct   = 'eventjoyappteststorage'
        GitBranch     = 'test'
    },
    [ordered]@{
        Key           = 'Prod'
        FunctionApp   = 'eventjoy-test-api'
        ResourceGroup = 'eventjoy-test-api_group'
        Region        = 'Canada Central'
        ApiUrl        = 'https://api.eventjoy.hu/api'
        SqlDatabase   = 'eventjoy-test'
        StorageAcct   = 'eventjoyteststorage'
        GitBranch     = 'main'
    }
)

$Selected = if ($Target -eq 'Both') { $Environments } else { $Environments | Where-Object { $_.Key -eq $Target } }

function Set-ApYtToolsExecutable {
    param(
        [string]$ResourceGroup,
        [string]$FunctionApp
    )
    $raw = $null
    try {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $raw = az functionapp deployment list-publishing-credentials -g $ResourceGroup -n $FunctionApp -o json 2>$null
        $ErrorActionPreference = $prevEap
    }
    catch {
        $raw = $null
    }
    if (-not $raw -or $raw -match 'ERROR|NotSupported|Flex Consumption') {
        Write-Host "     [warn] Kudu chmod skipped for $FunctionApp (Flex plan or no publish profile)" -ForegroundColor Yellow
        return
    }
    $creds = $raw | ConvertFrom-Json
    $pair = '{0}:{1}' -f $creds.publishingUserName, $creds.publishingPassword
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pair))
    $uri = "https://$FunctionApp.scm.azurewebsites.net/api/command"
    $body = (@{
            command = 'chmod +x tools/yt-dlp tools/ffmpeg tools/ffprobe 2>/dev/null; ls -la tools || true'
            dir     = '/home/site/wwwroot'
        } | ConvertTo-Json -Compress)
    try {
        Invoke-RestMethod -Uri $uri -Method Post -Headers @{ Authorization = "Basic $b64" } -ContentType 'application/json' -Body $body | Out-Null
        Write-Host '     chmod +x tools/yt-dlp tools/ffmpeg (Kudu)' -ForegroundColor DarkGray
    }
    catch {
        Write-Host "     [warn] Kudu chmod failed for ${FunctionApp}: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

Push-Location $RepoRoot
try {
    if (-not $SkipBuild) {
        Write-Host '=== 0. AP YouTube tools (yt-dlp + ffmpeg, Linux x64) ===' -ForegroundColor Cyan
        & (Join-Path $PSScriptRoot 'ensure-ap-yt-tools-linux.ps1')

        Write-Host '=== 1. dotnet publish (Release) ===' -ForegroundColor Cyan
        if (Test-Path $PublishDir) { Remove-Item $PublishDir -Recurse -Force }
        if (Test-Path $ZipPath)    { Remove-Item $ZipPath -Force }
        New-Item -ItemType Directory -Path $PublishDir -Force | Out-Null

        dotnet publish --configuration Release --output $PublishDir
        if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }

        Write-Host '=== 2. Create deployment zip (forward slashes for Kudu/Linux) ===' -ForegroundColor Cyan
        if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
        # Compress-Archive uses '\' in entry names; zip deploy on Linux requires '.azurefunctions/' at package root.
        $tar = Get-Command tar -ErrorAction SilentlyContinue
        if ($tar) {
            Push-Location $PublishDir
            try {
                & tar -acf $ZipPath .
                if ($LASTEXITCODE -ne 0) { throw "tar failed (exit $LASTEXITCODE)" }
            }
            finally {
                Pop-Location
            }
        }
        else {
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::Open($ZipPath, [System.IO.Compression.ZipArchiveMode]::Create)
            try {
                Get-ChildItem -Path $PublishDir -Recurse -Force | ForEach-Object {
                    $rel = $_.FullName.Substring($PublishDir.Length).TrimStart('\', '/')
                    if ([string]::IsNullOrEmpty($rel)) { return }
                    $entryName = $rel.Replace('\', '/')
                    if ($_.PSIsContainer) {
                        if (-not $entryName.EndsWith('/')) { $entryName += '/' }
                        [void][System.IO.Compression.ZipFileExtensions]::CreateEntry($zip, $entryName)
                    }
                    else {
                        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $_.FullName, $entryName) | Out-Null
                    }
                }
            }
            finally {
                $zip.Dispose()
            }
        }
        Write-Host "Package ready: $ZipPath" -ForegroundColor Green
    }
    elseif (-not (Test-Path $ZipPath)) {
        throw "SkipBuild specified, but zip not found: $ZipPath"
    }

    Write-Host '=== 3. Deploy to Azure Functions ===' -ForegroundColor Cyan
    foreach ($envCfg in $Selected) {
        $label = "$($envCfg.Key): $($envCfg.FunctionApp) [$($envCfg.Region)] (RG: $($envCfg.ResourceGroup))"
        Write-Host "  -> $label" -ForegroundColor Yellow

        if ($DryRun) {
            Write-Host "     [DryRun] az functionapp deployment source config-zip -g `"$($envCfg.ResourceGroup)`" -n `"$($envCfg.FunctionApp)`" --src `"$ZipPath`""
            continue
        }

        az functionapp deployment source config-zip `
            -g $envCfg.ResourceGroup `
            -n $envCfg.FunctionApp `
            --src $ZipPath

        if ($LASTEXITCODE -ne 0) {
            throw "Deploy failed for $($envCfg.FunctionApp) (exit $LASTEXITCODE)"
        }

        Set-ApYtToolsExecutable -ResourceGroup $envCfg.ResourceGroup -FunctionApp $envCfg.FunctionApp

        Write-Host "     Deployed: $($envCfg.ApiUrl)" -ForegroundColor Green
    }

    Write-Host 'Done.' -ForegroundColor Green
}
finally {
    Pop-Location
}
