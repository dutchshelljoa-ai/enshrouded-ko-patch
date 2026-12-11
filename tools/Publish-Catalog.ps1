param(
    [Parameter(Mandatory=$true)][string]$CatalogVersion,
    [string]$Notes = '번역 사전 업데이트',
    [string]$Branch = 'main',
    [switch]$SkipPush
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.Web.Extensions

$repoRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$utf8NoBom = New-Object Text.UTF8Encoding($false)
$utf8Strict = New-Object Text.UTF8Encoding($false, $true)

function Get-BytesSha256Lower([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

$latestPath = [IO.Path]::Combine($repoRoot, 'latest.json')
if (![IO.File]::Exists($latestPath)) {
    throw 'latest.json이 없습니다. 먼저 tools\Build-Release.ps1을 실행해 저장소를 초기화하세요.'
}
$prevLatest = Get-Content -LiteralPath $latestPath -Raw -Encoding UTF8 | ConvertFrom-Json

$catPath = [IO.Path]::Combine($repoRoot, 'catalog\translations.json')
$catBytes = [IO.File]::ReadAllBytes($catPath)
$catText = $utf8Strict.GetString($catBytes).TrimStart([char]0xFEFF)
$js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$js.MaxJsonLength = 67108864
$js.RecursionLimit = 128
$catObj = $js.DeserializeObject($catText)
if ($catObj -isnot [System.Collections.IDictionary] -or [int]$catObj['schemaVersion'] -ne 1) {
    throw 'catalog/translations.json 스키마 검증 실패'
}
$minReuse = [double]$catObj['minimumReuseFraction']
if ($minReuse -lt 0.8 -or $minReuse -gt 1.0) { throw ('안전하지 않은 minimumReuseFraction: ' + $minReuse) }
$rowCount = $catObj['rows'].Count
if ($rowCount -le 0) { throw 'catalog/translations.json rows가 비어 있습니다.' }

$gzPath = [IO.Path]::Combine($repoRoot, 'catalog\translations.json.gz')
$msGz = New-Object IO.MemoryStream
$gzStream = New-Object IO.Compression.GZipStream($msGz, [IO.Compression.CompressionLevel]::Optimal, $true)
$gzStream.Write($catBytes, 0, $catBytes.Length)
$gzStream.Dispose()
$gzBytes = $msGz.ToArray()
$msGz.Dispose()
[IO.File]::WriteAllBytes($gzPath, $gzBytes)

$publishedUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$newLatest = [PSCustomObject]@{
    schemaVersion = 1
    catalogVersion = $CatalogVersion
    minEngineRevision = [int]$prevLatest.minEngineRevision
    recommendedCmdUrl = [string]$prevLatest.recommendedCmdUrl
    publishedUtc = $publishedUtc
    notes = $Notes
    catalog = [PSCustomObject]@{
        format = 'json-gzip'
        url = [string]$prevLatest.catalog.url
        size = $catBytes.LongLength
        sha256 = (Get-BytesSha256Lower $catBytes)
        compressedSize = $gzBytes.LongLength
        compressedSha256 = (Get-BytesSha256Lower $gzBytes)
        rowCount = $rowCount
        minimumReuseFraction = $minReuse
    }
}
[IO.File]::WriteAllText($latestPath, ($newLatest | ConvertTo-Json -Depth 10), $utf8NoBom)

$filesToStage = @('latest.json', 'catalog/translations.json', 'catalog/translations.json.gz')
if ((git -C $repoRoot status --porcelain -- catalog/lore-review-summary.json)) {
    $filesToStage += 'catalog/lore-review-summary.json'
}

& git -C $repoRoot add -- @filesToStage
if ($LASTEXITCODE -ne 0) { throw 'git add 실패' }
$diff = & git -C $repoRoot diff --cached --name-only
if (!$diff) {
    Write-Host '변경된 사전 파일이 없습니다.' Yellow
    exit 0
}
& git -C $repoRoot commit -m ("chore(catalog): update translations to " + $CatalogVersion)
if ($LASTEXITCODE -ne 0) { throw 'git commit 실패' }

if (!$SkipPush) {
    & git -C $repoRoot push origin $Branch
    if ($LASTEXITCODE -ne 0) { throw 'git push 실패' }
}

[PSCustomObject]@{
    status = 'PASS'
    catalogVersion = $CatalogVersion
    publishedUtc = $publishedUtc
    pushed = (!$SkipPush)
    sha256 = $newLatest.catalog.sha256
    compressedSize = $newLatest.catalog.compressedSize
    rowCount = $rowCount
} | ConvertTo-Json -Depth 6
