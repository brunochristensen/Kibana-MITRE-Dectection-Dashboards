#Requires -Version 5.1
<#
.SYNOPSIS
    Imports all MITRE ATT&CK detection dashboards into Kibana.

.DESCRIPTION
    Iterates every .ndjson file under the dashboards\ directory and posts each to
    the Kibana Saved Objects import API.  The master overview dashboard is imported
    last so its links resolve correctly.

.PARAMETER KibanaUrl
    Base URL of your Kibana instance.  Default: http://localhost:5601

.PARAMETER Username
    Kibana username for basic auth.  Omit if auth is not required.

.PARAMETER Password
    Kibana password for basic auth.  Omit if auth is not required.

.PARAMETER ApiKey
    Kibana API key (base64 encoded).  Takes precedence over Username/Password.

.PARAMETER Overwrite
    Pass -Overwrite to replace existing saved objects.  Default: $true

.EXAMPLE
    .\Import-KibanaDashboards.ps1 -KibanaUrl "http://kibana:5601" -Username elastic -Password changeme

.EXAMPLE
    .\Import-KibanaDashboards.ps1 -KibanaUrl "https://kibana.corp.local:5601" -ApiKey "base64encodedkey=="
#>

[CmdletBinding()]
param(
    [string]$KibanaUrl  = "http://localhost:5601",
    [string]$Username   = "",
    [string]$Password   = "",
    [string]$ApiKey     = "",
    [bool]$Overwrite    = $true
)

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Build-Headers {
    $h = @{
        "kbn-xsrf" = "true"
    }
    if ($ApiKey) {
        $h["Authorization"] = "ApiKey $ApiKey"
    } elseif ($Username) {
        $pair  = "${Username}:${Password}"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($pair)
        $b64   = [Convert]::ToBase64String($bytes)
        $h["Authorization"] = "Basic $b64"
    }
    return $h
}

function Import-NdjsonFile {
    param(
        [string]$FilePath,
        [hashtable]$Headers,
        [string]$BaseUrl,
        [bool]$Overwrite
    )

    $overwriteParam = if ($Overwrite) { "true" } else { "false" }
    $url = "$BaseUrl/api/saved_objects/_import?overwrite=$overwriteParam"

    # Build multipart/form-data body manually (compatible with PS 5.1)
    $boundary  = [System.Guid]::NewGuid().ToString("N")
    $fileName  = [System.IO.Path]::GetFileName($FilePath)
    $fileBytes = [System.IO.File]::ReadAllBytes($FilePath)

    $bodyParts = [System.Collections.Generic.List[byte]]::new()
    $preamble  = "--$boundary`r`nContent-Disposition: form-data; name=`"file`"; filename=`"$fileName`"`r`nContent-Type: application/ndjson`r`n`r`n"
    $bodyParts.AddRange([System.Text.Encoding]::UTF8.GetBytes($preamble))
    $bodyParts.AddRange($fileBytes)
    $epilogue = "`r`n--$boundary--`r`n"
    $bodyParts.AddRange([System.Text.Encoding]::UTF8.GetBytes($epilogue))

    $contentType = "multipart/form-data; boundary=$boundary"

    try {
        $response = Invoke-WebRequest `
            -Uri         $url `
            -Method      POST `
            -Headers     $Headers `
            -Body        $bodyParts.ToArray() `
            -ContentType $contentType `
            -UseBasicParsing `
            -ErrorAction Stop

        $result = $response.Content | ConvertFrom-Json
        if ($result.success) {
            return [PSCustomObject]@{ File=$fileName; Status="OK"; Imported=$result.successCount; Errors=0 }
        } else {
            $errCount = if ($result.errors) { $result.errors.Count } else { "?" }
            return [PSCustomObject]@{ File=$fileName; Status="PARTIAL"; Imported=$result.successCount; Errors=$errCount }
        }
    } catch {
        return [PSCustomObject]@{ File=$fileName; Status="ERROR"; Imported=0; Errors=$_.Exception.Message }
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

$scriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$dashboardDir = Join-Path $scriptDir "dashboards"
$masterFile   = Join-Path $dashboardDir "MITRE-ATTandCK-Master-Overview.ndjson"

if (-not (Test-Path $dashboardDir)) {
    Write-Error "Dashboard directory not found: $dashboardDir"
    exit 1
}

# Collect individual detection files (exclude the master overview)
$detectionFiles = Get-ChildItem -Path $dashboardDir -Recurse -Filter "*.ndjson" |
    Where-Object { $_.FullName -ne $masterFile } |
    Sort-Object FullName

$totalFiles = $detectionFiles.Count + (Test-Path $masterFile ? 1 : 0)
Write-Host ""
Write-Host "Kibana MITRE ATT&CK Dashboard Importer"
Write-Host "======================================="
Write-Host "Target : $KibanaUrl"
Write-Host "Files  : $totalFiles NDJSON files to import"
Write-Host "Overwrite: $Overwrite"
Write-Host ""

$headers = Build-Headers
$results = [System.Collections.Generic.List[object]]::new()
$counter = 0

foreach ($file in $detectionFiles) {
    $counter++
    $pct = [int](($counter / $totalFiles) * 100)
    Write-Progress -Activity "Importing dashboards" -Status "$counter / $totalFiles  ($($file.Name))" -PercentComplete $pct

    $r = Import-NdjsonFile -FilePath $file.FullName -Headers $headers -BaseUrl $KibanaUrl -Overwrite $Overwrite
    $results.Add($r)

    $icon = if ($r.Status -eq "OK") { "[OK]    " } elseif ($r.Status -eq "PARTIAL") { "[WARN]  " } else { "[FAIL]  " }
    Write-Host "$icon $($r.File)"
}

# Import master overview last
if (Test-Path $masterFile) {
    $counter++
    Write-Progress -Activity "Importing dashboards" -Status "$counter / $totalFiles  (Master Overview)" -PercentComplete 100
    $r = Import-NdjsonFile -FilePath $masterFile -Headers $headers -BaseUrl $KibanaUrl -Overwrite $Overwrite
    $results.Add($r)
    $icon = if ($r.Status -eq "OK") { "[OK]    " } elseif ($r.Status -eq "PARTIAL") { "[WARN]  " } else { "[FAIL]  " }
    Write-Host "$icon $($r.File)  <-- Master Overview"
}

Write-Progress -Activity "Importing dashboards" -Completed

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
$ok      = ($results | Where-Object Status -eq "OK").Count
$partial = ($results | Where-Object Status -eq "PARTIAL").Count
$failed  = ($results | Where-Object Status -eq "ERROR").Count

Write-Host ""
Write-Host "Import complete"
Write-Host "---------------"
Write-Host "  Succeeded : $ok"
Write-Host "  Partial   : $partial"
Write-Host "  Failed    : $failed"
Write-Host ""

if ($failed -gt 0 -or $partial -gt 0) {
    Write-Host "Files with issues:"
    $results | Where-Object { $_.Status -ne "OK" } | ForEach-Object {
        Write-Host "  [$($_.Status)] $($_.File) — $($_.Errors)"
    }
    Write-Host ""
}

Write-Host "Open Kibana at: $KibanaUrl/app/dashboards"
Write-Host "Master Overview ID: mitre-attack-master-overview"
