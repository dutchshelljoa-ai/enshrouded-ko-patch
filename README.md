# Enshrouded 한국어 동적 자동 패치 (R10)

게임이 업데이트될 때마다 패치 파일을 다시 받거나 제작자가 매번 리빌드할 필요 없이, **유저 PC에 설치된 최신 Enshrouded(`enshrouded.kfc`)를 직접 분석해 한국어 패치를 동적 생성**하고 **GitHub에서 최신 번역 사전만 자동 수신**하는 단일 `.cmd` 배포 프로젝트입니다.

---

## 유저용 사용 방법

1. [Releases](../../releases/latest)에서 **`Enshrouded_KO.cmd`**(약 2MB)를 한 번만 내려받습니다.
2. Enshrouded 게임을 완전히 종료한 뒤 `Enshrouded_KO.cmd`를 실행합니다.
3. 메뉴에서 원하는 작업을 선택합니다:
   - **`1. 패치 설치 / 업데이트`**: GitHub에서 최신 번역 사전(`translations.json.gz`, ~950KB)을 확인해 내려받은 뒤, 현재 설치된 Steam 게임 빌드에 맞춰 한국어 패치를 자동 생성·적용합니다.
   - **`2. 원본 복구`**: 설치 전 보관된 백업(`_Enshrouded_KO_Adaptive`)으로 정확히 되돌립니다.
   - **`3. 오프라인 설치`**: 인터넷 연결 없이 CMD 내부에 내장된 번역 사전으로 적용합니다.
4. Steam 라이브러리 → `Enshrouded` 우클릭 → `속성` → `일반` → 언어를 **한국어**로 설정한 뒤 실행합니다.

### 게임 업데이트 또는 번역 수정이 나왔을 때
- **새 CMD를 다시 다운로드할 필요 없이** 기존에 받아둔 `Enshrouded_KO.cmd`를 다시 실행해 **`1번`**만 누르면 됩니다.
- **소규모 게임 업데이트/핫픽스:** 원문·인자·공식 한국어 기준이 일치하는 교정을 자동으로 이관하며(최소 호환율 80%), 변경되거나 새로 추가된 문구는 최신 공식 번역을 유지합니다.
- **대규모 포맷 변경(호환율 80% 미만):** 게임 파일을 건드리지 않고 안전하게 중단하며, 최신 번역 사전 또는 새 엔진 업데이트를 안내합니다.

### CLI 옵션
```bat
Enshrouded_KO.cmd -Install -NoPause
Enshrouded_KO.cmd -Install -Offline -NoPause
Enshrouded_KO.cmd -Restore -NoPause
Enshrouded_KO.cmd -Install -TestOnly -NoPause
Enshrouded_KO.cmd -ExportSource "C:\export_folder"
```

---

## 보안 및 라이선스

- **원격 코드 실행 없음:** GitHub에서는 오직 순수 번역 데이터(`latest.json`, `translations.json.gz`)만 내려받으며, 압축 및 해제 후 SHA-256 해시와 JSON 스키마를 검증합니다. 실행 코드(`manage.ps1`, `engine.cs`, `steam-repair.ps1`, `libzstd.dll`)는 모두 `Enshrouded_KO.cmd` 내부에 고정되어 SHA-256으로 보호됩니다.
- **오프라인 안전 폴백:** 네트워크 오류나 검증 실패 시 로컬 캐시 또는 내장 번역 사전으로 자동 폴백합니다.
- **라이선스:** 동적 KFC4 패치 엔진(`src/engine.cs`) 및 설치 관리 스크립트는 GNU GPL v3(`LICENSE`), 번들된 Zstandard 1.5.7(`vendor/libzstd.dll`)은 BSD 라이선스(`ZSTANDARD-LICENSE.txt`)를 따릅니다. 자세한 출처는 `THIRD_PARTY_NOTICES.txt`를 참고하세요.

---

## 제작자용 번역 업데이트 방법

번역 수정이나 대규모 패치 대응으로 `catalog/translations.json`만 갱신하는 경우, 리빌드/재업로드 없이 아래 명령 한 줄로 GitHub에 배포할 수 있습니다.

```powershell
powershell -ExecutionPolicy Bypass -File tools\Publish-Catalog.ps1 -CatalogVersion "2026.12.20-r9" -Notes "신규 DLC 번역 추가 및 오탈자 수정"
```

엔진 자체(`src/engine.cs`, `src/manage.ps1` 등)를 수정해 새 `Enshrouded_KO.cmd`를 빌드할 때는 다음을 실행합니다:

```powershell
powershell -ExecutionPolicy Bypass -File tools\Build-Release.ps1 -RepoOwner "<GITHUB_OWNER>" -CatalogVersion "2026.12.20-r9"
```
