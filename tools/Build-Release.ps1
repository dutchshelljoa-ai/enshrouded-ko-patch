param(
    [Parameter(Mandatory=$true)][string]$RepoOwner,
    [string]$RepoName = 'enshrouded-ko-patch',
    [string]$Branch = 'main',
    [string]$CatalogVersion = '2026.12.16-r10',
    [string]$Notes = 'Steam 빌드 27410447 대응 및 부분 핫픽스 시 전체 무결성 검사 없이 리소스 원본 즉시 복구 지원 + 번역 3,598건 포함',
    [string]$OutputCmdPath = '',
    [string]$MirrorCmdPath = ''
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Web.Extensions

$repoRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$utf8NoBom = New-Object Text.UTF8Encoding($false)
$utf8Strict = New-Object Text.UTF8Encoding($false, $true)

function Get-FileSha256Lower([string]$Path) {
    $fs = [IO.File]::OpenRead($Path)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose(); $fs.Dispose() }
}
function Get-BytesSha256Lower([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}
function Wrap-Base64([byte[]]$Bytes, [int]$Width = 128) {
    $b64 = [Convert]::ToBase64String($Bytes)
    $sb = New-Object Text.StringBuilder
    for ($i = 0; $i -lt $b64.Length; $i += $Width) {
        $len = [Math]::Min($Width, $b64.Length - $i)
        if ($sb.Length -gt 0) { [void]$sb.Append("`r`n") }
        [void]$sb.Append($b64.Substring($i, $len))
    }
    return $sb.ToString()
}
function FileMeta([string]$Dir, [string]$Name) {
    $p = [IO.Path]::Combine($Dir, $Name)
    $fi = Get-Item -LiteralPath $p -Force
    return [PSCustomObject]@{ name=$Name; size=[long]$fi.Length; sha256=(Get-FileSha256Lower $p) }
}

# 1. Validate catalog/translations.json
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
$catSha = Get-BytesSha256Lower $catBytes
$catSize = $catBytes.LongLength

# 2. Compress catalog/translations.json -> catalog/translations.json.gz
$gzPath = [IO.Path]::Combine($repoRoot, 'catalog\translations.json.gz')
$msGz = New-Object IO.MemoryStream
$gzStream = New-Object IO.Compression.GZipStream($msGz, [IO.Compression.CompressionLevel]::Optimal, $true)
$gzStream.Write($catBytes, 0, $catBytes.Length)
$gzStream.Dispose()
$gzBytes = $msGz.ToArray()
$msGz.Dispose()
[IO.File]::WriteAllBytes($gzPath, $gzBytes)
$gzSha = Get-BytesSha256Lower $gzBytes
$gzSize = $gzBytes.LongLength

# 3. Write latest.json
$publishedUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$rawBase = "https://raw.githubusercontent.com/$RepoOwner/$RepoName/$Branch"
$latestObj = [PSCustomObject]@{
    schemaVersion = 1
    catalogVersion = $CatalogVersion
    minEngineRevision = 10
    recommendedCmdUrl = "https://github.com/$RepoOwner/$RepoName/releases/latest"
    publishedUtc = $publishedUtc
    notes = $Notes
    catalog = [PSCustomObject]@{
        format = 'json-gzip'
        url = "$rawBase/catalog/translations.json.gz"
        size = $catSize
        sha256 = $catSha
        compressedSize = $gzSize
        compressedSha256 = $gzSha
        rowCount = $rowCount
        minimumReuseFraction = $minReuse
    }
}
$latestPath = [IO.Path]::Combine($repoRoot, 'latest.json')
[IO.File]::WriteAllText($latestPath, ($latestObj | ConvertTo-Json -Depth 10), $utf8NoBom)

# 4. Stage package files
$workDir = [IO.Path]::Combine($repoRoot, '.work\build-' + [Guid]::NewGuid().ToString('N'))
$stageDir = [IO.Path]::Combine($workDir, 'stage')
$dataDir = [IO.Path]::Combine($stageDir, 'data')
[void][IO.Directory]::CreateDirectory($dataDir)

try {
    $copies = @(
        @{ src='src\engine.cs'; dst='data\engine.cs' },
        @{ src='src\manage.ps1'; dst='data\manage.ps1' },
        @{ src='src\steam-repair.ps1'; dst='data\steam-repair.ps1' },
        @{ src='src\legacy-manifests.json'; dst='data\legacy-manifests.json' },
        @{ src='catalog\translations.json'; dst='data\translations.json' },
        @{ src='catalog\lore-review-summary.json'; dst='data\lore-review-summary.json' },
        @{ src='vendor\libzstd.dll'; dst='data\libzstd.dll' },
        @{ src='src\KFC-PARSER-LICENSE.txt'; dst='data\KFC-PARSER-LICENSE.txt' },
        @{ src='src\ZSTANDARD-LICENSE.txt'; dst='data\ZSTANDARD-LICENSE.txt' },
        @{ src='src\THIRD_PARTY_NOTICES.txt'; dst='data\THIRD_PARTY_NOTICES.txt' },
        @{ src='src\readme-pack.txt'; dst='읽어주세요.txt' }
    )
    foreach ($c in $copies) {
        [IO.File]::Copy([IO.Path]::Combine($repoRoot, $c.src), [IO.Path]::Combine($stageDir, $c.dst), $true)
    }

    $manifestObj = [PSCustomObject]@{
        schemaVersion = 1
        title = 'Enshrouded Korean adaptive patch'
        installerRevision = 10
        packageIdentity = 'Enshrouded_KO_R10'
        engineFile = 'engine.cs'
        catalogFile = 'translations.json'
        nativeDllFile = 'libzstd.dll'
        files = @(
            (FileMeta $dataDir 'engine.cs'),
            (FileMeta $dataDir 'translations.json'),
            (FileMeta $dataDir 'libzstd.dll')
        )
        supportFiles = @(
            (FileMeta $dataDir 'legacy-manifests.json'),
            (FileMeta $dataDir 'steam-repair.ps1')
        )
        launcherFiles = @(
            (FileMeta $dataDir 'manage.ps1')
        )
        update = [PSCustomObject]@{
            catalogVersion = $CatalogVersion
            publishedUtc = $publishedUtc
            latestUrl = "$rawBase/latest.json"
            allowedUrlPrefixes = @(
                "https://raw.githubusercontent.com/$RepoOwner/$RepoName/",
                "https://github.com/$RepoOwner/$RepoName/releases/"
            )
            maxLatestBytes = 1048576
            maxCompressedBytes = 16777216
            maxCatalogBytes = 67108864
        }
    }
    [IO.File]::WriteAllText([IO.Path]::Combine($dataDir, 'manifest.json'), ($manifestObj | ConvertTo-Json -Depth 12), $utf8NoBom)

    # 5. Create payload ZIP
    $zipPath = [IO.Path]::Combine($workDir, 'payload.zip')
    [IO.Compression.ZipFile]::CreateFromDirectory($stageDir, $zipPath, [IO.Compression.CompressionLevel]::Optimal, $false)
    $payloadBytes = [IO.File]::ReadAllBytes($zipPath)
    $payloadHashUpper = (Get-BytesSha256Lower $payloadBytes).ToUpperInvariant()

    # 6. Prepare bootstrap & inline launcher
    $bootPath = [IO.Path]::Combine($repoRoot, 'src\bootstrap.ps1')
    $bootBytes = $utf8NoBom.GetBytes([IO.File]::ReadAllText($bootPath, $utf8Strict).TrimStart([char]0xFEFF))
    $bootHashUpper = (Get-BytesSha256Lower $bootBytes).ToUpperInvariant()

    $inlineScript = @"

`$ErrorActionPreference='Stop'
try {
    `$utf8=[Text.UTF8Encoding]::new(`$false)
    try { [Console]::OutputEncoding=`$utf8 } catch [IO.IOException] { }
    `$OutputEncoding=`$utf8
    `$batch=[IO.File]::ReadAllText(`$env:ENSKO_R8_SELF,[Text.Encoding]::ASCII)
    function Read-R8Block([string]`$Name) {
        `$pattern='(?m)^:' + `$Name + '_BEGIN\r?\n([A-Za-z0-9+/=\r\n]+)\r?\n:' + `$Name + '_END\r?`$'
        `$entry=[regex]::Match(`$batch,`$pattern)
        if (!`$entry.Success) { throw 'CMD 내장 데이터가 손상되었습니다.' }
        return ,([Convert]::FromBase64String(`$entry.Groups[1].Value))
    }
    `$scriptBytes=Read-R8Block 'R8_BOOTSTRAP'
    `$sha=[Security.Cryptography.SHA256]::Create()
    try { `$digest=[BitConverter]::ToString(`$sha.ComputeHash(`$scriptBytes)).Replace('-','') }
    finally { `$sha.Dispose() }
    if (`$digest -cne '$bootHashUpper') { throw 'CMD 실행 스크립트가 손상되었습니다.' }
    & ([ScriptBlock]::Create(`$utf8.GetString(`$scriptBytes))) -PayloadHash '$payloadHashUpper'
    exit `$LASTEXITCODE
} catch {
    Write-Host ('실행 오류. ' + `$_.Exception.Message) -ForegroundColor Red
    exit 1
}
"@
    $inlineB64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($inlineScript))
    $bootB64 = Wrap-Base64 $bootBytes 128
    $payloadB64 = Wrap-Base64 $payloadBytes 128

    $tpl = [IO.File]::ReadAllText([IO.Path]::Combine($repoRoot, 'src\template.cmd'), [Text.Encoding]::ASCII)
    $cmdText = $tpl.Replace('__INLINE_PS_B64__', $inlineB64).Replace('__BOOTSTRAP_B64__', $bootB64).Replace('__PAYLOAD_B64__', $payloadB64)
    $cmdText = $cmdText -replace "`r?`n", "`r`n"
    foreach ($ch in $cmdText.ToCharArray()) {
        if ([int]$ch -gt 127) { throw ('생성된 CMD에 비-ASCII 문자가 포함되었습니다: ' + [int]$ch) }
    }

    if ([string]::IsNullOrWhiteSpace($OutputCmdPath)) {
        $OutputCmdPath = [IO.Path]::Combine($repoRoot, 'dist\Enshrouded_KO.cmd')
    } else {
        $OutputCmdPath = [IO.Path]::GetFullPath($OutputCmdPath)
    }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $OutputCmdPath))
    [IO.File]::WriteAllText($OutputCmdPath, $cmdText, [Text.Encoding]::ASCII)

    if (![string]::IsNullOrWhiteSpace($MirrorCmdPath)) {
        $mirrorFull = [IO.Path]::GetFullPath($MirrorCmdPath)
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $mirrorFull))
        [IO.File]::Copy($OutputCmdPath, $mirrorFull, $true)
    }

    [PSCustomObject]@{
        status = 'PASS'
        repo = "$RepoOwner/$RepoName"
        catalogVersion = $CatalogVersion
        publishedUtc = $publishedUtc
        cmdPath = $OutputCmdPath
        cmdSize = (Get-Item -LiteralPath $OutputCmdPath).Length
        payloadZipSize = $payloadBytes.LongLength
        catalogSize = $catSize
        catalogSha256 = $catSha
        compressedCatalogSize = $gzSize
        compressedCatalogSha256 = $gzSha
        rowCount = $rowCount
    } | ConvertTo-Json -Depth 6
} finally {
    if ([IO.Directory]::Exists($workDir)) {
        Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
