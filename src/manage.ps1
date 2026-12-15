param(
    [ValidateSet('Install','Restore','Locate')][string]$Mode = 'Install',
    [string]$GameDirectory,
    [string]$SteamManifestPath,
    [switch]$Offline,
    [string]$LatestUrl,
    [switch]$TestOnly,
    [switch]$NoElevation,
    [switch]$ElevatedChild,
    [string]$ResultFile
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:FileProgressCache = @{}
Set-StrictMode -Version 2.0
$script:PackageRoot = [IO.Path]::GetFullPath((Split-Path -Parent $PSScriptRoot))
$script:DataRoot = [IO.Path]::Combine($script:PackageRoot,'data')
$script:ManifestPath = [IO.Path]::Combine($script:DataRoot,'manifest.json')
$script:BackupName = '_Enshrouded_KO_Adaptive'
$script:IndexNames = @('enshrouded.kfc','enshrouded.kfc_resources')
$script:Utf8Bom = New-Object Text.UTF8Encoding($true)
$script:Utf8NoBom = New-Object Text.UTF8Encoding($false)
$script:Utf8Strict = New-Object Text.UTF8Encoding($false,$true)
$script:ResultState = 'before_apply'
$script:CurrentStep = 0
$script:DetectedDirectory = ''
$script:DetectedBackup = ''
$script:ExitCode = 0
$script:InstallerRevision = 10
$script:EngineUpdateRequired = $false
$script:RecommendedCmdUrl = ''

function Optional($Object, [string]$Name, $Default = $null) {
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}
function Say([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray) {
    if ($Mode -ne 'Locate' -and !$ElevatedChild) { Write-Host $Message -ForegroundColor $Color }
}
function Start-Step([int]$Number, [string]$Title, [string]$Detail = '') {
    $script:CurrentStep = $Number
    Say ''
    Say ('  [{0}/6] {1}' -f $Number, $Title) Cyan
    if ($Detail) { Say ('        ' + $Detail) }
}
function Complete-Step([string]$Message) { Say ('        완료 - ' + $Message) Green }
function Show-FileProgress([string]$Activity, [int]$Completed, [int]$Total, [string]$Name = '') {
    if ($Mode -eq 'Locate' -or $ElevatedChild -or $Total -le 0 -or $Completed -le 0) { return }
    $done=[Math]::Min($Completed,$Total)
    $percent=[int][Math]::Floor(100.0*$done/$Total)
    if ($script:FileProgressCache.ContainsKey($Activity) -and [int]$script:FileProgressCache[$Activity] -eq $percent) { return }
    $script:FileProgressCache[$Activity]=$percent
    $filled=[int][Math]::Floor($percent/5.0)
    $bar=('#' * $filled).PadRight(20,'-')
    $line='        [{0}] {1,3}% ({2}/{3}) {4}' -f $bar,$percent,$done,$Total,$Activity
    if ($Name) { $line+=' | '+$Name }
    $color=if($percent -eq 100){[ConsoleColor]::Green}else{[ConsoleColor]::Gray}
    Say $line $color
}
function Clear-FileProgress([string]$Activity) {
    if ($script:FileProgressCache.ContainsKey($Activity)) { [void]$script:FileProgressCache.Remove($Activity) }
}

function Get-Sha256([string]$Path) {
    $stream = $null
    $algorithm = $null
    try {
        $stream = [IO.File]::OpenRead($Path)
        $algorithm = [Security.Cryptography.SHA256]::Create()
        $bytes = $algorithm.ComputeHash($stream)
        return [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
    } finally {
        if ($null -ne $algorithm) { $algorithm.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
    }
}
function Get-BytesSha256([byte[]]$Bytes) {
    $algorithm = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($algorithm.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant() }
    finally { $algorithm.Dispose() }
}
function Hash-Text([string]$Text) {
    return (Get-BytesSha256 ($script:Utf8NoBom.GetBytes($Text)))
}
function FullPath([string]$Value) {
    if ([string]::IsNullOrWhiteSpace($Value)) { throw '경로가 비어 있습니다.' }
    $p = [IO.Path]::GetFullPath($Value)
    if ($p -notmatch '^[A-Za-z]:\\' -or $p.Contains('"')) { throw '로컬 드라이브의 정상 경로만 지원합니다.' }
    return $p.TrimEnd('\')
}
function Assert-NoLink([string]$Value) {
    $p = FullPath $Value
    while ($p) {
        $item = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($item -and (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) { throw ('심볼릭 링크/정션 경로는 지원하지 않습니다: ' + $p) }
        $parent = [IO.Directory]::GetParent($p)
        if ($null -eq $parent) { break }
        $p = $parent.FullName
    }
}
function ChildPath([string]$Directory, [string]$Name, [string[]]$Allowed) {
    if ($Allowed -cnotcontains $Name -or [IO.Path]::GetFileName($Name) -cne $Name) { throw ('허용되지 않은 파일 이름: ' + $Name) }
    $base = FullPath $Directory
    $target = FullPath (Join-Path $base $Name)
    if (!$target.StartsWith($base + '\', [StringComparison]::OrdinalIgnoreCase)) { throw '대상 경로가 폴더 밖을 가리킵니다.' }
    Assert-NoLink $target
    return $target
}
function FileRecord([string]$Directory, [string]$Name, [string[]]$Allowed) {
    $file = ChildPath $Directory $Name $Allowed
    $item = Get-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    if (!$item) { return [PSCustomObject]@{ name=$Name; existed=$false; size=$null; sha256=$null } }
    if ($item.PSIsContainer) { throw ('파일 자리에 폴더가 있습니다: ' + $file) }
    $digest = Get-Sha256 $file
    $after = Get-Item -LiteralPath $file -Force
    if ($item.Length -ne $after.Length -or $item.LastWriteTimeUtc -ne $after.LastWriteTimeUtc) { throw ('검사 도중 파일이 변경되었습니다: ' + $file) }
    return [PSCustomObject]@{ name=$Name; existed=$true; size=[long]$after.Length; sha256=$digest }
}
function SameRecord($Actual, $Expected) {
    if ([bool]$Actual.existed -ne [bool]$Expected.existed) { return $false }
    return !$Actual.existed -or ($Actual.size -eq $Expected.size -and $Actual.sha256 -ceq $Expected.sha256)
}
function ExpectedRecord($Row) { return [PSCustomObject]@{ name=$Row.name; existed=$true; size=[long]$Row.size; sha256=([string]$Row.sha256).ToLowerInvariant() } }
function Assert-GameStopped {
    if (@(Get-Process -Name 'enshrouded' -ErrorAction SilentlyContinue).Count -gt 0) { throw 'Enshrouded를 완전히 종료한 뒤 다시 실행하세요.' }
}
function Assert-NoConflictingLoader([string]$Directory) {
    foreach ($name in @('dinput8.dll','winhttp.dll','version.dll','dxgi.dll','dsound.dll','winmm.dll')) {
        $p = ChildPath $Directory $name @($name)
        if (Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue) { throw ('기존 외부 로더가 발견되었습니다. 해당 모드를 먼저 해제하세요: ' + $name) }
    }
    $mods = FullPath (Join-Path $Directory 'mods'); Assert-NoLink $mods
    if ((Test-Path -LiteralPath $mods) -and @(Get-ChildItem -LiteralPath $mods -Force).Count -gt 0) { throw '비어 있지 않은 mods 폴더가 있습니다. 기존 모드를 먼저 해제하세요.' }
}
function AcfValue([string]$Text, [string]$Key) {
    $match = [regex]::Match($Text, '"' + [regex]::Escape($Key) + '"\s*"([^"\r\n]*)"', 'IgnoreCase')
    if (!$match.Success) { throw ('Steam 설치 정보에 항목이 없습니다: ' + $Key) }
    return $match.Groups[1].Value
}
function Candidate([string]$AcfPath, [string]$ExplicitDirectory = '') {
    $acf = FullPath $AcfPath; Assert-NoLink $acf
    $text = Get-Content -LiteralPath $acf -Raw -Encoding UTF8
    if ((AcfValue $text 'appid') -cne '1203620') { throw 'Enshrouded의 Steam 설치 정보가 아닙니다.' }
    $build = AcfValue $text 'buildid'
    if ($build -cnotmatch '^[0-9]+$') { throw ('Steam 빌드 번호 형식이 올바르지 않습니다: ' + $build) }
    $targetMatch = [regex]::Match($text, '"TargetBuildID"\s+"([0-9]+)"')
    $target = if ($targetMatch.Success) { $targetMatch.Groups[1].Value } else { '0' }
    $flags = AcfValue $text 'StateFlags'
    $pausedUpdate = ($flags -ceq '516')
    $busyMessage = 'Steam이 게임을 업데이트/설치/검사 중입니다. 완전히 끝난 뒤 다시 실행하세요.'
    if ($flags -cne '4' -and !$pausedUpdate) { throw $busyMessage }
    if ($pausedUpdate) {
        if (($target -cne '0' -and $target -cne $build) -or (AcfValue $text 'StagingSize') -cne '0' -or
            (AcfValue $text 'BytesToDownload') -cne (AcfValue $text 'BytesDownloaded') -or
            (AcfValue $text 'BytesToStage') -cne (AcfValue $text 'BytesStaged')) { throw $busyMessage }
        $steamApps = Split-Path -Parent $acf
        foreach ($folder in @('downloading','staging','temp')) {
            if (Test-Path -LiteralPath (Join-Path $steamApps ($folder + '\1203620'))) { throw $busyMessage }
        }
    }
    $install = AcfValue $text 'installdir'
    if ($install -match '[\\/:]' -or $install -eq '.' -or $install -eq '..') { throw 'Steam 설치 폴더 이름이 올바르지 않습니다.' }
    $directory = if ($ExplicitDirectory) { FullPath $ExplicitDirectory } else { FullPath (Join-Path (Split-Path -Parent $acf) ('common\' + $install)) }
    Assert-NoLink $directory
    if (!(Test-Path -LiteralPath $directory -PathType Container)) { throw 'Steam 게임 폴더가 존재하지 않습니다.' }
    return [PSCustomObject]@{ directory=$directory; steamBuild=$build; steamManifestPath=$acf; stateFlags=$flags; pausedUpdate=$pausedUpdate }
}
function Test-DiscoveryDirectory([string]$Value) {
    $directory = FullPath $Value
    if (![IO.Directory]::Exists([IO.Path]::GetPathRoot($directory))) { return $false }
    Assert-NoLink $directory
    return [IO.Directory]::Exists($directory)
}
function Locate-Game {
    if ($SteamManifestPath -and !$GameDirectory) { throw '-SteamManifestPath는 개발 검사용 -GameDirectory와 함께 사용하세요.' }
    if ($GameDirectory) {
        $directory = FullPath $GameDirectory; Assert-NoLink $directory
        $acf = $SteamManifestPath
        if (!$acf) {
            $try = FullPath (Join-Path (Split-Path -Parent (Split-Path -Parent $directory)) 'appmanifest_1203620.acf')
            if (Test-Path -LiteralPath $try -PathType Leaf) { $acf = $try }
            else { throw '지정 폴더의 Steam 설치 정보를 찾지 못했습니다. 개발 fixture는 -SteamManifestPath를 지정하세요.' }
        }
        return (Candidate $acf $directory)
    }
    $steamRoots = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @(@{key='HKCU:\Software\Valve\Steam'; property='SteamPath'}, @{key='HKLM:\SOFTWARE\Valve\Steam'; property='InstallPath'}, @{key='HKLM:\SOFTWARE\WOW6432Node\Valve\Steam'; property='InstallPath'})) {
        try { $r = Get-ItemProperty -LiteralPath $entry.key -ErrorAction Stop; $v = Optional $r $entry.property; if ($v) { [void]$steamRoots.Add((FullPath ([string]$v))) } } catch { }
    }
    foreach ($variable in @('ProgramFiles(x86)','ProgramFiles')) {
        $parent = [Environment]::GetEnvironmentVariable($variable)
        if ($parent) {
            $standard = FullPath ([IO.Path]::Combine($parent, 'Steam'))
            if ([IO.Directory]::Exists($standard)) { [void]$steamRoots.Add($standard) }
        }
    }
    $libraries = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($steam in $steamRoots) {
        if (!(Test-DiscoveryDirectory $steam)) { continue }
        [void]$libraries.Add($steam)
        $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'; Assert-NoLink $vdf
        if (Test-Path -LiteralPath $vdf -PathType Leaf) {
            $text = Get-Content -LiteralPath $vdf -Raw -Encoding UTF8
            foreach ($match in [regex]::Matches($text, '"(?:path|[0-9]+)"\s*"((?:\\.|[^"\\])*)"', 'IgnoreCase')) {
                $value = $match.Groups[1].Value.Replace('\\','\').Replace('\"','"')
                if ($value -match '^[A-Za-z]:[\\/]') { [void]$libraries.Add((FullPath $value)) }
            }
        }
    }
    $default = Optional $script:Manifest 'gameDirectoryDefault'
    if ($default) {
        $p = FullPath ([string]$default)
        $parent = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($p))
        [void]$libraries.Add([IO.Path]::GetDirectoryName($parent))
    }
    $candidates = @(); $seen = @{}
    foreach ($library in $libraries) {
        if (!(Test-DiscoveryDirectory $library)) { continue }
        $acf = Join-Path $library 'steamapps\appmanifest_1203620.acf'
        if (!(Test-Path -LiteralPath $acf -PathType Leaf)) { continue }
        $c = Candidate $acf
        if (!$seen.ContainsKey($c.directory)) { $candidates += $c; $seen[$c.directory] = $true }
    }
    if ($candidates.Count -eq 1) { return $candidates[0] }
    if ($candidates.Count -gt 1) { throw ('게임이 여러 Steam 라이브러리에 있어 자동 선택할 수 없습니다: ' + (($candidates | ForEach-Object {$_.directory}) -join '; ')) }
    throw 'Steam 레지스트리와 라이브러리에서 Enshrouded 설치 폴더를 찾지 못했습니다.'
}
function Quote-Argument([string]$Value) {
    if ($Value.Contains('"')) { throw '인수에 허용되지 않은 따옴표가 있습니다.' }
    return '"' + $Value + '"'
}
function Show-Banner {
    if ($Mode -eq 'Locate' -or $ElevatedChild) { return }
    try { $Host.UI.RawUI.WindowTitle = 'Enshrouded - 한국어 동적 자동 패치 (R10)' } catch { }
    Say ''
    Say ' ============================================================' Cyan
    Say '  ENSHROUDED  |  한국어 동적 자동 패치 (R10)' White
    $sub = if ($Mode -eq 'Restore') { '  설치 전 원본으로 복구' } elseif ($Offline) { '  오프라인 모드 - 내장 번역으로 현재 빌드 동적 패치' } else { '  최신 번역 사전 확인 후 현재 Steam 빌드에 자동 패치' }
    Say $sub Cyan
    Say ' ============================================================' Cyan
    Say '  게임 원본을 직접 분석해 현재 빌드에 맞는 한국어 패치를 생성합니다.'
    if ($TestOnly) { Say '  검사 모드: 게임 파일과 백업 폴더를 변경하지 않습니다.' Yellow }
    Say '  완료 안내가 나올 때까지 창을 닫지 마세요.'
}
function Show-Result([string]$Title, [string]$Message, [string]$Extra = '') {
    if ($Mode -eq 'Locate' -or $ElevatedChild) { return }
    Say ''
    Say ' ------------------------------------------------------------' Green
    Say ('  ' + $Title) Green
    Say ('  ' + $Message) White
    if ($Extra) { Say ('  ' + $Extra) Cyan }
    if ($script:DetectedDirectory) { Say ('  게임 폴더: ' + $script:DetectedDirectory) }
    if ($script:DetectedBackup) { Say ('  원본 백업: ' + $script:DetectedBackup) }
    Say '  다음: Steam에서 게임 언어를 한국어로 설정한 뒤 실행하세요.' Cyan
    Say ' ------------------------------------------------------------' Green
}
function Managed-Names($Rows) {
    $names = @(); $seen = @{}
    foreach ($r in @($Rows)) {
        $n = [string]$r.name
        if (($script:IndexNames -cnotcontains $n -and $n -cnotmatch '^enshrouded_[0-9]{3}\.dat$') -or $seen.ContainsKey($n)) { throw ('허용되지 않거나 중복된 대상 파일: ' + $n) }
        $seen[$n] = $true; $names += $n
    }
    return $names
}
function Validate-Record($r, [switch]$RequirePresent) {
    if ($r.existed -isnot [bool]) { throw '파일 존재 기록이 올바르지 않습니다.' }
    if ($RequirePresent -and !$r.existed) { throw '필수 파일이 없는 기록입니다.' }
    if ($r.existed -and ([string]$r.sha256 -cnotmatch '^[a-f0-9]{64}$' -or [long]$r.size -lt 0)) { throw '파일 해시 또는 크기 기록이 올바르지 않습니다.' }
}
function Assert-Rows([string]$Directory, $Rows, [string]$Activity='파일 내용 확인') {
    $all=@($Rows); $allowed=@(Managed-Names $all); $done=0
    try { foreach ($r in $all) {
        Validate-Record $r
        Show-FileProgress $Activity $done $all.Count $r.name
        if (!(SameRecord (FileRecord $Directory $r.name $allowed) $r)) { throw ('파일 상태가 예상과 다릅니다. 변경하지 않습니다: ' + $r.name) }
        $done++; Show-FileProgress $Activity $done $all.Count $r.name
    } } finally { Clear-FileProgress $Activity }
}
function Rows-Match([string]$Directory, $Rows) {
    $all=@($Rows); $allowed=@(Managed-Names $all)
    foreach ($r in $all) { Validate-Record $r; if (!(SameRecord (FileRecord $Directory $r.name $allowed) $r)) { return $false } }
    return $true
}
function Write-BytesAtomic([string]$Path, [byte[]]$Bytes) {
    Assert-NoLink $Path
    $temp = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N'); Assert-NoLink $temp
    try {
        [IO.File]::WriteAllBytes($temp, $Bytes)
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) } else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
function Write-JsonAtomic([string]$Path, $Object) {
    $text = $Object | ConvertTo-Json -Depth 30
    Write-BytesAtomic $Path ($script:Utf8Bom.GetBytes($text))
}
function Write-Utf8NoBomAtomic([string]$Path, [string]$Text) {
    Write-BytesAtomic $Path ($script:Utf8NoBom.GetBytes($Text))
}

function Load-Engine {
    if ($null -eq ('EnsKo.Engine' -as [type])) {
        if ($ExecutionContext.SessionState.LanguageMode -ne 'FullLanguage') {
            throw ('PowerShell 언어 제한 모드(' + $ExecutionContext.SessionState.LanguageMode + ')에서는 동적 번역 엔진을 컴파일할 수 없습니다.')
        }
        $runtimeDirectory = [Runtime.InteropServices.RuntimeEnvironment]::GetRuntimeDirectory()
        $references = @()
        foreach ($name in @('System.dll','System.Core.dll','System.Web.Extensions.dll','System.Runtime.Serialization.dll')) {
            $reference = [IO.Path]::Combine($runtimeDirectory, $name)
            if (![IO.File]::Exists($reference)) { throw ('.NET Framework 참조 파일이 없습니다: ' + $name + ' / ' + $reference) }
            $references += $reference
        }
        try { Add-Type -Path ([IO.Path]::Combine($script:DataRoot,'engine.cs')) -ReferencedAssemblies $references }
        catch { throw ('동적 번역 엔진 준비에 실패했습니다: ' + $_.Exception.Message) }
    }
}

function Load-Package {
    Assert-NoLink $script:ManifestPath
    $m = Get-Content -LiteralPath $script:ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int]$m.schemaVersion -ne 1 -or [int](Optional $m 'installerRevision' 0) -ne $script:InstallerRevision) { throw '지원하지 않는 패키지 형식입니다.' }
    $expected = @('engine.cs','translations.json','libzstd.dll')
    if ([string]$m.engineFile -cne 'engine.cs' -or [string]$m.catalogFile -cne 'translations.json' -or [string]$m.nativeDllFile -cne 'libzstd.dll' -or @($m.files).Count -ne 3) { throw '동적 번역 엔진 파일 구성이 올바르지 않습니다.' }
    $seen = @{}
    foreach ($r in @($m.files)) {
        if ($expected -cnotcontains [string]$r.name -or $seen.ContainsKey([string]$r.name)) { throw '패키지 파일 목록이 올바르지 않습니다.' }
        $seen[[string]$r.name] = $true
        if ([string]$r.sha256 -cnotmatch '^[a-f0-9]{64}$' -or [long]$r.size -lt 0 -or !(SameRecord (FileRecord $script:DataRoot $r.name $expected) (ExpectedRecord $r))) { throw ('패키지가 손상되었습니다: ' + $r.name) }
    }
    $supportExpected = @('legacy-manifests.json','steam-repair.ps1')
    if (@(Optional $m 'supportFiles' @()).Count -ne 2) { throw '이전 패치 복구 지원 파일이 없습니다.' }
    $supportSeen = @{}
    foreach ($r in @($m.supportFiles)) {
        if ($supportExpected -cnotcontains [string]$r.name -or $supportSeen.ContainsKey([string]$r.name)) { throw '복구 지원 파일 목록이 잘못되었습니다.' }
        $supportSeen[[string]$r.name] = $true
        if ([string]$r.sha256 -cnotmatch '^[a-f0-9]{64}$' -or !(SameRecord (FileRecord $script:DataRoot $r.name $supportExpected) (ExpectedRecord $r))) { throw ('복구 지원 파일이 손상되었습니다: ' + $r.name) }
    }
    $upd = Optional $m 'update' $null
    if ($null -eq $upd -or [string]::IsNullOrWhiteSpace([string](Optional $upd 'latestUrl' '')) -or @(Optional $upd 'allowedUrlPrefixes' @()).Count -lt 1) {
        throw '패키지 업데이트 설정(update)이 올바르지 않습니다.'
    }
    $script:SupportFingerprint = Hash-Text (($m.supportFiles | Sort-Object name | ConvertTo-Json -Compress -Depth 8))
    $script:Legacy = Get-Content -LiteralPath ([IO.Path]::Combine($script:DataRoot,'legacy-manifests.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int]$script:Legacy.schemaVersion -ne 1) { throw '이전 패치 목록 형식이 올바르지 않습니다.' }
    if (![Environment]::Is64BitProcess) { throw '64비트 Windows PowerShell로 실행해야 합니다.' }
    $script:Manifest = $m
    $script:CatalogHash = Get-Sha256 ([IO.Path]::Combine($script:DataRoot,'translations.json'))
    $script:EngineHash = Get-Sha256 ([IO.Path]::Combine($script:DataRoot,'engine.cs'))
    $script:DependencyHash = Get-Sha256 ([IO.Path]::Combine($script:DataRoot,'libzstd.dll'))
}

function Enable-Tls12 {
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls13
    } catch {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }
}

function Assert-AllowedUrl([string]$Url, [string[]]$AllowedPrefixes, [bool]$AllowLoopback) {
    if ([string]::IsNullOrWhiteSpace($Url)) { throw '업데이트 URL이 비어 있습니다.' }
    [Uri]$uri = $null
    if (![Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { throw ('올바르지 않은 URL입니다: ' + $Url) }
    if ($AllowLoopback -and $uri.Scheme -ceq 'http' -and ($uri.Host -ceq '127.0.0.1' -or $uri.Host -ceq 'localhost')) { return }
    if ($uri.Scheme -cne 'https') { throw ('HTTPS URL만 허용됩니다: ' + $Url) }
    $matched = $false
    foreach ($prefix in $AllowedPrefixes) {
        if ($uri.AbsoluteUri.StartsWith([string]$prefix, [StringComparison]::OrdinalIgnoreCase)) { $matched = $true; break }
    }
    if (!$matched) { throw ('허용되지 않은 업데이트 출처입니다: ' + $Url) }
}

function Assert-AllowedRedirectUri([Uri]$Uri, [string[]]$AllowedPrefixes, [bool]$AllowLoopback) {
    if ($AllowLoopback -and $Uri.Scheme -ceq 'http' -and ($Uri.Host -ceq '127.0.0.1' -or $Uri.Host -ceq 'localhost')) { return }
    if ($Uri.Scheme -cne 'https') { throw ('HTTPS 리다이렉트만 허용됩니다: ' + $Uri.AbsoluteUri) }
    foreach ($prefix in $AllowedPrefixes) {
        if ($Uri.AbsoluteUri.StartsWith([string]$prefix, [StringComparison]::OrdinalIgnoreCase)) { return }
    }
    if ($Uri.Host -cin @('raw.githubusercontent.com','objects.githubusercontent.com','release-assets.githubusercontent.com','github.com')) { return }
    throw ('허용되지 않은 리다이렉트 대상입니다: ' + $Uri.AbsoluteUri)
}

function Download-Bytes([string]$Url, [int]$TimeoutMs, [long]$MaxBytes, [string[]]$AllowedPrefixes, [bool]$AllowLoopback) {
    Enable-Tls12
    Assert-AllowedUrl $Url $AllowedPrefixes $AllowLoopback
    $req = [Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    $req.AllowAutoRedirect = $true
    $req.MaximumAutomaticRedirections = 5
    $req.UserAgent = 'Enshrouded-KO-Updater/' + $script:InstallerRevision
    $req.CachePolicy = New-Object Net.Cache.RequestCachePolicy([Net.Cache.RequestCacheLevel]::NoCacheNoStore)
    $resp = $null; $stream = $null; $ms = $null
    try {
        $resp = $req.GetResponse()
        Assert-AllowedRedirectUri $resp.ResponseUri $AllowedPrefixes $AllowLoopback
        $httpCode = [int]$resp.StatusCode
        if ($httpCode -lt 200 -or $httpCode -ge 300) { throw ('HTTP 오류 코드: ' + $httpCode) }
        if ($resp.ContentLength -gt $MaxBytes) { throw ('다운로드 크기 제한 초과: ' + $resp.ContentLength) }
        $stream = $resp.GetResponseStream()
        $ms = New-Object IO.MemoryStream
        $buf = New-Object byte[] 65536
        $total = 0L
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $total += $read
            if ($total -gt $MaxBytes) { throw ('다운로드 데이터 크기 제한 초과 (' + $MaxBytes + ' bytes)') }
            $ms.Write($buf, 0, $read)
        }
        return ,($ms.ToArray())
    } finally {
        if ($null -ne $ms) { $ms.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
        if ($null -ne $resp) { $resp.Close() }
    }
}

function Gunzip-Bytes([byte[]]$GzBytes, [long]$MaxBytes) {
    $inStream = $null; $gz = $null; $outStream = $null
    try {
        $inStream = New-Object IO.MemoryStream(,$GzBytes)
        $gz = New-Object IO.Compression.GZipStream($inStream, [IO.Compression.CompressionMode]::Decompress)
        $outStream = New-Object IO.MemoryStream
        $buf = New-Object byte[] 65536
        $total = 0L
        while (($read = $gz.Read($buf, 0, $buf.Length)) -gt 0) {
            $total += $read
            if ($total -gt $MaxBytes) { throw ('압축 해제 크기 제한 초과 (' + $MaxBytes + ' bytes)') }
            $outStream.Write($buf, 0, $read)
        }
        return ,($outStream.ToArray())
    } finally {
        if ($null -ne $outStream) { $outStream.Dispose() }
        if ($null -ne $gz) { $gz.Dispose() }
        if ($null -ne $inStream) { $inStream.Dispose() }
    }
}

function Validate-CatalogBytes([byte[]]$Bytes) {
    Add-Type -AssemblyName System.Web.Extensions
    $text = $script:Utf8Strict.GetString($Bytes).TrimStart([char]0xFEFF)
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = 67108864
    $js.RecursionLimit = 128
    $obj = $js.DeserializeObject($text)
    if ($obj -isnot [System.Collections.IDictionary]) { throw '번역 사전 JSON 루트가 객체가 아닙니다.' }
    foreach ($reqKey in @('schemaVersion','minimumReuseFraction','rows','resourceRepairs')) {
        if (!$obj.ContainsKey($reqKey)) { throw ('번역 사전에 필수 필드가 없습니다: ' + $reqKey) }
    }
    if ([int]$obj['schemaVersion'] -ne 1) { throw '지원하지 않는 번역 사전 스키마 버전입니다.' }
    $minReuse = [double]$obj['minimumReuseFraction']
    if ($minReuse -lt 0.8 -or $minReuse -gt 1.0) { throw ('안전하지 않은 minimumReuseFraction 값입니다: ' + $minReuse) }
    $rows = $obj['rows']
    if ($null -eq $rows -or $rows -isnot [System.Collections.ICollection] -or $rows.Count -le 0 -or $rows.Count -ge 1000000) {
        throw '번역 사전 rows 항목 수가 올바르지 않습니다.'
    }
    $repairs = $obj['resourceRepairs']
    if ($null -eq $repairs -or $repairs -isnot [System.Collections.ICollection]) {
        throw '번역 사전 resourceRepairs 항목이 올바르지 않습니다.'
    }
    return [PSCustomObject]@{ rowCount=$rows.Count; minimumReuseFraction=$minReuse }
}

function Parse-UtcOrMin([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return [DateTimeOffset]::MinValue }
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Text, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dto)) { return $dto }
    return [DateTimeOffset]::MinValue
}

function Read-CachedCatalog([string]$CacheDir) {
    try {
        if (![IO.Directory]::Exists($CacheDir)) { return $null }
        Assert-NoLink $CacheDir
        $metaPath = ChildPath $CacheDir 'meta.json' @('meta.json')
        $catPath = ChildPath $CacheDir 'translations.json' @('translations.json')
        if (![IO.File]::Exists($metaPath) -or ![IO.File]::Exists($catPath)) { return $null }
        $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([int](Optional $meta 'schemaVersion' 0) -ne 1) { return $null }
        $expectedSha = ([string](Optional $meta 'sha256' '')).ToLowerInvariant()
        if ($expectedSha -cnotmatch '^[a-f0-9]{64}$') { return $null }
        $bytes = [IO.File]::ReadAllBytes($catPath)
        $actualSha = Get-BytesSha256 $bytes
        if ($actualSha -cne $expectedSha) { return $null }
        $info = Validate-CatalogBytes $bytes
        return [PSCustomObject]@{
            path = $catPath
            sha256 = $actualSha
            version = [string](Optional $meta 'catalogVersion' 'cached')
            publishedUtc = [string](Optional $meta 'publishedUtc' '')
            notes = [string](Optional $meta 'notes' '')
            rowCount = $info.rowCount
        }
    } catch {
        return $null
    }
}

function Resolve-Catalog([string]$BaseDir, [string]$WorkDir) {
    $bundledPath = [IO.Path]::Combine($script:DataRoot, 'translations.json')
    $upd = $script:Manifest.update
    $bundledVer = [string](Optional $upd 'catalogVersion' ('r' + $script:InstallerRevision))
    $bundledPub = [string](Optional $upd 'publishedUtc' '')
    $bundled = [PSCustomObject]@{
        path = $bundledPath
        sha256 = $script:CatalogHash
        version = $bundledVer
        publishedUtc = $bundledPub
        source = 'bundled'
        notes = ''
    }
    if ($Mode -ne 'Install') { return $bundled }

    $cacheDir = [IO.Path]::Combine($BaseDir, 'catalog-cache')
    $cached = Read-CachedCatalog $cacheDir

    if ($Offline) {
        if ($cached -and $cached.sha256 -cne $bundled.sha256 -and (Parse-UtcOrMin $cached.publishedUtc) -gt (Parse-UtcOrMin $bundled.publishedUtc)) {
            Say ('        오프라인 모드: 로컬 캐시 번역 사전(' + $cached.version + ')을 사용합니다.') Yellow
            return [PSCustomObject]@{ path=$cached.path; sha256=$cached.sha256; version=$cached.version; publishedUtc=$cached.publishedUtc; source='cached_offline'; notes=$cached.notes }
        }
        Say ('        오프라인 모드: 내장 번역 사전(' + $bundled.version + ')을 사용합니다.') Gray
        return [PSCustomObject]@{ path=$bundled.path; sha256=$bundled.sha256; version=$bundled.version; publishedUtc=$bundled.publishedUtc; source='bundled_offline'; notes='' }
    }

    $targetLatestUrl = if ($LatestUrl) { $LatestUrl } else { [string]$upd.latestUrl }
    $allowLoopback = ![string]::IsNullOrWhiteSpace($LatestUrl)
    $allowedPrefixes = @($upd.allowedUrlPrefixes | ForEach-Object { [string]$_ })
    if ($allowLoopback) {
        [Uri]$testUri = $null
        if ([Uri]::TryCreate($LatestUrl, [UriKind]::Absolute, [ref]$testUri) -and $testUri.Scheme -ceq 'http' -and ($testUri.Host -ceq '127.0.0.1' -or $testUri.Host -ceq 'localhost')) {
            Say ('        [TEST] 로컬 업데이트 서버를 사용합니다: ' + $LatestUrl) Yellow
            $allowedPrefixes += ('http://' + $testUri.Authority + '/')
        }
    }

    $maxLatest = [long](Optional $upd 'maxLatestBytes' 1048576)
    $maxCompressed = [long](Optional $upd 'maxCompressedBytes' 16777216)
    $maxCatalog = [long](Optional $upd 'maxCatalogBytes' 67108864)

    $sep = if ($targetLatestUrl.Contains('?')) { '&' } else { '?' }
    $fetchUrl = $targetLatestUrl + $sep + 't=' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    try {
        Say '        온라인 최신 번역 사전을 확인합니다...' Gray
        $latestBytes = Download-Bytes $fetchUrl 10000 $maxLatest $allowedPrefixes $allowLoopback
        $latestText = $script:Utf8Strict.GetString($latestBytes).TrimStart([char]0xFEFF)
        $latest = $latestText | ConvertFrom-Json
        if ([int](Optional $latest 'schemaVersion' 0) -ne 1) { throw '원격 latest.json 스키마 버전이 올바르지 않습니다.' }

        $minEngine = [int](Optional $latest 'minEngineRevision' 1)
        if ($minEngine -gt $script:InstallerRevision) {
            $script:EngineUpdateRequired = $true
            $recUrl = [string](Optional $latest 'recommendedCmdUrl' '')
            $script:RecommendedCmdUrl = $recUrl
            $msg = '최신 번역 사전을 적용하려면 새 Enshrouded_KO.cmd(엔진 R' + $minEngine + ' 이상)가 필요합니다.'
            if ($recUrl) { $msg += ' 다운로드: ' + $recUrl }
            throw $msg
        }

        $catMeta = Optional $latest 'catalog' $null
        if ($null -eq $catMeta) { throw '원격 latest.json에 catalog 정보가 없습니다.' }
        if ([string](Optional $catMeta 'format' '') -cne 'json-gzip') { throw '지원하지 않는 원격 번역 사전 형식입니다.' }

        $remoteVer = [string](Optional $latest 'catalogVersion' 'online')
        $remotePub = [string](Optional $latest 'publishedUtc' '')
        $remoteNotes = [string](Optional $latest 'notes' '')
        $remoteSha = ([string](Optional $catMeta 'sha256' '')).ToLowerInvariant()
        $remoteCompSha = ([string](Optional $catMeta 'compressedSha256' '')).ToLowerInvariant()
        $remoteSize = [long](Optional $catMeta 'size' 0)
        $remoteCompSize = [long](Optional $catMeta 'compressedSize' 0)
        $remoteUrl = [string](Optional $catMeta 'url' '')

        if ($remoteSha -cnotmatch '^[a-f0-9]{64}$' -or $remoteCompSha -cnotmatch '^[a-f0-9]{64}$') { throw '원격 SHA-256 형식이 올바르지 않습니다.' }
        if ($remoteSize -le 0 -or $remoteSize -gt $maxCatalog -or $remoteCompSize -le 0 -or $remoteCompSize -gt $maxCompressed) { throw '원격 번역 사전 크기가 허용 범위를 벗어났습니다.' }
        Assert-AllowedUrl $remoteUrl $allowedPrefixes $allowLoopback

        if ($remoteSha -ceq $bundled.sha256) {
            Say ('        내장 번역 사전이 이미 최신입니다 (' + $remoteVer + ').') Green
            return [PSCustomObject]@{ path=$bundled.path; sha256=$bundled.sha256; version=$remoteVer; publishedUtc=$remotePub; source='bundled_latest'; notes=$remoteNotes }
        }
        if ($cached -and $cached.sha256 -ceq $remoteSha) {
            Say ('        로컬 캐시가 이미 최신입니다 (' + $remoteVer + ').') Green
            return [PSCustomObject]@{ path=$cached.path; sha256=$cached.sha256; version=$remoteVer; publishedUtc=$remotePub; source='cached_latest'; notes=$remoteNotes }
        }

        Say ('        새 번역 사전 다운로드 중 (' + $remoteVer + ', ' + [Math]::Round($remoteCompSize / 1024.0, 1) + ' KB)...') Cyan
        $gzBytes = Download-Bytes $remoteUrl 25000 $maxCompressed $allowedPrefixes $allowLoopback
        if ($gzBytes.LongLength -ne $remoteCompSize) { throw '다운로드한 압축 파일 크기가 예상과 다릅니다.' }
        if ((Get-BytesSha256 $gzBytes) -cne $remoteCompSha) { throw '다운로드한 압축 파일의 SHA-256 검증에 실패했습니다.' }

        $jsonBytes = Gunzip-Bytes $gzBytes $maxCatalog
        if ($jsonBytes.LongLength -ne $remoteSize) { throw '압축 해제된 번역 사전 크기가 예상과 다릅니다.' }
        $actualSha = Get-BytesSha256 $jsonBytes
        if ($actualSha -cne $remoteSha) { throw '압축 해제된 번역 사전의 SHA-256 검증에 실패했습니다.' }

        $validated = Validate-CatalogBytes $jsonBytes
        $expectedRows = Optional $catMeta 'rowCount' $null
        if ($null -ne $expectedRows -and [int]$expectedRows -ne $validated.rowCount) { throw '번역 사전 항목 개수가 메타데이터와 다릅니다.' }

        if ($TestOnly) {
            $outDir = [IO.Path]::Combine($WorkDir, 'online-catalog')
            [void][IO.Directory]::CreateDirectory($outDir)
            $outPath = ChildPath $outDir 'translations.json' @('translations.json')
            Write-BytesAtomic $outPath $jsonBytes
            Say ('        새 번역 사전 검증 완료 (검사 모드 임시 경로 사용): ' + $remoteVer) Green
            return [PSCustomObject]@{ path=$outPath; sha256=$actualSha; version=$remoteVer; publishedUtc=$remotePub; source='online_downloaded'; notes=$remoteNotes }
        }

        Assert-NoLink $BaseDir
        [void][IO.Directory]::CreateDirectory($cacheDir)
        Assert-NoLink $cacheDir
        $cacheCatPath = ChildPath $cacheDir 'translations.json' @('translations.json')
        $cacheMetaPath = ChildPath $cacheDir 'meta.json' @('meta.json')
        Write-BytesAtomic $cacheCatPath $jsonBytes
        if ((Get-Sha256 $cacheCatPath) -cne $actualSha) { throw '캐시 저장 후 SHA-256 재검증에 실패했습니다.' }
        $metaObj = [PSCustomObject]@{
            schemaVersion = 1
            catalogVersion = $remoteVer
            sha256 = $actualSha
            compressedSha256 = $remoteCompSha
            publishedUtc = $remotePub
            sourceUrl = $remoteUrl
            notes = $remoteNotes
            downloadedUtc = [DateTime]::UtcNow.ToString('o')
        }
        Write-JsonAtomic $cacheMetaPath $metaObj
        Say ('        최신 번역 사전을 받아 캐시에 저장했습니다 (' + $remoteVer + ', 교정 ' + $validated.rowCount + '건).') Green
        return [PSCustomObject]@{ path=$cacheCatPath; sha256=$actualSha; version=$remoteVer; publishedUtc=$remotePub; source='online_downloaded'; notes=$remoteNotes }
    } catch {
        if ($script:EngineUpdateRequired) { throw }
        Say ('        온라인 확인/검증 실패(' + $_.Exception.Message + ') -> 오프라인 안전 폴백을 사용합니다.') Yellow
        if ($cached -and $cached.sha256 -cne $bundled.sha256 -and (Parse-UtcOrMin $cached.publishedUtc) -gt (Parse-UtcOrMin $bundled.publishedUtc)) {
            Say ('        폴백: 로컬 캐시 번역 사전(' + $cached.version + ') 사용') Yellow
            return [PSCustomObject]@{ path=$cached.path; sha256=$cached.sha256; version=$cached.version; publishedUtc=$cached.publishedUtc; source='cached_offline'; notes=$cached.notes }
        }
        Say ('        폴백: 내장 번역 사전(' + $bundled.version + ') 사용') Yellow
        return [PSCustomObject]@{ path=$bundled.path; sha256=$bundled.sha256; version=$bundled.version; publishedUtc=$bundled.publishedUtc; source='bundled_offline'; notes='' }
    }
}

function Backup-Base([string]$Directory) { $p = FullPath ([IO.Path]::Combine($Directory, $script:BackupName)); Assert-NoLink $p; return $p }
function Read-Active([string]$Directory) {
    $base = Backup-Base $Directory; $marker = [IO.Path]::Combine($base, 'active.json'); Assert-NoLink $marker
    if (![IO.File]::Exists($marker)) { return $null }
    $a = Get-Content -LiteralPath $marker -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int]$a.schemaVersion -ne 1 -or [string]$a.folder -cnotmatch '^b[0-9]+-[a-f0-9]{16}-[a-f0-9]{16}-[a-f0-9]{32}$' -or [string]$a.stateSha256 -cnotmatch '^[a-f0-9]{64}$') { throw '현재 설치 기록이 손상되었습니다.' }
    $folder = ChildPath $base $a.folder @($a.folder); $path = ChildPath $folder 'state.json' @('state.json')
    if (![IO.File]::Exists($path) -or (Get-Sha256 $path) -cne $a.stateSha256) { throw '설치 기록과 원본 백업 기록이 일치하지 않습니다.' }
    $s = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ([int]$s.schemaVersion -ne 1 -or !((FullPath $s.gameDirectory).Equals((FullPath $Directory), [StringComparison]::OrdinalIgnoreCase))) { throw '다른 게임 폴더의 백업입니다.' }
    $originals = @($s.originalFiles); $installed = @($s.installedFiles)
    $names = @(Managed-Names $originals); $installedNames = @(Managed-Names $installed)
    if ($names.Count -lt 3 -or $names.Count -ne $installedNames.Count -or @($names | Where-Object { $installedNames -cnotcontains $_ }).Count -ne 0) { throw '백업과 설치 파일 목록이 다릅니다.' }
    foreach ($name in $script:IndexNames) {
        if (@($originals | Where-Object { $_.name -ceq $name -and $_.existed }).Count -ne 1 -or @($installed | Where-Object { $_.name -ceq $name -and $_.existed }).Count -ne 1) { throw '원본 또는 설치 색인 기록이 없습니다.' }
    }
    foreach ($r in $originals) { Validate-Record $r; if (!$r.existed -and $script:IndexNames -ccontains [string]$r.name) { throw '필수 원본이 없는 백업입니다.' } }
    foreach ($r in $installed) { Validate-Record $r }
    Assert-Rows $folder $originals '설치 전 원본 백업 확인'
    return [PSCustomObject]@{ state=$s; folder=$folder; marker=$marker; markerSha256=(Get-Sha256 $marker) }
}
function Assert-Core([string]$Directory, $Rows) {
    foreach ($r in @($Rows)) {
        $name = [string]$r.name
        if ($name -cne 'enshrouded.exe' -and $name -cnotmatch '^enshrouded_[0-9]{3}\.dat$') { throw '핵심 파일 기록에 잘못된 파일이 있습니다.' }
        if (!(SameRecord (FileRecord $Directory $name @($name)) (ExpectedRecord $r))) { throw ('게임 핵심 파일이 백업 당시와 다릅니다. 이전 빌드 백업은 복구하지 않습니다: ' + $name) }
    }
}
function Get-KfcResourceLayoutHash([string]$KfcPath) {
    try {
        Assert-NoLink $KfcPath
        if (![IO.File]::Exists($KfcPath)) { return $null }
        $bytes = [IO.File]::ReadAllBytes($KfcPath)
        if ($bytes.LongLength -lt 144 -or [Text.Encoding]::ASCII.GetString($bytes, 0, 4) -cne 'KFC4') { return $null }
        $locRel = [BitConverter]::ToUInt32($bytes, 48); $locCnt = [BitConverter]::ToUInt32($bytes, 52)
        $chRel = [BitConverter]::ToUInt32($bytes, 136); $chCnt = [BitConverter]::ToUInt32($bytes, 140)
        $locAt = [long]48 + [long]$locRel; $locLen = [long]$locCnt * 12
        $chAt = [long]136 + [long]$chRel; $chLen = [long]$chCnt * 20
        if ($locCnt -le 0 -or $chCnt -le 0 -or $locAt -lt 0 -or ($locAt + $locLen) -gt $bytes.LongLength -or $chAt -lt 0 -or ($chAt + $chLen) -gt $bytes.LongLength) { return $null }
        $combined = New-Object byte[] ([int]($locLen + $chLen))
        [Buffer]::BlockCopy($bytes, [int]$locAt, $combined, 0, [int]$locLen)
        [Buffer]::BlockCopy($bytes, [int]$chAt, $combined, [int]$locLen, [int]$chLen)
        return (Get-BytesSha256 $combined)
    } catch { return $null }
}
function Test-PartialResourceRestore([string]$Directory, $Active) {
    if ($null -eq $Active -or $null -eq (Optional $Active 'state' $null)) { return $false }
    $instKfc = @($Active.state.installedFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc' -and [bool]$_.existed })
    $instRes = @($Active.state.installedFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc_resources' -and [bool]$_.existed })
    $origKfc = @($Active.state.originalFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc' -and [bool]$_.existed })
    $origRes = @($Active.state.originalFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc_resources' -and [bool]$_.existed })
    if ($instKfc.Count -ne 1 -or $instRes.Count -ne 1 -or $origKfc.Count -ne 1 -or $origRes.Count -ne 1) { return $false }
    if (SameRecord (FileRecord $Directory 'enshrouded.kfc' $script:IndexNames) $instKfc[0]) { return $false }
    if (!(SameRecord (FileRecord $Directory 'enshrouded.kfc_resources' $script:IndexNames) $instRes[0])) { return $false }
    $liveLayout = Get-KfcResourceLayoutHash (ChildPath $Directory 'enshrouded.kfc' $script:IndexNames)
    $origLayout = Get-KfcResourceLayoutHash (ChildPath $Active.folder 'enshrouded.kfc' $script:IndexNames)
    return ($null -ne $liveLayout -and $null -ne $origLayout -and $liveLayout -ceq $origLayout)
}
function Get-State([string]$Directory, $Candidate, $Active) {
    if ($null -eq $Active) { return 'fresh' }
    if (Rows-Match $Directory $Active.state.installedFiles) {
        if ([string]$Active.state.steamBuild -cne [string]$Candidate.steamBuild) { return 'steam_repair' }
        try { Assert-Core $Directory $Active.state.coreFiles } catch { return 'steam_repair' }
        return 'installed'
    }
    foreach ($r in @($Active.state.installedFiles | Where-Object { $script:IndexNames -ccontains [string]$_.name })) {
        if (SameRecord (FileRecord $Directory $r.name $script:IndexNames) $r) {
            if (Test-PartialResourceRestore $Directory $Active) { return 'partial_after_steam' }
            return 'steam_repair'
        }
    }
    return 'fresh_after_steam'
}
function Get-KfcContainerCount([string]$Directory) {
    $kfcPath = ChildPath $Directory 'enshrouded.kfc' @('enshrouded.kfc')
    if (![IO.File]::Exists($kfcPath)) { return $null }
    $fs = [IO.File]::OpenRead($kfcPath)
    try {
        $buf = New-Object byte[] 32
        $read = $fs.Read($buf, 0, 32)
        if ($read -lt 32 -or [Text.Encoding]::ASCII.GetString($buf, 0, 4) -cne 'KFC4') { return $null }
        return [int][BitConverter]::ToUInt32($buf, 28)
    } finally { $fs.Dispose() }
}
function Add-KnownDatSignature([Collections.Generic.HashSet[string]]$Set, $Row) {
    if ($null -eq $Row) { return }
    $name = [string](Optional $Row 'name' '')
    if ($name -cnotmatch '^enshrouded_[0-9]{3}\.dat$') { return }
    $existedVal = Optional $Row 'existed' $true
    if (![bool]$existedVal) { return }
    $sz = Optional $Row 'size' $null
    $sha = [string](Optional $Row 'sha256' '')
    if ($null -ne $sz -and $sha -cmatch '^[A-Fa-f0-9]{64}$') {
        [void]$Set.Add(([string][long]$sz + ':' + $sha.ToLowerInvariant()))
    }
}
function Find-OrphanDatRows([string]$Directory, $Active) {
    $liveContainers = Get-KfcContainerCount $Directory
    if ($null -eq $liveContainers) { return @() }
    $knownSignatures = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    if ($null -ne $Active -and $null -ne (Optional $Active 'state' $null)) {
        foreach ($inst in @(Optional $Active.state 'installedFiles' @())) { Add-KnownDatSignature $knownSignatures $inst }
    }
    $base = Backup-Base $Directory
    if ([IO.Directory]::Exists($base)) {
        $baseItem = Get-Item -LiteralPath $base -Force -ErrorAction SilentlyContinue
        if ($baseItem -and ($baseItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -eq 0) {
            foreach ($dir in @(Get-ChildItem -LiteralPath $base -Force -ErrorAction SilentlyContinue)) {
                if (!$dir.PSIsContainer -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                if ($dir.Name -cnotmatch '^b[0-9]+-[a-f0-9]{16}-[a-f0-9]{16}-[a-f0-9]{32}$') { continue }
                $statePath = [IO.Path]::Combine($dir.FullName, 'state.json')
                if (![IO.File]::Exists($statePath)) { continue }
                $stateItem = Get-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
                if (!$stateItem -or $stateItem.PSIsContainer -or ($stateItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                try {
                    $st = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
                    foreach ($inst in @(Optional $st 'installedFiles' @())) { Add-KnownDatSignature $knownSignatures $inst }
                } catch { }
            }
        }
    }
    if ($null -ne $script:Legacy) {
        foreach ($p in @(Optional $script:Legacy 'patches' @())) {
            foreach ($f in @(Optional $p 'files' @())) { Add-KnownDatSignature $knownSignatures $f }
        }
    }
    $orphans = @()
    foreach ($entry in @(Get-ChildItem -LiteralPath $Directory -Force -ErrorAction SilentlyContinue | Sort-Object Name)) {
        if ($entry.PSIsContainer -or ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
        $name = [string]$entry.Name
        if ($name -cnotmatch '^enshrouded_([0-9]{3})\.dat$') { continue }
        $volNum = [int]$Matches[1]
        if ($volNum -lt $liveContainers) { continue }
        $actual = FileRecord $Directory $name @($name)
        if (!$actual.existed) { continue }
        $sig = [string][long]$actual.size + ':' + ([string]$actual.sha256).ToLowerInvariant()
        if ($actual.size -eq 0 -or $knownSignatures.Contains($sig)) {
            $orphans += $actual
        }
    }
    return $orphans
}

function Test-WriteAccess([string]$Directory) {
    $name = '.enshrouded-ko-write-' + [Guid]::NewGuid().ToString('N') + '.tmp'; $path = ChildPath $Directory $name @($name)
    try {
        $stream = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None); $stream.Dispose(); [IO.File]::Delete($path)
        foreach ($n in $script:IndexNames) { $p = ChildPath $Directory $n $script:IndexNames; $stream = [IO.File]::Open($p, [IO.FileMode]::Open, [IO.FileAccess]::Write, [IO.FileShare]::ReadWrite); $stream.Dispose() }
        return $true
    } catch [UnauthorizedAccessException] { return $false } catch [Security.SecurityException] { return $false }
    finally { if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) } }
}
function Invoke-Elevated($Candidate) {
    if ($NoElevation) { throw '게임 폴더 쓰기 권한이 없습니다. 관리자 권한으로 Enshrouded_KO.cmd를 실행하세요.' }
    $admin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($admin) { throw '관리자 권한으로도 쓰지 못합니다. 파일 잠금과 읽기 전용 속성을 확인하세요.' }
    Say '        Windows 권한 확인(UAC)을 승인하면 관리자 권한으로 계속 진행합니다.' Yellow
    $elevResultPath = Join-Path ([IO.Path]::GetTempPath()) ('ensko-elev-' + [Guid]::NewGuid().ToString('N') + '.json')
    try {
        $arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Quote-Argument $PSCommandPath),'-Mode',$Mode,'-GameDirectory',(Quote-Argument $Candidate.directory),'-SteamManifestPath',(Quote-Argument $Candidate.steamManifestPath))
        if ($Offline) { $arguments += '-Offline' }
        if ($LatestUrl) { $arguments += @('-LatestUrl',(Quote-Argument $LatestUrl)) }
        $arguments += @('-NoElevation','-ElevatedChild','-ResultFile',(Quote-Argument $elevResultPath))
        $psExe = [IO.Path]::Combine($env:SystemRoot,'System32\WindowsPowerShell\v1.0\powershell.exe')
        $child = Start-Process -FilePath $psExe -ArgumentList ($arguments -join ' ') -Verb RunAs -WindowStyle Hidden -Wait -PassThru
        $childJson = $null
        if ([IO.File]::Exists($elevResultPath)) {
            $raw = [IO.File]::ReadAllText($elevResultPath, $script:Utf8NoBom)
            if (![string]::IsNullOrWhiteSpace($raw)) {
                try { $childJson = $raw | ConvertFrom-Json } catch { $childJson = $null }
            }
        }
        if ($child.ExitCode -ne 0) {
            if ($null -ne $childJson -and (Optional $childJson 'message' '')) {
                throw ([string]$childJson.message)
            }
            throw ('관리자 권한 작업이 실패했습니다. 종료 코드: ' + $child.ExitCode)
        }
        if ($null -ne $childJson) {
            $detail = ''
            if (Optional $childJson 'unchanged' $false) {
                $detail = '번역 버전: ' + [string](Optional $childJson 'catalogVersion' '') + ' (변경 없음)'
                Show-Result '이미 최신 패치가 설치되어 있습니다' '추가로 변경한 게임 파일은 없습니다.' $detail
            } elseif ($Mode -eq 'Restore') {
                Show-Result '복구 완료' '관리자 권한으로 설치 전 원본 복구를 완료했습니다.'
            } else {
                $detail = '빌드 ' + [string](Optional $childJson 'steamBuild' '') + ' / 번역 ' + [string](Optional $childJson 'applied' 0) + '개 / 누락 보완 ' + [string](Optional $childJson 'added' 0) + '개 / 사전: ' + [string](Optional $childJson 'catalogVersion' '')
                Show-Result '설치 완료' '원본 확인·최신 번역 반영·현재 빌드 동적 패치를 완료했습니다.' $detail
            }
            ($childJson | ConvertTo-Json -Depth 12)
        } else {
            Show-Result '작업 완료' '관리자 권한 작업이 정상적으로 완료되었습니다.'
        }
    } finally {
        if ([IO.File]::Exists($elevResultPath)) { try { [IO.File]::Delete($elevResultPath) } catch { } }
    }
}

function New-Work([string]$Base) {
    Assert-NoLink $Base; [void][IO.Directory]::CreateDirectory($Base)
    $folder = FullPath ([IO.Path]::Combine($Base, '.ens-ko-stage-' + [Guid]::NewGuid().ToString('N'))); Assert-NoLink $folder
    [void][IO.Directory]::CreateDirectory($folder); return $folder
}
function Remove-Work([string]$Folder, [string]$Base) {
    if (!$Folder) { return }; $p = FullPath $Folder; $b = FullPath $Base
    if (!$p.StartsWith($b + '\.ens-ko-stage-', [StringComparison]::OrdinalIgnoreCase) -or [IO.Path]::GetFileName($p) -cnotmatch '^\.ens-ko-stage-[a-f0-9]{32}$') { throw '임시 폴더 정리 경로가 올바르지 않습니다.' }
    Assert-NoLink $p
    if ([IO.Directory]::Exists($p)) {
        foreach ($entry in @(Get-ChildItem -LiteralPath $p -Recurse -Force)) { if (($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) { throw '임시 폴더에 링크가 발견되어 정리를 중단했습니다.' } }
        Remove-Item -LiteralPath $p -Recurse -Force
    }
}
function Copy-Rows([string]$Source, [string]$Target, $Rows) {
    [void][IO.Directory]::CreateDirectory($Target); $allowed = @(Managed-Names $Rows)
    foreach ($r in @($Rows)) { if ($r.existed) { [IO.File]::Copy((ChildPath $Source $r.name $allowed), (ChildPath $Target $r.name $allowed), $false) } }
    Assert-Rows $Target $Rows '복사한 파일 검증'
}
function Commit-Rows([string]$Directory, [string]$Stage, $Rows) {
    $allowed = @(Managed-Names $Rows)
    $ordered = @($Rows | Sort-Object @{Expression={ if ($_.name -ceq 'enshrouded.kfc') { 2 } elseif ($_.name -ceq 'enshrouded.kfc_resources') { 1 } else { 0 } }}, name)
    $done = 0
    try { foreach ($r in $ordered) {
        Show-FileProgress '대상 파일 적용' $done $ordered.Count $r.name
        $target = ChildPath $Directory $r.name $allowed
        if ($r.existed) {
            $source = ChildPath $Stage $r.name $allowed
            if ([IO.File]::Exists($target)) { [IO.File]::Replace($source, $target, [NullString]::Value) } elseif ([IO.Directory]::Exists($target)) { throw '파일 자리에 폴더가 있습니다.' } else { [IO.File]::Move($source, $target) }
        } else {
            if ($script:IndexNames -ccontains [string]$r.name) { throw '필수 색인 삭제는 금지됩니다.' }
            if ([IO.File]::Exists($target)) { [IO.File]::Delete($target) }
        }
        $done++; Show-FileProgress '대상 파일 적용' $done $ordered.Count $r.name
    } } finally { Clear-FileProgress '대상 파일 적용' }
}
function Validate-EngineReport($Report, [string]$Output, [string]$Directory, [string]$OriginalDirectory) {
    if ([string]$Report.status -cne 'PASS' -or @($Report.files).Count -ne 3) { throw '동적 번역 생성 결과가 올바르지 않습니다.' }
    $names = @(Managed-Names $Report.files)
    foreach ($n in $script:IndexNames) { if ($names -cnotcontains $n) { throw '생성한 필수 색인이 없습니다.' } }
    $dat = @($names | Where-Object { $_ -cmatch '^enshrouded_[0-9]{3}\.dat$' })
    if ($dat.Count -ne 1 -or [int]$Report.allocatedVolume -ne [int]([regex]::Match($dat[0], '_([0-9]{3})\.').Groups[1].Value)) { throw '생성한 데이터 파일 번호가 일치하지 않습니다.' }
    if ([IO.File]::Exists((ChildPath $Directory $dat[0] @($dat[0])))) { throw '엔진이 기존 데이터 파일을 덮어쓰려 합니다.' }
    if (@(Get-ChildItem -LiteralPath $Output -Force).Count -ne 3) { throw '생성 폴더에 예상하지 못한 파일이 있습니다.' }
    $records = @($Report.files | ForEach-Object { ExpectedRecord $_ }); Assert-Rows $Output $records '생성 파일 전체 해시 확인'
    $sourceNames = @{}
    foreach ($r in @($Report.sourceFiles)) {
        $n = [string]$r.name
        if (($script:IndexNames -cnotcontains $n -and $n -cne 'enshrouded.exe' -and $n -cnotmatch '^enshrouded_[0-9]{3}\.dat$') -or $sourceNames.ContainsKey($n)) { throw '엔진 원본 파일 목록이 올바르지 않습니다.' }
        $sourceNames[$n] = $true
        $expectedBase = if ($script:IndexNames -ccontains $n) { $OriginalDirectory } else { $Directory }
        $expected = ChildPath $expectedBase $n @($n)
        if ((FullPath ([string]$r.path)) -cne $expected) { throw '엔진이 예상한 폴더 밖의 원본을 읽었습니다.' }
        if (!(SameRecord (FileRecord $expectedBase $n @($n)) (ExpectedRecord $r))) { throw ('번역 생성 도중 원본이 변경되었습니다: ' + $n) }
    }
    foreach ($n in @('enshrouded.exe') + $script:IndexNames) { if (!$sourceNames.ContainsKey($n)) { throw ('엔진의 필수 원본 검증 기록이 없습니다: ' + $n) } }
    return $records
}
function Assert-SteamStable($Candidate, [string]$ManifestHash) {
    Assert-GameStopped
    $fresh = Candidate $Candidate.steamManifestPath $Candidate.directory
    if ([string]$fresh.steamBuild -cne [string]$Candidate.steamBuild -or $fresh.stateFlags -cne $Candidate.stateFlags -or (Get-Sha256 $Candidate.steamManifestPath) -cne $ManifestHash) { throw '작업 중 Steam 설치 정보가 변경되었습니다. 파일을 교체하지 않습니다.' }
}
function Package-Fingerprint { return (Hash-Text ($script:CatalogHash + $script:EngineHash + $script:DependencyHash + $script:SupportFingerprint)) }

function Assert-PausedUpdateBaseline($Candidate, $Installation) {
    if (!$Candidate.pausedUpdate) { return }
    if ($Installation.kind -ceq 'steam_repair') { throw 'Steam 일시 정지 상태에서 게임 본체나 백업을 확인할 수 없습니다. Steam에서 게임 파일 무결성을 검사한 뒤 다시 실행하세요.' }
    $local = $Installation.local
    if ($local) {
        Assert-Core $Candidate.directory $local.coreFiles
        Assert-Rows $Candidate.directory $local.installedFiles '일시 정지 상태 패치 확인'
    }
}

function Read-Legacy([string]$Directory, $Candidate) {
    $fullMatches = @(); $partialMatches = @()
    foreach ($p in @($script:Legacy.patches)) {
        $patched = @($p.files | ForEach-Object { ExpectedRecord $_ })
        [void](Managed-Names $patched)
        $matches = Rows-Match $Directory $patched
        $partial = $false
        foreach ($r in @($patched | Where-Object { $script:IndexNames -ccontains [string]$_.name })) { if (SameRecord (FileRecord $Directory $r.name $script:IndexNames) $r) { $partial = $true } }
        if (!$matches -and !$partial) { continue }
        $entry = [PSCustomObject]@{ patch=$p; matches=$matches; files=$patched }
        if ($matches) { $fullMatches += $entry } else { $partialMatches += $entry }
    }
    foreach ($entry in @($fullMatches) + @($partialMatches)) {
        $p = $entry.patch; $matches = $entry.matches; $patched = @($entry.files)
        if (!$matches -or [string]$Candidate.steamBuild -cne [string]$p.steamBuild) { return [PSCustomObject]@{ kind='steam_repair'; reason='legacy_build_or_mixed'; patch=$p } }
        $core = @($p.requiredOriginalFiles | Where-Object { $script:IndexNames -cnotcontains [string]$_.name })
        try { Assert-Core $Directory $core } catch { return [PSCustomObject]@{ kind='steam_repair'; reason='legacy_core_changed'; patch=$p } }
        $backupName = [string]$p.backupName
        if ($backupName -cne ('_Enshrouded_KO_Backup_' + $p.steamBuild)) { throw '이전 패치 백업 이름이 올바르지 않습니다.' }
        $folder = ChildPath $Directory $backupName @($backupName); $statePath = ChildPath $folder 'state.json' @('state.json')
        try {
            if (![IO.File]::Exists($statePath)) { throw 'backup state missing' }
            $s = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ([int]$s.schemaVersion -ne 1 -or [string]$s.steamBuild -cne [string]$Candidate.steamBuild -or @($p.acceptedBackupManifestHashes) -cnotcontains [string]$s.manifestSha256 -or !((FullPath $s.gameDirectory).Equals((FullPath $Directory), [StringComparison]::OrdinalIgnoreCase))) { throw 'legacy backup identity mismatch' }
            $originals = @($s.files); $names = @(Managed-Names $originals); $patchNames = @(Managed-Names $patched)
            if ($names.Count -ne $patchNames.Count -or @($names | Where-Object { $patchNames -cnotcontains $_ }).Count -ne 0) { throw 'legacy backup file list mismatch' }
            Assert-Rows $folder $originals '이전 패치 원본 백업 확인'
            foreach ($r in @($p.requiredOriginalFiles | Where-Object { $script:IndexNames -ccontains [string]$_.name })) {
                $saved = @($originals | Where-Object { $_.name -ceq $r.name })
                if ($saved.Count -ne 1 -or !(SameRecord $saved[0] (ExpectedRecord $r))) { throw 'legacy backup original index mismatch' }
            }
            return [PSCustomObject]@{ kind='legacy_local'; folder=$folder; originalFiles=$originals; installedFiles=$patched; coreFiles=$core; patch=$p }
        } catch { return [PSCustomObject]@{ kind='steam_repair'; reason='legacy_backup_untrusted'; patch=$p } }
    }
    return $null
}

function Detect-Installation([string]$Directory, $Candidate) {
    $active = $null; $activeError = ''
    try { $active = Read-Active $Directory } catch { $activeError = $_.Exception.Message }
    if ($activeError) { return [PSCustomObject]@{ kind='steam_repair'; active=$null; local=$null; reason=$activeError } }
    $state = Get-State $Directory $Candidate $active
    if ($state -eq 'installed') {
        return [PSCustomObject]@{ kind='adaptive_local'; active=$active; local=[PSCustomObject]@{ folder=$active.folder; originalFiles=@($active.state.originalFiles); installedFiles=@($active.state.installedFiles); coreFiles=@($active.state.coreFiles) }; reason='verified_current_build_patch' }
    }
    if ($state -eq 'partial_after_steam') { return [PSCustomObject]@{ kind='partial_after_steam'; active=$active; local=$null; reason='steam_hotfix_unchanged_resources' } }
    if ($state -eq 'steam_repair') { return [PSCustomObject]@{ kind='steam_repair'; active=$active; local=$null; reason='adaptive_build_core_or_mixed' } }
    $legacy = Read-Legacy $Directory $Candidate
    if ($legacy) { return [PSCustomObject]@{ kind=$legacy.kind; active=$active; local=$(if ($legacy.kind -eq 'legacy_local') { $legacy } else { $null }); reason='known_legacy' } }
    return [PSCustomObject]@{ kind=$state; active=$active; local=$null; reason=$(if ($state -eq 'fresh_after_steam') { 'steam_updated_original' } else { 'fresh_install' }) }
}

function Capture-Marker([string]$Base, [string]$Work) {
    $marker = ChildPath $Base 'active.json' @('active.json'); $copy = ChildPath $Work 'active-marker-before.json' @('active-marker-before.json')
    if ([IO.File]::Exists($marker)) { [IO.File]::Copy($marker, $copy, $false); return [PSCustomObject]@{ existed=$true; sha256=(Get-Sha256 $marker); copy=$copy; path=$marker } }
    return [PSCustomObject]@{ existed=$false; sha256=$null; copy=$copy; path=$marker }
}
function Restore-Marker($Marker) {
    if ($Marker.existed) {
        $temp = $Marker.path + '.rollback-' + [Guid]::NewGuid().ToString('N'); Assert-NoLink $temp
        try { [IO.File]::Copy($Marker.copy, $temp, $false); if ([IO.File]::Exists($Marker.path)) { [IO.File]::Replace($temp, $Marker.path, [NullString]::Value) } else { [IO.File]::Move($temp, $Marker.path) } } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        if ((Get-Sha256 $Marker.path) -cne $Marker.sha256) { throw '설치 기록 되돌리기 해시가 다릅니다.' }
    } elseif ([IO.File]::Exists($Marker.path)) { [IO.File]::Delete($Marker.path) }
}
function Capture-RollbackRows([string]$Directory, [string]$Rollback, $Rows, $Existing) {
    $all = @($Existing); $names = @(Managed-Names $all)
    foreach ($r in @($Rows)) {
        if ($names -cnotcontains [string]$r.name) {
            $actual = FileRecord $Directory $r.name @($r.name); $all += $actual; $names += [string]$r.name
            if ($actual.existed) { [IO.File]::Copy((ChildPath $Directory $actual.name @($actual.name)), (ChildPath $Rollback $actual.name @($actual.name)), $false) }
        }
    }
    Assert-Rows $Rollback $all '작업 전 상태 보관 검증'
    return $all
}
function Save-OriginalBackup($Candidate, [string]$Base, $Report, $OriginalRows, $InstalledRows, $CoreRows, $CatalogInfo) {
    $directory = $Candidate.directory
    $coreFingerprint = Hash-Text (($CoreRows | Sort-Object name | ConvertTo-Json -Compress -Depth 8))
    $originalFingerprint = Hash-Text (($OriginalRows | Where-Object { $script:IndexNames -ccontains [string]$_.name } | Sort-Object name | ConvertTo-Json -Compress -Depth 8))
    $folderName = 'b' + $Candidate.steamBuild + '-' + $coreFingerprint.Substring(0,16) + '-' + $originalFingerprint.Substring(0,16) + '-' + [Guid]::NewGuid().ToString('N')
    $folder = ChildPath $Base $folderName @($folderName); [void][IO.Directory]::CreateDirectory($folder)
    Copy-Rows $directory $folder $OriginalRows
    $s = [PSCustomObject]@{
        schemaVersion = 1
        installerRevision = $script:InstallerRevision
        steamBuild = [string]$Candidate.steamBuild
        gameDirectory = $directory
        createdUtc = [DateTime]::UtcNow.ToString('o')
        sourceVersion = [string]$Report.sourceVersion
        catalogSha256 = $CatalogInfo.sha256
        catalogVersion = $CatalogInfo.version
        catalogSource = $CatalogInfo.source
        engineSha256 = $script:EngineHash
        nativeDllSha256 = $script:DependencyHash
        deploymentMethod = 'dynamic'
        coreFingerprint = $coreFingerprint
        originalFingerprint = $originalFingerprint
        coreFiles = $CoreRows
        originalFiles = $OriginalRows
        installedFiles = $InstalledRows
        applied = $Report.applied
        skipped = $Report.skipped
        added = $Report.added
        skips = @($Report.skips)
    }
    $statePath = ChildPath $folder 'state.json' @('state.json'); Write-JsonAtomic $statePath $s
    return [PSCustomObject]@{ folder=$folder; marker=[PSCustomObject]@{ schemaVersion=1; folder=$folderName; stateSha256=(Get-Sha256 $statePath) } }
}

function Emit-Result($ResultObject) {
    $jsonText = $ResultObject | ConvertTo-Json -Depth 30
    if ($ElevatedChild -and $ResultFile) {
        Write-Utf8NoBomAtomic $ResultFile $jsonText
    }
    $jsonText
}

function Invoke-Manager {
    Show-Banner
    Start-Step 1 '패키지 확인' '동적 번역 엔진과 복구 지원 파일을 검사합니다.'
    Load-Package; $packageFingerprint = Package-Fingerprint
    Complete-Step 'R10 구성 파일을 확인했습니다.'

    Start-Step 2 '게임 자동 찾기' '연결되지 않은 드라이브는 건너뛰고 Steam 설치 폴더를 찾습니다.'
    $candidate = Locate-Game; $directory = $candidate.directory; $base = Backup-Base $directory
    $script:DetectedDirectory = $directory; $script:DetectedBackup = $base; $steamHash = Get-Sha256 $candidate.steamManifestPath
    Complete-Step ('Steam 빌드 ' + $candidate.steamBuild + ' / ' + $directory)

    Start-Step 3 '설치 상태 및 권한 확인' '현재 빌드와 백업·로더 충돌·쓰기 권한을 확인합니다.'
    Assert-GameStopped; $installation = Detect-Installation $directory $candidate; $kind = $installation.kind
    if ($Mode -eq 'Locate') {
        Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; gameDirectory=$directory; steamBuild=$candidate.steamBuild; currentState=$kind; needsSteamOriginalRepair=($kind -eq 'steam_repair'); installedGameFilesModified=$false })
        return
    }
    Assert-PausedUpdateBaseline $candidate $installation
    if ($candidate.pausedUpdate) { Say '        업데이트 일시 정지 상태입니다. 현재 게임 파일과 백업 상태를 확인했습니다.' Green }
    $active = $installation.active; $local = $installation.local

    if ($Mode -eq 'Restore' -and $null -eq $local -and $kind -ne 'steam_repair' -and $kind -ne 'fresh_after_steam' -and $kind -ne 'partial_after_steam') {
        Complete-Step '현재 적용된 패치가 없습니다. 이전 빌드 백업을 덮어쓰지 않습니다.'
        Show-Result '복구할 패치 없음' '현재 게임 파일을 유지했습니다.'
        Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; steamBuild=$candidate.steamBuild; unchanged=$true; changesPerformed=$false })
        return
    }
    if ($Mode -eq 'Install') { Assert-NoConflictingLoader $directory }
    if (!$TestOnly -and !(Test-WriteAccess $directory)) { Invoke-Elevated $candidate; return }
    Complete-Step $(if ($local) { '정상 원본 백업을 확인했습니다.' } elseif ($kind -eq 'partial_after_steam') { 'Steam 핫픽스에서 미변경된 리소스 파일을 백업 원본으로 복구합니다.' } elseif ($kind -eq 'steam_repair') { '구버전 백업 대신 Steam 현재 원본 검증 복구를 준비합니다.' } elseif ($kind -eq 'fresh_after_steam') { 'Steam이 업데이트한 새 원본 상태입니다.' } else { '새 설치 상태입니다.' })

    $workBase = if ($TestOnly) { FullPath ([IO.Path]::GetTempPath()) } else { $base }
    $work = $null; $lock = $null; $transactionStarted = $false; $rollbackRows = @(); $rollback = $null; $keepWork = $false; $markerBefore = $null; $report = $null; $restoredFirst = $false; $steamRepaired = $false; $testOriginalOverride = $null
    try {
        if (!$TestOnly) {
            [void][IO.Directory]::CreateDirectory($base)
            $lockName = '.Enshrouded_KO_Adaptive.lock'; $lockPath = ChildPath $directory $lockName @($lockName)
            $lock = [IO.FileStream]::new($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 4096, [IO.FileOptions]::DeleteOnClose)
        }
        Assert-SteamStable $candidate $steamHash
        $fresh = Detect-Installation $directory $candidate
        if ($fresh.kind -cne $kind) { throw '검사 후 게임 설치 상태가 변경되었습니다.' }
        if ($active -and $fresh.active.markerSha256 -cne $active.markerSha256) { throw '검사 후 설치 기록이 변경되었습니다.' }
        $work = New-Work $workBase; $rollback = [IO.Path]::Combine($work, 'rollback'); [void][IO.Directory]::CreateDirectory($rollback)
        $output = [IO.Path]::Combine($work, 'output')
        if (!$TestOnly) { $markerBefore = Capture-Marker $base $work }

        Start-Step 4 '최신 번역 확인 및 동적 패치 생성' '최신 번역 사전을 확인하고 현재 빌드에 맞춰 패치를 생성합니다.'
        $activeCatalog = Resolve-Catalog $base $work

        if ($Mode -eq 'Install' -and $kind -eq 'adaptive_local' -and
            [int](Optional $active.state 'installerRevision' 1) -ge $script:InstallerRevision -and
            [string]$active.state.catalogSha256 -ceq $activeCatalog.sha256 -and
            [string]$active.state.engineSha256 -ceq $script:EngineHash -and
            [string]$active.state.nativeDllSha256 -ceq $script:DependencyHash) {
            Complete-Step ('최신 번역 사전(' + $activeCatalog.version + ')과 동일 빌드가 이미 적용되어 있습니다.')
            Show-Result '이미 최신 패치가 설치되어 있습니다' '추가로 변경한 게임 파일은 없습니다.' ('사전 버전: ' + $activeCatalog.version + ' / 출처: ' + $activeCatalog.source)
            Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; installerRevision=$script:InstallerRevision; steamBuild=$candidate.steamBuild; unchanged=$true; changesPerformed=$false; catalogVersion=$activeCatalog.version; catalogSource=$activeCatalog.source; catalogSha256=$activeCatalog.sha256 })
            return
        }

        if ($kind -eq 'steam_repair') {
            . ([IO.Path]::Combine($script:DataRoot,'steam-repair.ps1'))
            $repair = Invoke-SteamOriginalRepair $candidate $script:DataRoot $workBase $activeCatalog.path
            if ([string]$repair.status -cne 'PASS') { throw 'Steam 최신 원본 복구가 완료되지 않았습니다.' }
            $candidate = Candidate $candidate.steamManifestPath $directory; $steamHash = Get-Sha256 $candidate.steamManifestPath
            $steamRepaired = $true; $kind = 'fresh_repaired'; $local = $null
            if ($markerBefore.existed) {
                $historyName = 'steam-repaired-active-' + [Guid]::NewGuid().ToString('N') + '.json'
                $historyPath = ChildPath $base $historyName @($historyName)
                [IO.File]::Copy($markerBefore.copy, $historyPath, $false)
                if ((Get-Sha256 $historyPath) -cne $markerBefore.sha256) { throw '이전 설치 기록의 이력 보존 검증에 실패했습니다.' }
                if ((Get-Sha256 $markerBefore.path) -cne $markerBefore.sha256) { throw 'Steam 복구 중 설치 기록이 변경되었습니다.' }
                [IO.File]::Delete($markerBefore.path)
            }
            $markerBefore = Capture-Marker $base $work
            $script:ResultState = 'steam_repaired'
            Say '        Steam 최신 원본 복구와 번역 호환성 검증을 마쳤습니다.' Green
            if ($Mode -eq 'Restore') {
                if ($markerBefore.existed) { [IO.File]::Delete($markerBefore.path) }
                Complete-Step '현재 Steam 원본을 유지하고 이전 빌드 백업은 보존했습니다.'
                Show-Result '복구 완료' 'Steam에서 현재 버전의 원본을 검증 복구했습니다.'
                Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; steamBuild=$candidate.steamBuild; steamOriginalRepair=$true; changesPerformed=$true })
                return
            }
        }

        if ($kind -eq 'partial_after_steam') {
            $origResRow = @($active.state.originalFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc_resources' })[0]
            $instResRow = @($active.state.installedFiles | Where-Object { [string]$_.name -ceq 'enshrouded.kfc_resources' })[0]
            Assert-Rows $directory @($instResRow) 'Steam 핫픽스 이전 리소스 확인'
            $partialStage = [IO.Path]::Combine($work, 'partial-restore')
            Copy-Rows $active.folder $partialStage @($origResRow)
            if (!$TestOnly) {
                $rollbackRows = @(Capture-RollbackRows $directory $rollback @($instResRow) $rollbackRows)
                Assert-SteamStable $candidate $steamHash
                $transactionStarted = $true; $script:ResultState = 'restoring_partial_resources'
                Commit-Rows $directory $partialStage @($origResRow)
                Assert-Rows $directory @($origResRow) 'Steam 핫픽스 리소스 원본 복구 확인'
                $restoredFirst = $true
                Say '        Steam 핫픽스에서 미변경된 리소스 파일을 백업 원본으로 복구했습니다.' Green
                $kind = 'fresh_after_steam'
            } else {
                Say '        검사 계획: 실제 설치에서는 백업 원본 리소스(enshrouded.kfc_resources)를 먼저 복구합니다.' Yellow
                if ($Mode -eq 'Restore') {
                    Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; testOnly=$true; changesPerformed=$false; restoreFirst=$true })
                    return
                }
                $partialOrigDir = [IO.Path]::Combine($work, 'partial-orig')
                [void][IO.Directory]::CreateDirectory($partialOrigDir)
                [IO.File]::Copy((ChildPath $directory 'enshrouded.kfc' $script:IndexNames), (ChildPath $partialOrigDir 'enshrouded.kfc' $script:IndexNames), $false)
                [IO.File]::Copy((ChildPath $partialStage 'enshrouded.kfc_resources' $script:IndexNames), (ChildPath $partialOrigDir 'enshrouded.kfc_resources' $script:IndexNames), $false)
                $testOriginalOverride = $partialOrigDir
            }
        }

        $orphanRows = @()
        if ($kind -eq 'fresh_after_steam') {
            $orphanRows = @(Find-OrphanDatRows $directory $active)
            if ($Mode -eq 'Restore') {
                if (!$TestOnly -and $orphanRows.Count -gt 0) {
                    $rollbackRows = @(Capture-RollbackRows $directory $rollback $orphanRows $rollbackRows)
                    $transactionStarted = $true; $script:ResultState = 'cleaning_orphans'
                    foreach ($orow in $orphanRows) {
                        $delStage = [IO.Path]::Combine($work, 'orphan-del')
                        Commit-Rows $directory $delStage @([PSCustomObject]@{ name=$orow.name; existed=$false; size=$null; sha256=$null })
                        Say ('        Steam 업데이트 후 미사용 패치 파일 정리: ' + $orow.name) Gray
                    }
                }
                if (!$TestOnly -and $markerBefore.existed) {
                    $historyName = 'steam-updated-active-' + [Guid]::NewGuid().ToString('N') + '.json'
                    $historyPath = ChildPath $base $historyName @($historyName)
                    [IO.File]::Copy($markerBefore.copy, $historyPath, $false)
                    if ((Get-Sha256 $historyPath) -cne $markerBefore.sha256) { throw '이전 설치 기록의 이력 보존 검증에 실패했습니다.' }
                    [IO.File]::Delete($markerBefore.path)
                }
                $transactionStarted = $false; $script:ResultState = 'complete'
                Complete-Step 'Steam이 이미 현재 버전 원본으로 갱신했습니다. 이전 백업은 보존합니다.'
                Show-Result '복구 완료' '현재 게임은 이미 Steam 원본 상태입니다.'
                Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; steamBuild=$candidate.steamBuild; unchanged=($orphanRows.Count -eq 0); orphansRemoved=$orphanRows.Count; changesPerformed=(!$TestOnly -and $orphanRows.Count -gt 0) })
                return
            }
        }

        if ($local) {
            Assert-Core $directory $local.coreFiles; Assert-Rows $directory $local.installedFiles '이전 패치 현재 파일 재확인'
            $rollbackRows = @(Capture-RollbackRows $directory $rollback $local.installedFiles @())
            $restoreStage = [IO.Path]::Combine($work, 'restore'); Copy-Rows $local.folder $restoreStage $local.originalFiles
            if (!$TestOnly) {
                Assert-SteamStable $candidate $steamHash
                $transactionStarted = $true; $script:ResultState = 'restoring_original'
                Commit-Rows $directory $restoreStage $local.originalFiles
                Assert-Rows $directory $local.originalFiles '이전 패치 원본 복구 결과 확인'; Assert-Core $directory $local.coreFiles
                $restoredFirst = $true; Say '        이전 패치를 실제 원본으로 복구하고 검증했습니다.' Green
            } else { Say '        검사 계획: 실제 설치에서는 이 백업으로 원본을 먼저 복구합니다.' Yellow }
            if ($Mode -eq 'Restore') {
                if ($TestOnly) { Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; testOnly=$true; changesPerformed=$false; restoreFirst=$true }); return }
                Assert-SteamStable $candidate $steamHash
                Start-Step 5 '원본 복구 결과 확인' '설치 전 파일과 현재 핵심 파일이 모두 일치하는지 확인합니다.'
                Assert-Rows $directory $local.originalFiles; Assert-Core $directory $local.coreFiles
                if ($markerBefore.existed) { [IO.File]::Delete($markerBefore.path) }
                $transactionStarted = $false; $script:ResultState = 'complete'
                Start-Step 6 '마무리' '원본 백업은 다음 확인을 위해 그대로 보존합니다.'
                Show-Result '복구 완료' '현재 빌드의 설치 전 원본으로 정확히 복구했습니다.'
                Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; steamBuild=$candidate.steamBuild; restoreFirst=$true; changesPerformed=$true })
                return
            }
        }

        if ($Mode -eq 'Install' -and !$TestOnly) {
            $orphanRows = @(Find-OrphanDatRows $directory $active)
            if ($orphanRows.Count -gt 0) {
                $rollbackRows = @(Capture-RollbackRows $directory $rollback $orphanRows $rollbackRows)
                $transactionStarted = $true; $script:ResultState = 'cleaning_orphans'
                $delStage = [IO.Path]::Combine($work, 'orphan-del')
                foreach ($orow in $orphanRows) {
                    Commit-Rows $directory $delStage @([PSCustomObject]@{ name=$orow.name; existed=$false; size=$null; sha256=$null })
                    Say ('        이전 패치가 남긴 미참조 데이터 정리: ' + $orow.name) Gray
                }
            }
        }

        $originalDirectory = if ($TestOnly -and $testOriginalOverride) { $testOriginalOverride } elseif ($TestOnly -and $local) { $local.folder } else { $directory }
        Load-Engine
        $dllPath = [IO.Path]::Combine($script:DataRoot, 'libzstd.dll')
        $json = ''
        try {
            if ($TestOnly -and $testOriginalOverride) {
                $json = [EnsKo.Engine]::BuildFromOriginal($directory, $output, $activeCatalog.path, $dllPath, $testOriginalOverride)
            } elseif ($TestOnly -and $local) {
                $json = [EnsKo.Engine]::BuildFromOriginal($directory, $output, $activeCatalog.path, $dllPath, $local.folder)
            } else {
                $json = [EnsKo.Engine]::Build($directory, $output, $activeCatalog.path, $dllPath)
            }
        } catch {
            $msg = $_.Exception.Message
            if ($msg -like '*Too many changed source entries*') {
                throw '게임 대규모 업데이트로 공식 문구가 크게 바뀌었거나 기록 없는 패치가 남아 있습니다. Steam에서 게임 파일 무결성 검사를 실행한 뒤 다시 시도하거나 최신 번역 사전 업데이트를 기다려 주세요.'
            }
            throw
        }
        $report = $json | ConvertFrom-Json
        $applyRows = @(Validate-EngineReport $report $output $directory $originalDirectory)
        $coreRows = @($report.sourceFiles | Where-Object { $script:IndexNames -cnotcontains [string]$_.name } | ForEach-Object { [PSCustomObject]@{ name=$_.name; size=[long]$_.size; sha256=[string]$_.sha256 } })
        Assert-Core $directory $coreRows

        $reusePct = [Math]::Round([double]$report.reuseFraction * 100.0, 2)
        Complete-Step ('동적 생성 완료 / 적용 ' + $report.applied + '개 / 호환율 ' + $reusePct + '% / 스킵 ' + $report.skipped + '개 / 누락 보완 ' + $report.added + '개')
        if ($TestOnly) {
            [void](Show-Result '검사 완료' '현재 버전용 동적 생성·검증을 마쳤습니다. 게임과 백업은 변경하지 않았습니다.')
            Emit-Result ([PSCustomObject]@{ status='PASS'; mode=$Mode; testOnly=$true; steamBuild=$candidate.steamBuild; changesPerformed=$false; restoreFirst=($null -ne $local); catalogVersion=$activeCatalog.version; catalogSource=$activeCatalog.source; catalogSha256=$activeCatalog.sha256; report=$report })
            return
        }

        Start-Step 5 '백업 저장 및 패치 적용' '검증된 원본을 백업하고 동적 생성한 한국어 패치를 적용합니다.'
        $rollbackRows = @(Capture-RollbackRows $directory $rollback $applyRows $rollbackRows)
        $originalRows = @(); foreach ($r in $applyRows) { $originalRows += FileRecord $directory $r.name @($r.name) }
        $saved = Save-OriginalBackup $candidate $base $report $originalRows $applyRows $coreRows $activeCatalog; $script:DetectedBackup = $saved.folder
        Assert-SteamStable $candidate $steamHash; Assert-Core $directory $coreRows
        Assert-Rows $directory $originalRows '최종 적용 직전 원본 재확인'
        [void](Validate-EngineReport $report $output $directory $directory)
        Load-Package; if ((Package-Fingerprint) -cne $packageFingerprint) { throw '작업 중 패키지 파일이 변경되었습니다.' }
        if ((Get-Sha256 $activeCatalog.path) -cne $activeCatalog.sha256) { throw '작업 중 번역 사전 파일이 변경되었습니다.' }
        $transactionStarted = $true; $script:ResultState = 'applying'
        Commit-Rows $directory $output $applyRows
        Complete-Step '새 데이터와 색인을 원자적으로 적용했습니다.'

        Start-Step 6 '최종 검증' '적용된 파일과 핵심 원본을 검증한 뒤 설치 기록을 갱신합니다.'
        Assert-Rows $directory $applyRows '최신 패치 적용 결과'; Assert-Core $directory $coreRows; Assert-SteamStable $candidate $steamHash
        Write-JsonAtomic (ChildPath $base 'active.json' @('active.json')) $saved.marker
        $transactionStarted = $false; $script:ResultState = 'complete'
        Complete-Step ('설치 기록 갱신 완료 (슬롯 ' + ([int]$report.allocatedVolume).ToString('000') + ')')
        Show-Result '설치 완료' '원본 확인·최신 번역 반영·현재 빌드 동적 패치를 마쳤습니다.' ('빌드 ' + $candidate.steamBuild + ' / 번역 ' + $report.applied + '개 / 호환율 ' + $reusePct + '% / 사전: ' + $activeCatalog.version + ' (' + $activeCatalog.source + ')')
        Emit-Result ([PSCustomObject]@{
            status = 'PASS'
            mode = $Mode
            installerRevision = $script:InstallerRevision
            steamBuild = $candidate.steamBuild
            gameDirectory = $directory
            backupDirectory = $saved.folder
            changesPerformed = $true
            restoredPreviousPatchFirst = $restoredFirst
            steamOriginalRepair = $steamRepaired
            deploymentMethod = 'dynamic'
            catalogVersion = $activeCatalog.version
            catalogSource = $activeCatalog.source
            catalogSha256 = $activeCatalog.sha256
            allocatedVolume = [int]$report.allocatedVolume
            applied = [int]$report.applied
            skipped = [int]$report.skipped
            added = [int]$report.added
            reuseFraction = [double]$report.reuseFraction
        })
    } catch {
        $failure = $_.Exception.Message
        if ($transactionStarted) {
            Say '  오류가 발생하여 작업을 시작하기 전 상태로 되돌립니다.' Yellow; $script:ResultState = 'rolling_back'
            try {
                Commit-Rows $directory $rollback $rollbackRows
                Assert-Rows $directory $rollbackRows '이전 상태 되돌리기 검증'
                Restore-Marker $markerBefore
                $script:ResultState = 'rolled_back'
                $failure += ' 이전 파일과 설치 기록까지 정확히 되돌렸습니다.'
            } catch {
                $keepWork = $true; $script:ResultState = 'rollback_failed'
                $failure += ' 자동 복구를 완료하지 못했습니다. 보존한 임시 폴더: ' + $work + ' / ' + $_.Exception.Message
            }
        }
        throw $failure
    } finally {
        if (!$keepWork -and $work) { try { Remove-Work $work $workBase } catch { Say ('  임시 파일 정리 보류: ' + $_.Exception.Message) Yellow } }
        if ($lock) { $lock.Dispose() }
    }
}

