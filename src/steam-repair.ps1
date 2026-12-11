# Steam recovery sidecar. Dot-source from manage.ps1; never restores an old KFC.
# Existing Steam is asked to validate AppID 1203620. No game launch command.
# Protocol reference: https://developer.valvesoftware.com/wiki/Steam_browser_protocol
# The VDC page was inaccessible (anti-bot/403) during implementation. This URI
# dispatch is guarded by observed state/original proof, not assumed success.
# Valve's documented repair workflow:
# https://help.steampowered.com/en/faqs/view/0C48-FCBD-DA71-93EB
# Actual Steam validation/download was NOT executed during development tests.
# Host helpers: FullPath, Assert-NoLink, Assert-GameStopped, Get-Sha256, Say,
# Load-Engine, New-Work, Remove-Work, Validate-EngineReport.

$ProgressPreference='SilentlyContinue'

function SteamRepair-ClearWaitDisplay {
    $script:SteamWaitDisplayReason=$null
    $script:SteamWaitDisplayAt=$null
}
function SteamRepair-ShowWait([string]$Reason,[int]$Elapsed,[DateTime]$Now) {
    if ((Get-Variable -Name Mode -ValueOnly -ErrorAction SilentlyContinue) -eq 'Locate') { return }
    if ($null -ne $script:SteamWaitDisplayAt -and $script:SteamWaitDisplayReason -ceq $Reason -and ($Now-$script:SteamWaitDisplayAt).TotalSeconds -lt 30) { return }
    $script:SteamWaitDisplayReason=$Reason
    $script:SteamWaitDisplayAt=$Now
    Say ('        [WAIT] {0} | {1}초 경과 (최대 30분)' -f $Reason,$Elapsed) Yellow
}

