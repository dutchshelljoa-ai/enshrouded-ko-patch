param([string]$PayloadHash)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Assert-NoReparse([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    while ($null -ne $item) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw ('링크 경로는 사용할 수 없습니다: ' + $item.FullName)
        }
        $item = $item.Parent
    }
}

function Open-R8Payload {
    $payload = Read-R8Block 'R8_PAYLOAD'
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($payload)).Replace('-', '') }
    finally { $sha.Dispose() }
    if ($hash -cne $PayloadHash) { throw 'CMD 내장 패치의 무결성 검사에 실패했습니다.' }
    return ,$payload
}

$action = $env:ENSKO_R8_ACTION
$offline = ($env:ENSKO_R8_OFFLINE -eq '1')
if (!$action) {
    Write-Host ''
    Write-Host 'Enshrouded 한국어 동적 자동 패치 (R10)' -ForegroundColor Cyan
    Write-Host 'Steam 게임 업데이트와 온라인 최신 번역 사전에 자동 대응합니다.'
    Write-Host '게임을 종료한 뒤 원하는 작업을 선택하세요.'
    Write-Host ''
    Write-Host '  1. 패치 설치 / 업데이트 (최신 번역 확인 후 현재 빌드에 적용)'
    Write-Host '  2. 원본 복구 (설치 전 원본으로 되돌리기)'
    Write-Host '  3. 오프라인 설치 (인터넷 없이 내장 번역으로 적용)'
    Write-Host '  Q. 종료'
    do {
        $choice = Read-Host '선택'
        if ($choice -ieq 'q') { exit 0 }
    } until ($choice -eq '1' -or $choice -eq '2' -or $choice -eq '3')
    if ($choice -eq '1') { $action = 'Install' }
    elseif ($choice -eq '2') { $action = 'Restore' }
    else { $action = 'Install'; $offline = $true }
}

$session = $null
$exitCode = 1
try {
    if ($action -cne 'Locate') { Write-Host 'R10 내장 엔진과 패키지를 확인합니다.' }
    $payload = Open-R8Payload
    if ($action -ceq 'Export') {
        $exportPath = [IO.Path]::GetFullPath($env:ENSKO_R8_EXPORT)
        [void][IO.Directory]::CreateDirectory($exportPath)
        Assert-NoReparse $exportPath
        $exports = @{
            'Enshrouded_KO_R10_Source.zip' = $payload
            'R10-CmdBootstrap.ps1' = (Read-R8Block 'R8_BOOTSTRAP')
        }
        foreach ($name in $exports.Keys) {
            $stream = [IO.File]::Open((Join-Path $exportPath $name), 'CreateNew', 'Write', 'None')
            try { $stream.Write($exports[$name], 0, $exports[$name].Length) }
            finally { $stream.Dispose() }
        }
        Write-Host '소스와 라이선스 내보내기 완료.'
        exit 0
    }

    if ($action -cnotin @('Install', 'Restore', 'Locate')) { throw '지원하지 않는 작업입니다.' }
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    Assert-NoReparse $temp
    $name = 'Enshrouded-KO-R10-' + [Guid]::NewGuid().ToString('N')
    $session = [IO.Path]::GetFullPath((Join-Path $temp $name))
    if (!$session.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $session)) {
        $session = $null
        throw 'R10 임시 폴더 경로가 올바르지 않습니다.'
    }
    [void][IO.Directory]::CreateDirectory($session)
    $zip = Join-Path $session 'r10.zip'
    [IO.File]::WriteAllBytes($zip, $payload)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $bundle = Join-Path $session 'package'
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $bundle)
    $options = @{ Mode = $action }
    if ($offline) { $options.Offline = $true }
    if ($env:ENSKO_R8_LATEST_URL) { $options.LatestUrl = $env:ENSKO_R8_LATEST_URL }
    if ($env:ENSKO_R8_GAME) { $options.GameDirectory = $env:ENSKO_R8_GAME }
    if ($env:ENSKO_R8_MANIFEST) { $options.SteamManifestPath = $env:ENSKO_R8_MANIFEST }
    if ($env:ENSKO_R8_TEST) { $options.TestOnly = $true }
    if ($env:ENSKO_R8_NO_ELEVATION) { $options.NoElevation = $true }
    & (Join-Path $bundle 'data\manage.ps1') @options
    $exitCode = $LASTEXITCODE
}
catch {
    Write-Host ('작업을 완료하지 못했습니다. ' + $_.Exception.Message) -ForegroundColor Red
}
finally {
    if ($session -and (Test-Path -LiteralPath $session)) {
        try {
            Assert-NoReparse $session
            Remove-Item -LiteralPath $session -Recurse -Force
        }
        catch { Write-Host ('임시 파일을 정리하지 못했습니다: ' + $session) -ForegroundColor Yellow }
    }
}
exit $exitCode
