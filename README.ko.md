<p align="right">
  <a href="README.md">English</a> | <a href="README.zh-CN.md">简体中文</a> | <a href="README.zh-TW.md">繁體中文</a> | <a href="README.ja.md">日本語</a> | <strong>한국어</strong>
</p>

# Capso

**macOS를 위한 무료 오픈소스 스크린샷 및 주석 도구 — OCR, 꾸미기, 비파괴 화면 녹화까지 내장**

Swift 6.0, SwiftUI, Metal로 만든 네이티브 CleanShot X 대안입니다. macOS 15.0 이상을 지원합니다.

[![macOS 15+](https://img.shields.io/badge/macOS-15.0%2B-blue)](https://www.apple.com/macos/)
[![Swift 6.0](https://img.shields.io/badge/Swift-6.0-orange)](https://swift.org)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/lzhgus/Capso?style=social)](https://github.com/lzhgus/Capso/stargazers)

<p align="center">
  <a href="https://www.producthunt.com/products/capso?embed=true&utm_source=badge-top-post-badge&utm_medium=badge&utm_campaign=badge-capso" target="_blank" rel="noopener noreferrer"><img alt="Capso - Free open-source screenshot &amp; screen recorder for Mac | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/top-post-badge.svg?post_id=1120330&theme=light&period=daily&t=1776201173308"></a>
</p>

<p align="center">
  <img src=".github/assets/hero.gif" alt="Capso 데모" width="720">
</p>

<p align="center">
  <a href="https://github.com/lzhgus/Capso/releases/latest"><strong>다운로드 &rarr;</strong></a> &nbsp;&bull;&nbsp;
  <a href="https://x.com/lzhgus">@lzhgus 팔로우</a> &nbsp;&bull;&nbsp;
  <a href="#기능">기능</a> &nbsp;&bull;&nbsp;
  <a href="#소스에서-빌드하기">소스에서 빌드하기</a>
</p>

---

## 다운로드

[**GitHub Releases →**](https://github.com/lzhgus/Capso/releases/latest) 에서 최신 서명 및 공증 완료 DMG를 내려받을 수 있습니다.

또는 Homebrew로 설치할 수 있습니다.

```bash
brew install --cask capso
```

또는 [소스에서 직접 빌드](#소스에서-빌드하기) 할 수 있습니다.

> 화면 녹화, 카메라, 마이크 권한이 필요합니다. 처음 사용할 때 앱이 안내합니다.

> **제작자의 다른 앱:** [MacQuit](https://lzhgus.com/app/macquit)은 실행 중인 Mac 앱을 메뉴 막대에서 종료, 강제 종료하고 관리하는 앱입니다. [Shiguang 拾光](https://shiguang.lzhgus.com/)은 눈에 띄는 차이 없이 사진 용량을 줄여 주는 사진 뷰어입니다. [Daydreamer](https://lzhgus.com/app/daydreamer)는 눈 휴식과 집중을 돕는 오픈 소스 macOS 앱입니다. 모든 앱은 [lzhgus.com](https://lzhgus.com/)에서 볼 수 있습니다.

---

## 왜 오픈소스인가요?

쓸 만한 macOS 스크린샷 도구는 대부분 유료입니다. CleanShot X는 $29, Cap (cap.so)은 $58입니다. 둘 다 훌륭한 앱이지만, 이런 핵심 생산성 기능이 꼭 유료여야 할 이유는 없다고 생각했습니다.

Capso는 그에 대한 우리의 답입니다. **완전한 네이티브 경험과 풍부한 기능을 제공하는 무료 대안**이며, 공개적으로 개발됩니다. CaptureKit, AnnotationKit, OCRKit 같은 핵심 기능은 독립적인 SPM 패키지로 구성되어 있어 여러분의 앱에도 그대로 가져다 쓸 수 있습니다.

Capso는 macOS 커뮤니티에 대한 환원이자, 현대적인 Swift 6 모듈형 앱이 어떤 모습일 수 있는지 보여주는 예시입니다.

---

## 기능

### 스마트 스크린샷 및 화면 녹화
- 새로 설치하면 스크린샷 **⌥⇧1**과 화면 녹화 **⌥⇧2** 두 가지 전역 단축키가 기본으로 설정됩니다. 업데이트 시에는 기존 단축키 설정이 유지됩니다.
- 윈도우를 클릭하거나 드래그하여 영역을 선택합니다. **F**를 누르면 포인터가 있는 화면 전체가 선택됩니다. 스크린샷에서 **긴 캡처**를 선택하면 같은 영역으로 스크롤 캡처나 자막 이어 붙이기를 시작할 수 있습니다.
- **13×13 픽셀 돋보기 & 실시간 색상 추출** — 영역 선택 중 실시간 sRGB HEX / RGB 값 표시 (`Tab` 형식 전환, `⌘C` 복사)
- **픽셀 단위 미세 조정** — 드래그 및 방향키(`1pt` / `⇧` `10pt`)로 선택 영역 미세 이동, 화면 비율·고정 크기 프리셋, 세션별 꾸미기 토글 지원
- **인라인 주석** — 저장 또는 복사 전에 화살표(4종 스타일), 도형, 텍스트, 하이라이트, 돋보기, 픽셀화를 바로 추가

### 스크린샷
- **영역 캡처** — 드래그하는 동안 크기와 픽셀 돋보기를 실시간으로 표시. **R** 키로 1:1, 16:9, 1920 × 1080 pt, 사용자 지정 프리셋을 전환
- **전체 화면 & 윈도우 캡처** — 원클릭 전체 화면 또는 스마트 스냅 윈도우 캡처
- **스크롤 캡처** — 긴 웹페이지, 채팅 스레드, 문서를 한 장의 이미지로 이어 붙이기
- **자막 이어 붙이기** — 화면 영역이나 동영상 파일을 선택하고 첫 프레임 아래에 자막 이미지를 추가합니다. 수동 추가와 기기 내 OCR 자동 인식을 전환하고, 순서를 바꾸거나 삭제한 뒤 PNG로 저장할 수 있습니다.
- **Quick Access** — 복사, 저장, 주석, OCR, 번역, 클라우드 공유, 핀 고정, 다른 앱으로 바로 드래그 전송 지원

### 주석 편집기 & 자동 가리기
- **12가지 전문 도구** — 선택, 화살표(4종 스타일), 선, 사각형, 타원, 텍스트, 하이라이터, 가리기(픽셀화 / 블러 / 단색), 카운터, 자유 그리기, 스포트라이트, **원형 돋보기(`M`, `1.5×–4×`, 가린 영역 절대 노출 방지)**
- **온디바이스 개인정보 자동 가리기(Auto-Redact PII)** — 로컬 Apple Vision으로 이메일, 전화번호, 카드 번호, API 키/JWT, IP를 감지해 원클릭으로 가리고 한 번에 실행 취소
- **정밀 편집 & 꾸미기** — 방향키 미세 조정(`1pt` / `⇧` `10pt`), 스타일 프리셋, 자르기, 6종 그라데이션, Liquid Glass, Auto Balance 지원

### 화면 녹화

<p align="center">
  <img src=".github/assets/smart-capture/recording.png" alt="MP4, 원본 크기, 30 fps, 바로 저장을 선택한 녹화 설정 화면" width="468">
</p>

- 녹화 전에 **MP4**(원본 크기, 4K, 1080p, 720p) 또는 **GIF**(긴 변 최대 1920, 1080, 720 px, 무음)와 프레임 속도를 선택합니다. 녹화 후에는 미리보기, 바로 저장, 편집기 열기 중 하나를 선택할 수 있습니다.
- **웹캠 PiP** — 4가지 형태(원형, 사각형, 세로형, 가로형), 드래그 리사이즈, 모서리 스냅
- **카메라 프레젠테이션 모드** — PiP를 클릭해 전체 화면으로 확장하고 다시 클릭해 복원
- **시스템 오디오 + 마이크** 동시 녹음
- **녹화 컨트롤** — 일시정지, 정지, 다시 시작, 삭제, 타이머
- **클립보드에 자동 복사** — 완료된 녹화를 MP4 또는 GIF 파일로 내보내 바로 붙여넣기
- **카운트다운 오버레이** — 녹화 시작 전 3-2-1 카운트다운
- **내보내기 품질 프리셋** — Maximum, Social, Web
- **녹화 편집기** — 트림, 줌 제안, 커서 스무딩, 배경 스타일, MP4/GIF 내보내기를 하나의 흐름에서 처리
- **실시간 합성 미리보기** — 내보내기 전에 줌, 커서, 배경 변경 결과를 바로 확인

### OCR & QR 코드 인식
- **편집 가능한 OCR** — 화면 영역을 선택하거나 스크린샷을 열고 원본과 대조하며 인식된 텍스트를 수정할 수 있습니다.
- **필요한 내용만 복사** — ⌘C로 선택한 부분을 복사하거나 ⌘↩로 편집한 전체 텍스트를 복사하고 창을 닫습니다. Esc를 누르면 복사하지 않고 닫습니다.
- **QR 코드와 링크** — QR 코드 내용도 편집기에 표시됩니다. 링크 감지를 켜면 편집기 아래에서 텍스트와 QR 코드에 포함된 웹 주소를 열 수 있습니다.

### 번역
- **Capture & Translate** — 원하는 화면 영역을 선택하고 OCR로 텍스트를 추출한 뒤 번역 결과를 플로팅 카드로 표시
- **유연한 언어 설정** — 결과 카드에서 대상 언어를 바꾸고, 카드를 다른 창 위에 고정하거나 Quick Access에서 바로 번역 가능

### Pin to Screen & 기타
- **Pin to Screen** — 스크린샷을 항상 위에 떠 있는 창으로 고정하고 잠금/클릭 통과도 지원
- **전역 단축키** — 모든 작업을 자유롭게 설정 가능
- **환경설정** — Apple Liquid Glass 스타일의 종합 설정 화면
- **현지화** — 영어, 중국어 간체, 중국어 번체, 일본어, 한국어, 독일어, 프랑스어, 스페인어, 이탈리아어, 브라질 포르투갈어, 러시아어, 튀르키예어

### 내장 화면 녹화 & 비파괴 비디오 편집기
- **비디오(MP4 / HEVC) 및 GIF 녹화** — 시스템 오디오 + 마이크 녹음, 카운트다운, 일시정지/재시작, 재편집 가능한 `.capso` 프로젝트 번들
- **Metal GPU 모션 블러 & 벡터 커서** — 4단계 Metal 모션 블러, 9종의 선명한 벡터 커서, 커서 크기 조절(`0.5×–2.5×`), 커서 스무딩
- **독립 웹캠 트랙** — 별도의 `camera.mov` 트랙으로 녹화해 녹화 후에도 형태·위치·크기 및 **줌 시 자동 축소(Shrink on Zoom)**를 자유롭게 조정
- **4-레인 비파괴 타임라인** — 컷(Cut), 줌(Zoom), 프라이버시 블러(줌 중에도 정확히 추적), 음높이를 유지하는 **배속 구간(`0.25×–8×`)**
- **오디오 스튜디오** — 오디오 파형 표시, 원클릭 **무음 구간 자동 제거(Cut Silences)**, 클리핑 방지 리미터가 포함된 **음량 정규화(Normalize Audio)**
- **비파괴 키 입력 & 자막** — 녹화 후 단축키 표시 편집 가능. 온디바이스 Apple Speech 자동 자막 생성, SRT/VTT 가져오기·내보내기, 키 배지를 자동으로 피하는 내장 자막 스타일(`Pill` / `Outline` / `Light`)
- **멀티 화면비 & 배경** — `Auto`, `16:9`, `4:3`, `1:1`, `4:5`, `9:16`, 6종 그라데이션, Liquid Glass, 부드러운 그림자, 싱글 패스 내보내기

### 클라우드 공유 (선택)
- **자체 저장소 사용** — 자신의 Cloudflare R2, AWS S3, Tencent Cloud COS 또는 Alibaba Cloud OSS 버킷에 Capso가 업로드합니다. 호스팅 서비스를 운영하지 않습니다
- **원클릭 업로드** — 설정을 마친 후 **더 보기 → 클라우드에 업로드**를 선택하거나 Quick Access의 클라우드 아이콘을 클릭하거나, 주석 편집기나 인라인 주석 바에서 **⌘U**로 주석이 달린 이미지를 업로드합니다
- **설정 마법사** — 환경설정 → 클라우드 공유에서 약 5분 만에 구성, "연결 테스트"와 "재설정" 포함
- **프로젝트 비용 제로** — 파일도 저장소도 청구서도 모두 사용자 소유 (R2는 10 GB 무료 + 송신 수수료 0원)

<p align="center">
  <img src=".github/assets/all-in-one.jpg" alt="올인원 캡처 HUD" width="720"><br>
  <em>통합 올인원 캡처 HUD — 저장 전에 선택·주석·돋보기·가리기를 한 패널에서 바로 처리</em>
</p>

<p align="center">
  <img src=".github/assets/magnifier.jpg" alt="13×13 픽셀 돋보기 및 색상 추출기" width="720"><br>
  <em>영역 선택 중 13×13 픽셀 돋보기와 실시간 sRGB HEX / RGB 색상 추출기</em>
</p>

<p align="center">
  <img src=".github/assets/annotation.jpeg" alt="주석 편집기" width="720"><br>
  <em>주석 편집기 — 테이퍼드 화살표, 2× 원형 돋보기, 도형, 번호 카운터</em>
</p>

<p align="center">
  <img src=".github/assets/auto-redact.jpg" alt="원클릭 온디바이스 PII 자동 가리기" width="720"><br>
  <em>원클릭 온디바이스 PII 자동 가리기 — Apple Vision이 이메일과 민감 정보를 로컬에서 감지·보호</em>
</p>

<p align="center">
  <img src=".github/assets/beautify.jpeg" alt="스크린샷 꾸미기" width="720"><br>
  <em>스크린샷 꾸미기 — 그라데이션, Liquid Glass, 둥근 모서리, 부드러운 그림자</em>
</p>

<p align="center">
  <img src=".github/assets/ocr.png" alt="원본 이미지, 편집 가능한 텍스트, QR 코드 링크가 표시된 OCR 창" width="720"><br>
  <em>기기에서 텍스트와 QR 코드를 인식하고 원본과 대조해 수정한 뒤 복사</em>
</p>

<p align="center">
  <img src=".github/assets/quick-access.jpg" alt="Quick Access 플로팅 미리보기" width="720"><br>
  <em>Quick Access 플로팅 미리보기 — 복사, 저장, 주석, OCR, 핀 고정, 다른 앱으로 바로 드래그</em>
</p>

<p align="center">
  <img src=".github/assets/pin.jpg" alt="Pin to Screen" width="720"><br>
  <em>Pin to Screen — 항상 위에 떠 있는 참고 창 (클릭 통과 잠금 지원)</em>
</p>

<p align="center">
  <img src=".github/assets/recording-editor.jpg" alt="내장 비파괴 녹화 편집기" width="720"><br>
  <em>보너스 기능: 화면 녹화 및 비파괴 4-레인 비디오 편집기 (컷·줌·블러·배속·오디오·자막)</em>
</p>

## 비교

| | CleanShot X | Shottr | [Cap (cap.so)](https://cap.so) | **Capso** |
|---|---|---|---|---|
| 스크린샷 & 스크롤 | Full | Full | Basic | **Full** |
| 올인원 HUD & 13×13 돋보기 | Yes | 돋보기만 | No | **Yes** |
| 주석 & 2× 돋보기 | Advanced | Advanced | Basic | **Advanced (12도구 + 돋보기)** |
| PII 자동 가리기 & QR OCR | 수동 | OCR + QR | No | **Yes (온디바이스 Vision)** |
| Pin to Screen & 꾸미기 | Yes | Pin만 | 꾸미기만 | **Yes** |
| 내장 화면 녹화 | Video + GIF | No | Video + GIF | **Video + GIF** |
| 비파괴 비디오 편집기 | 기본 트림 | No | Yes | **Full (모션 블러·줌·배속·자막)** |
| 독립 웹캠 트랙 | 오버레이만 | No | Yes | **Yes (Shrink on Zoom)** |
| 네이티브 Swift | Yes | Yes | No (Tauri) | **Yes (Swift 6 + Metal)** |
| 오픈소스 | No | No | Partial | **Yes (MIT)** |
| 가격 | $29 | $8 | $58 | **Free** |

Capso는 독립적인 프로젝트이며 [Cap (cap.so)](https://cap.so)와 아무런 관련이 없습니다.

---

## 소스에서 빌드하기

**요구 사항:** Xcode 16+, macOS 15.0+, [XcodeGen](https://github.com/yonaskolb/XcodeGen)

```bash
# XcodeGen 설치
brew install xcodegen

# 클론 후 빌드
git clone https://github.com/lzhgus/Capso.git
cd Capso
xcodegen generate
open Capso.xcodeproj
# Xcode에서 Cmd+R
```

명령줄에서도 빌드할 수 있습니다.

```bash
xcodegen generate
xcodebuild -project Capso.xcodeproj -scheme Capso -configuration Release build
```

---

## 아키텍처

Capso는 모듈형 SPM(Swift Package Manager) 아키텍처를 사용합니다. 앱 자체는 얇은 SwiftUI + AppKit 셸이고, 핵심 기능은 11개의 독립 패키지에 들어 있습니다.

```
Capso/
├── App/                     # 메인 앱 타깃(얇은 셸)
│   ├── CapsoApp.swift       # @main 엔트리 포인트
│   ├── MenuBar/             # 메뉴바 컨트롤러
│   ├── Capture/             # 캡처 오버레이, 올인원 HUD, 핀 고정 스크린샷
│   ├── SubtitleCapture/     # 수동 및 자동 자막 캡처 패널과 뷰
│   ├── Recording/           # 녹화 코디네이터, 컨트롤, 툴바
│   ├── Editor/              # 녹화 편집기, 타임라인, 미리보기, 내보내기 UI
│   ├── Camera/              # 웹캠 PiP 창
│   ├── AnnotationEditor/    # 주석 편집기, 인라인 주석 + 꾸미기
│   ├── OCR/                 # OCR 코디네이터, 편집 창, 토스트
│   ├── Translation/         # 캡처 번역 흐름과 결과 카드
│   ├── QuickAccess/         # 플로팅 미리보기 창
│   ├── Preferences/         # 설정 창
│   └── Support/             # 앱 공용 헬퍼(단축키, 창 드래그, 현지화 오류)
├── Packages/
│   ├── SharedKit/           # 설정, 권한, 유틸리티
│   ├── CaptureKit/          # ScreenCaptureKit 래퍼
│   ├── RecordingKit/        # 화면 녹화 엔진
│   ├── CameraKit/           # AVFoundation 웹캠 캡처
│   ├── AnnotationKit/       # 그리기/주석 시스템
│   ├── OCRKit/              # Vision 기반 OCR
│   ├── ExportKit/           # 비디오/GIF 내보내기 + 녹화 편집기 합성 내보내기
│   ├── EffectsKit/          # 커서 텔레메트리, 클릭 하이라이트, 효과
│   ├── EditorKit/           # 녹화 편집기 모델, 컴포지터, 줌/커서 로직
│   ├── ShareKit/            # 클라우드 공유 대상과 업로드
│   └── TranslationKit/      # OCR 기반 번역 서비스 모델
└── project.yml              # XcodeGen 프로젝트 정의
```

각 패키지는 독립적으로 테스트할 수 있습니다.

```bash
swift test --package-path Packages/SharedKit
swift test --package-path Packages/AnnotationKit
# 등등
```

이런 패키지 분리는 `CaptureKit`이나 `AnnotationKit`만 별도로 여러분의 앱에 넣을 수 있게 해 줍니다. 이는 Electron이나 Tauri 기반 대안과 차별화되는 점입니다.

---

## 로드맵

- 자, 이미지 오버레이 등 추가 주석 도구
- 텍스트 주석에서 이모지와 사용자 지정 폰트 지원
- Raycast / Shortcuts 연동
- 추가 S3 호환 클라우드 공유 제공자 (예: Backblaze B2)

[오픈 이슈](https://github.com/lzhgus/Capso/issues) 에서 현재 우선순위를, [GitHub Releases](https://github.com/lzhgus/Capso/releases) 에서 버전 히스토리를 확인할 수 있습니다. 기여를 환영합니다.

---

## 기여하기

개발 환경과 가이드라인은 [CONTRIBUTING.md](CONTRIBUTING.md) 를 참고하세요.

---

## Star History

<a href="https://www.star-history.com/#lzhgus/Capso&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=lzhgus/Capso&type=Date" />
  </picture>
</a>

---

## 라이선스

Capso는 [MIT 라이선스](LICENSE)로 배포됩니다.

---

## 지원

- [버그 신고](https://github.com/lzhgus/Capso/issues/new?template=bug_report.yml)
- [기능 요청](https://github.com/lzhgus/Capso/issues/new?template=feature_request.yml)
- [X에서 @lzhgus 팔로우](https://x.com/lzhgus)하고 릴리스 소식, 개발 비하인드, 다른 macOS 도구를 확인하세요

Capso가 시간을 아껴줬다면, 작은 후원이 개발의 큰 힘이 됩니다 — 더 많은 다듬음, 더 많은 기능, 더 적은 버그로 이어집니다.

<p align="center">
  <a href="https://x.com/lzhgus">
    <img src="https://img.shields.io/badge/Follow-@lzhgus-000000?style=for-the-badge&logo=x&logoColor=white" alt="Follow @lzhgus on X" />
  </a>
  &nbsp;
  <a href="https://github.com/sponsors/lzhgus">
    <img src="https://img.shields.io/badge/GitHub%20Sponsors-EA4AAA?style=for-the-badge&logo=githubsponsors&logoColor=white" alt="Sponsor on GitHub" />
  </a>
  &nbsp;
  <a href="https://buymeacoffee.com/lzhgus">
    <img src="https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Buy Me a Coffee" />
  </a>
</p>

<p align="center">
  Capso 프로젝트에서 공개적으로 개발합니다.
</p>

<p align="center">
  <sub>제작자의 다른 Mac 앱: <a href="https://lzhgus.com/app/macquit">MacQuit</a> · <a href="https://shiguang.lzhgus.com/">Shiguang 拾光</a> · <a href="https://lzhgus.com/app/daydreamer">Daydreamer</a> · <a href="https://lzhgus.com/">lzhgus.com</a></sub>
</p>