function SteamRepair-Now { return [DateTime]::UtcNow }
function SteamRepair-Wait { Start-Sleep -Milliseconds 3000 }
function SteamRepair-AcfValue([string]$Text,[string]$Name,[switch]$OptionalValue) {
    $match=[regex]::Match($Text,'"'+[regex]::Escape($Name)+'"\s*"([^"\r\n]*)"','IgnoreCase')
    if(!$match.Success){if($OptionalValue){return $null};throw ('Steam 설치 정보가 불완전합니다: '+$Name)}
    return $match.Groups[1].Value
}
function Read-SteamRepairState($Candidate) {
    $acf=FullPath ([string]$Candidate.steamManifestPath); Assert-NoLink $acf
    if([IO.Path]::GetFileName($acf) -ine 'appmanifest_1203620.acf' -or [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($acf)) -ine 'steamapps'){throw 'Enshrouded Steam 설치 정보 경로가 올바르지 않습니다.'}
    $text=[IO.File]::ReadAllText($acf,[Text.Encoding]::UTF8)
    if((SteamRepair-AcfValue $text 'appid') -cne '1203620'){throw '다른 게임의 Steam 설치 정보입니다.'}
    $build=SteamRepair-AcfValue $text 'buildid'; $flags=SteamRepair-AcfValue $text 'StateFlags'; $install=SteamRepair-AcfValue $text 'installdir'
    if($build -cnotmatch '^[0-9]+$' -or $flags -cnotmatch '^[0-9]+$' -or !$install -or $install -match '[\\/:]' -or $install -in @('.','..')){throw 'Steam 설치 정보의 빌드/상태/폴더가 올바르지 않습니다.'}
    $directory=FullPath ([IO.Path]::Combine([IO.Path]::GetDirectoryName($acf),'common',$install)); Assert-NoLink $directory
    if(!$directory.Equals((FullPath ([string]$Candidate.directory)),[StringComparison]::OrdinalIgnoreCase)){throw '검사 도중 Steam 게임 설치 위치가 변경되었습니다. 새 위치에서 설치를 다시 시작하세요.'}
    $update=SteamRepair-AcfValue $text 'UpdateResult' -OptionalValue
    if($null -ne $update -and $update -cnotmatch '^[0-9]+$'){throw 'Steam 검증 결과 코드가 올바르지 않습니다.'}
    return [PSCustomObject]@{candidate=[PSCustomObject]@{directory=$directory;steamBuild=$build;steamManifestPath=$acf};flags=[uint64]$flags;updateResult=$(if($null -eq $update){$null}else{[uint32]$update});manifestSha256=(Get-Sha256 $acf)}
}
function SteamRepair-ResolveSteamExecutable($Candidate) {
    $roots=New-Object 'Collections.Generic.List[string]'
    $acf=FullPath ([string]$Candidate.steamManifestPath)
    $roots.Add([IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($acf)))
    foreach($entry in @(@{key='HKCU:\Software\Valve\Steam';property='SteamPath'},@{key='HKLM:\SOFTWARE\Valve\Steam';property='InstallPath'},@{key='HKLM:\SOFTWARE\WOW6432Node\Valve\Steam';property='InstallPath'})){
        try{$value=(Get-ItemProperty -LiteralPath $entry.key -ErrorAction Stop).PSObject.Properties[$entry.property].Value;if($value){$roots.Add([string]$value)}}catch{}
    }
    foreach($root in $roots){
        try{$path=FullPath ([IO.Path]::Combine($root,'steam.exe'));Assert-NoLink $path;if([IO.File]::Exists($path)){return $path}}catch{}
    }
    throw '설치된 Steam 실행 파일을 찾지 못했습니다. Steam을 실행한 뒤 설치.cmd를 다시 실행하세요.'
}
function SteamRepair-Request([string]$SteamExecutable) {
    $exe=FullPath $SteamExecutable; Assert-NoLink $exe
    if([IO.Path]::GetFileName($exe) -ine 'steam.exe' -or ![IO.File]::Exists($exe)){throw '기존 Steam 실행 파일 경로가 올바르지 않습니다.'}
    # Deliberately no -applaunch, run, rungameid, game EXE, or undocumented
    # -validate switch. Completion is established by the checks below.
    Start-Process -FilePath $exe -ArgumentList 'steam://validate/1203620' -WindowStyle Hidden -ErrorAction Stop | Out-Null
}
function SteamRepair-KnownOriginal([string]$Directory,[string]$Build,[string]$DataRoot) {
    $path=FullPath ([IO.Path]::Combine($DataRoot,'legacy-manifests.json')); Assert-NoLink $path
    if(![IO.File]::Exists($path)){throw '원본 복구 기준 파일이 없습니다: legacy-manifests.json'}
    $manifest=[IO.File]::ReadAllText($path,[Text.Encoding]::UTF8)|ConvertFrom-Json
    $property=$manifest.PSObject.Properties['currentOriginal']
    if(!$property -or !$property.Value){throw '현재 빌드 원본 복구 기준이 없습니다.'}
    $original=$property.Value
    if([string]$original.steamBuild -cne $Build){return [PSCustomObject]@{knownBuild=$false;matches=$false;sourceFiles=@()}}
    $required=@('enshrouded.exe','enshrouded.kfc','enshrouded.kfc_resources','enshrouded_054.dat')
    if(@($original.files).Count -ne 4){throw '현재 빌드의 원본 기준 파일 개수가 올바르지 않습니다.'}
    $seen=@{}; $records=@(); $matches=$true
    foreach($row in @($original.files)){
        $name=[string]$row.name
        if($required -cnotcontains $name -or $seen.ContainsKey($name) -or [string]$row.sha256 -cnotmatch '^[a-f0-9]{64}$' -or [long]$row.size -lt 0){throw '현재 빌드의 원본 기준 해시가 올바르지 않습니다.'}
        $seen[$name]=$true; $file=FullPath ([IO.Path]::Combine($Directory,$name));Assert-NoLink $file
        if(![IO.File]::Exists($file)){$matches=$false;continue}
        $info=Get-Item -LiteralPath $file -Force; $hash=Get-Sha256 $file
        $after=Get-Item -LiteralPath $file -Force
        if($info.Length -ne $after.Length -or $info.LastWriteTimeUtc -ne $after.LastWriteTimeUtc){throw 'Steam이 원본을 교체 중입니다. 완료를 기다립니다.'}
        $records+=[PSCustomObject]@{name=$name;path=$file;size=[long]$after.Length;sha256=$hash}
        if([long]$row.size -ne $after.Length -or [string]$row.sha256 -cne $hash){$matches=$false}
    }
    return [PSCustomObject]@{knownBuild=$true;matches=$matches;sourceFiles=$records}
}
function SteamRepair-Probe([string]$Directory,[string]$DataRoot,[string]$WorkBase,[string]$CatalogPath='') {
    $work=$null
    try{
        Load-Engine
        $work=New-Work $WorkBase; $output=[IO.Path]::Combine($work,'steam-original-probe')
        $catalog=if([string]::IsNullOrWhiteSpace($CatalogPath)){[IO.Path]::Combine($DataRoot,'translations.json')}else{FullPath $CatalogPath}
        Assert-NoLink $catalog
        $json=[EnsKo.Engine]::Build($Directory,$output,$catalog,([IO.Path]::Combine($DataRoot,'libzstd.dll')))
        $report=$json|ConvertFrom-Json
        [void](Validate-EngineReport $report $output $Directory $Directory)
        if([string]$report.status -cne 'PASS' -or [double]$report.reuseFraction -lt 0.8 -or [string]$report.hashAlgorithmSelfTest -notlike 'PASS:*'){throw '현재 원본의 번역 재생성 호환성 검사에 실패했습니다.'}
        return [PSCustomObject]@{status='PASS';sourceVersion=[string]$report.sourceVersion;sourceFiles=@($report.sourceFiles);matchedCatalogRows=[int]$report.matchedCatalogRows;catalogRows=[int]$report.catalogRows;reuseFraction=[double]$report.reuseFraction;hashAlgorithmSelfTest=[string]$report.hashAlgorithmSelfTest}
    }finally{if($work){Remove-Work $work $WorkBase}}
}
function Invoke-SteamOriginalRepair($Candidate,[string]$DataRoot,[string]$WorkBase,[string]$CatalogPath='') {
    if(Get-Variable -Name TestOnly -ValueOnly -ErrorAction SilentlyContinue){throw '검사 모드에서는 Steam 복구를 실행하지 않습니다.'}
    Assert-GameStopped
    $data=FullPath $DataRoot; Assert-NoLink $data; $workBasePath=FullPath $WorkBase;Assert-NoLink $workBasePath
    $initial=Read-SteamRepairState $Candidate
    $initialKnown=SteamRepair-KnownOriginal $initial.candidate.directory $initial.candidate.steamBuild $data
    # Exact current original is already present: no delayed URI operation can
    # unexpectedly begin after returning to installation.
    if($initial.flags -eq 4 -and $initial.updateResult -eq 0 -and $initialKnown.matches){
        $probe=SteamRepair-Probe $initial.candidate.directory $data $workBasePath $CatalogPath
        return [PSCustomObject]@{status='PASS';candidate=$initial.candidate;sourceFiles=$probe.sourceFiles;sourceVersion=$probe.sourceVersion;verification='known_current_original_already_present';steamValidationRequested=$false;gameLaunched=$false;actualSteamDownloadTested=$false}
    }
    $steam=SteamRepair-ResolveSteamExecutable $initial.candidate
    Say '  Steam에서 현재 게임 파일의 무결성 검사와 복구를 시작합니다.' Yellow
    Say '  Steam 로그인이나 확인 창이 나오면 Steam에서 완료해 주세요. 게임은 실행하지 않습니다.'
    Say '  이전 빌드의 백업을 덮어쓰지 않고 Steam이 제공하는 현재 원본을 받습니다.'
    SteamRepair-Request $steam
    $started=SteamRepair-Now; $deadline=$started.AddMinutes(30); $observedBusy=($initial.flags -ne 4)
    $stableSince=$null; $stableHash=''; $lastProof=$started.AddSeconds(-60); $lastReason='Steam 검사 시작/완료 신호 대기'
    SteamRepair-ClearWaitDisplay
    try{
        while((SteamRepair-Now) -lt $deadline){
            Assert-GameStopped
            $now=SteamRepair-Now
            $state=$null
            try{$state=Read-SteamRepairState $initial.candidate}catch{$stableSince=$null;$stableHash='';$lastReason=$_.Exception.Message}
            if($state){
                if($state.flags -ne 4){$observedBusy=$true;$stableSince=$null;$stableHash='';$lastReason='Steam이 검사하거나 현재 원본을 내려받고 있습니다.'}
                else{
                    if($stableHash -cne $state.manifestSha256){$stableHash=$state.manifestSha256;$stableSince=$now}
                    if($observedBusy -and $null -ne $state.updateResult -and $state.updateResult -ne 0){throw ('Steam 검증/복구에 실패했습니다. UpdateResult='+$state.updateResult+'. Steam의 다운로드 오류를 해결한 뒤 Enshrouded_KO.cmd를 다시 실행하세요.')}
                    if($null -ne $stableSince -and ($now-$stableSince).TotalSeconds -ge 10 -and $null -ne $state.updateResult -and $state.updateResult -eq 0 -and ($now-$lastProof).TotalSeconds -ge 30){
                        $lastProof=$now
                        $known=$null
                        try{$known=SteamRepair-KnownOriginal $state.candidate.directory $state.candidate.steamBuild $data}catch{$lastReason=$_.Exception.Message}
                        if($known){
                            if($known.knownBuild -and !$known.matches){$lastReason='현재 빌드 원본 해시가 아직 복원되지 않았습니다.'}
                            elseif(!$known.knownBuild -and !$observedBusy){$lastReason='새 빌드의 Steam 검증 상태 전이를 아직 확인하지 못했습니다.'}
                            else{
                                $probe=$null
                                try{$probe=SteamRepair-Probe $state.candidate.directory $data $workBasePath $CatalogPath}catch{throw ('Steam 상태는 완료지만 안전한 원본 호환성을 확인하지 못했습니다. 패치를 적용하지 않습니다: '+$_.Exception.Message)}
                                $after=Read-SteamRepairState $state.candidate
                                if($after.flags -ne 4 -or $null -eq $after.updateResult -or $after.updateResult -ne 0 -or $after.manifestSha256 -cne $state.manifestSha256){$stableSince=$null;$stableHash='';$lastReason='원본 확인 중 Steam 상태가 바뀌어 다시 기다립니다.'}
                                else{
                                    Say '  Steam 현재 원본 복구와 번역 재생성 검증을 통과했습니다.' Green
                                    return [PSCustomObject]@{status='PASS';candidate=$after.candidate;sourceFiles=$probe.sourceFiles;sourceVersion=$probe.sourceVersion;verification=$(if($known.knownBuild){'known_current_original_four_hashes_and_engine'}else{'observed_steam_transition_and_engine_compatibility'});observedBusy=$observedBusy;steamValidationRequested=$true;protocol='steam://validate/1203620';elapsedSeconds=[int](($now-$started).TotalSeconds);matchedCatalogRows=$probe.matchedCatalogRows;catalogRows=$probe.catalogRows;reuseFraction=$probe.reuseFraction;gameLaunched=$false;actualSteamDownloadTested=$false}
                                }
                            }
                        }
                    }
                }
            }
            $elapsed=[int](($now-$started).TotalSeconds)
            SteamRepair-ShowWait $lastReason $elapsed $now
            SteamRepair-Wait
        }
        throw ('30분 안에 Steam 원본 복구 완료를 확인하지 못했습니다. 게임에 패치를 적용하지 않았습니다. 마지막 상태: '+$lastReason+' Steam의 다운로드·로그인·확인 창을 확인하고 Enshrouded_KO.cmd를 다시 실행하세요.')
    }finally{SteamRepair-ClearWaitDisplay}
}