try { Invoke-Manager } catch {
    $script:ExitCode = 1
    $errMsg = $_.Exception.Message
    if ($ElevatedChild -and $ResultFile) {
        try {
            $errJson = ([PSCustomObject]@{ status='FAIL'; mode=$Mode; step=$script:CurrentStep; message=$errMsg; engineUpdateRequired=$script:EngineUpdateRequired; recommendedCmdUrl=$script:RecommendedCmdUrl } | ConvertTo-Json -Depth 8)
            Write-Utf8NoBomAtomic $ResultFile $errJson
        } catch { }
    }
    if ($Mode -eq 'Locate') {
        [PSCustomObject]@{ status='FAIL'; mode=$Mode; message=$errMsg; installedGameFilesModified=$false } | ConvertTo-Json -Depth 8
    } elseif (!$ElevatedChild) {
        Clear-FileProgress '작업 중단'; Say ''; Say ' ============================================================' Red
        Say ('  작업 중단 - ' + $script:CurrentStep + '/6 단계') Red
        Say ('  사유: ' + $errMsg) White
        if ($script:ResultState -eq 'before_apply') { Say '  게임 파일 교체를 시작하지 않았습니다.' }
        if ($script:ResultState -eq 'rollback_failed') { Say '  게임을 실행하지 말고 위 백업·임시 폴더와 오류 내용을 보관하세요.' Yellow }
        elseif ($script:EngineUpdateRequired) { Say '  안내된 주소에서 새 Enshrouded_KO.cmd를 내려받아 실행하세요.' Yellow }
        else { Say '  위 사유를 해결한 뒤 같은 Enshrouded_KO.cmd를 다시 실행하세요.' Yellow }
        Say ' ============================================================' Red
    }
}
exit $script:ExitCode
