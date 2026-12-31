<p align="center"><img src="docs/images/icon.png" width="128" alt="CrossBar 아이콘" /></p>

<h1 align="center">CrossBar</h1>

<p align="center"><b>AI 코딩 도구의 사용 한도와 비용, 세션을 메뉴 막대에서 한 번에 확인하세요.</b></p>

<p align="center"><a href="README.md">English</a> · 한국어</p>

CrossBar는 Claude, Codex, Antigravity를 비롯한 AI 도구로 코딩하는 사람을 위한 macOS 메뉴 막대 앱입니다. 계정마다 사용 한도를 얼마나 썼는지, 그 사용량을 정가로 계산하면 얼마인지, 어떤 모델에 쓰였는지, 그리고 최근에 어떤 세션을 실행했는지를 보여 줍니다. Claude Desktop, Claude CLI, Codex, Antigravity가 쓰는 계정도 바꿀 수 있습니다. 원하면 여러 Mac을 연결해 함께 보고, 휴대폰에서 사용 한도를 확인할 수도 있습니다. 기록은 사용자의 Mac에서 읽으며 외부 서비스로 업로드하지 않습니다. 연결한 Mac과 기기에는 화면에 표시할 내용만 Tailscale을 통해 직접 전달합니다.

<table>
  <tr>
    <td width="25%" valign="top"><a href="docs/images/usage.png"><img src="docs/images/usage.png" alt="Usage 탭" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/models.png"><img src="docs/images/models.png" alt="Models 탭" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/sessions.png"><img src="docs/images/sessions.png" alt="Sessions 탭" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/accounts.png"><img src="docs/images/accounts.png" alt="Accounts 탭" /></a></td>
  </tr>
  <tr>
    <td valign="top"><b>Usage</b>: 오늘, 어제, 최근 30일의 비용과 계정별 세션·주간 한도</td>
    <td valign="top"><b>Models</b>: 모델별 비용이나 토큰을 일 단위 또는 시간 단위로 표시</td>
    <td valign="top"><b>Sessions</b>: 최근 세션의 비용, 토큰, 모델을 프로젝트별, 제공자별 또는 기기별로 표시</td>
    <td valign="top"><b><a href="#accounts-탭">Accounts</a></b>: 앱마다 쓰는 계정과 추가한 모든 계정</td>
  </tr>
</table>

## 왜 CrossBar인가

### 시작하게 된 계기

CrossBar는 [OpenUsage](https://github.com/robinebers/openusage)에서 출발했습니다. OpenUsage는 0.7.x까지 사용 한도 옆에 Cost 카드를 보여 주었고, 이 카드는 로컬에 남은 Claude Code와 Codex 기록을 정가로 계산한 비용을 표시했습니다. 그런데 0.8.0에서 이 카드가 사라지고 사용 한도만 남았습니다. 이 점이 아쉬워서, CrossBar는 OpenUsage 0.8.3의 제공자와 사용 한도에 0.7의 Cost 카드를 다시 합쳤습니다.

여기에 더해, 메뉴 막대에서 한눈에 보기에는 아직 부족했던 기능을 추가했습니다.

- **Models 탭**: 같은 개발자가 만든 사용량 대시보드인 [Chronicles](https://github.com/leesj-dev/Chronicles)에서는 사용량이 어떤 모델에 쓰였는지 날짜별로 쉽게 확인할 수 있습니다. Models 탭은 이 화면을 메뉴 막대로 가져왔기 때문에, 대시보드를 따로 열지 않아도 됩니다.
- **Sessions 탭**: 세션마다 토큰을 얼마나 썼고 비용이 얼마인지, 그리고 지금 어떤 세션이 실행 중인지를 한 목록에서 확인할 수 있습니다.

### 기존 도구가 놓치는 부분

- **한도만 보여 주고 비용은 보여 주지 않습니다.** 사용 한도를 보여 주는 메뉴 막대 앱은 요금제의 남은 양을 알려 주지만, 그 사용량이 얼마어치였는지, 어떤 모델에 쓰였는지는 알려 주지 않습니다.
- **비용만 보여 주고 한도는 보여 주지 않습니다.** 로컬 기록으로 비용을 계산하는 도구는 터미널이나 브라우저에서 따로 실행되기 때문에, 실제로 신경 쓰는 사용 한도와 떨어져 있습니다. 또한 상당수는 모든 요청에 기본 단가 하나만 적용하므로, 긴 컨텍스트 구간이나 fast 모드 같은 할증과 무료 요청을 반영하지 못합니다.
- **Claude 계정마다 세션 목록이 따로 있습니다.** Claude 데스크톱 앱은 계정별로 세션 목록을 따로 보관합니다. 그래서 계정을 바꾸면 다른 계정에서 만든 세션이 목록에서 사라집니다.

### CrossBar가 다른 점

- **한도와 비용을 한 패널에서 보여 줍니다.** 추가한 모든 계정에 대해 세션 한도와 주간 한도가 사용 비용과 나란히 표시됩니다. 메뉴 막대에도 계정별 한도가 바로 표시되므로, 패널을 열어야 하는 경우가 많지 않습니다.
- **공개된 요금 체계를 그대로 따릅니다.** 모든 요청에 긴 컨텍스트 구간, 1시간 캐시 쓰기, priority 등급의 단가를 적용합니다. 여기에 tokscale-core가 다루지 않는 규칙도 더합니다. Claude fast 모드, Codex Ultrafast와 GPT-5.5 Fast, 무료인 Codex 자동 리뷰, 피크 시간 외에는 절반 가격인 DeepSeek API가 그런 규칙입니다. 가격을 알 수 없는 사용량은 추정하지 않고 비용에서 제외합니다.
- **여러 도구를 한 화면에 모읍니다.** Claude Code, Codex, Antigravity, Copilot, OpenCode, Grok의 로컬 기록을 함께 집계합니다. Amp, Grok Build(옛 Cursor), Devin, Muse Code, Ollama, OpenRouter, Vercel, Capy, Z.ai의 사용 한도도 표시합니다.
- **Claude 세션 목록을 계정 사이에서 하나로 맞춥니다.** CrossBar가 실행되는 동안에는 Claude 데스크톱 앱의 세션 목록이 모든 계정에서 같게 유지됩니다. 처음 변경하기 전에 폴더를 백업하고, 삭제된 세션은 휴지통 폴더로 옮기며, 한꺼번에 많이 삭제되면 사용자가 확인할 때까지 보류합니다.
- **다시 로그인하지 않고 계정을 바꿉니다.** 앱에서 한 번 로그인한 계정이라면 Accounts 탭에서 앱마다 따로 바꿀 수 있습니다. 자세한 내용은 [앱이 쓰는 계정 바꾸기](#앱이-쓰는-계정-바꾸기)를 참고하세요.
- **여러 Mac을 한곳에서 봅니다.** Mac을 서로 연결하면 어느 Mac에서나 전체 비용과 세션을 보고 계정을 바꿀 수 있습니다. 자세한 내용은 [다른 Mac](#다른-mac)을 참고하세요.
- **휴대폰에서 한도를 확인합니다.** [웹 대시보드](#웹-대시보드)는 사용 한도와 한도를 쓰는 속도, 토큰과 비용을 보여 줍니다. 직접 켜기 전까지는 꺼져 있습니다.
- **기록과 로그인 정보를 Mac 안에 둡니다.** 기록은 Mac 안에서만 읽고, 로그인 정보도 Mac 안에만 보관합니다. [Privacy Mode](#개인정보)를 켜면 화면을 공유하거나 녹화하는 동안 계정 이름이 가려집니다.

## 빠른 시작

CrossBar는 macOS 15 이상이 필요하며, Apple silicon과 Intel Mac에서 모두 실행됩니다.

### 앱 내려받기

1. [Releases](https://github.com/leesj-dev/CrossBar/releases/latest)에서 `CrossBar-<version>.dmg`를 내려받습니다.
2. DMG를 열고 **CrossBar**를 Applications 폴더로 끌어다 놓습니다.
3. CrossBar를 실행합니다. CrossBar는 메뉴 막대에 나타나며, Dock 아이콘은 없습니다.

CrossBar는 Apple Developer ID로 서명하거나 공증하지 않았기 때문에, 처음 실행할 때 macOS가 실행을 막습니다. 다음 두 가지 방법 중 하나로 허용할 수 있습니다.

- 한 번 실행을 시도한 뒤 **시스템 설정 → 개인정보 보호 및 보안**에서 **그래도 열기**를 누릅니다.
- 터미널에서 다운로드 격리 속성을 제거합니다.

  ```sh
  xattr -dr com.apple.quarantine /Applications/CrossBar.app
  ```

CrossBar는 하루에 한 번 업데이트를 확인하고, 설치하기 전에 먼저 묻습니다. 패널의 ⋯ 메뉴에 있는 **Check for Updates…** 를 누르면 바로 확인하고, **Settings → Advanced**에서 자동 확인을 끌 수 있습니다. 업데이트는 설치 전에 CrossBar의 업데이트 키로 검증됩니다. 모든 릴리스는 같은 인증서로 서명되므로, 업데이트한 뒤에도 macOS가 CrossBar의 키체인 접근 권한을 유지합니다.

### 직접 서명해서 빌드하기

내려받은 앱을 허용하고 싶지 않다면, 자신의 Mac에서 직접 빌드할 수 있습니다. 직접 빌드하고 서명한 앱은 경고 없이 실행됩니다.

다음이 필요합니다.

- Xcode 26 (Swift 6.2 툴체인과, 앱 아이콘을 컴파일하는 `actool`이 필요합니다)
- [rustup](https://rustup.rs)으로 설치한 Rust (`brew install rustup`). 빌드할 때 `engine/rust-toolchain.toml`에 지정된 툴체인을 사용합니다.
- [Node.js](https://nodejs.org) 22, 24, 26 중 하나의 최근 버전 (`brew install node`). 웹 대시보드를 빌드할 때 사용합니다.

```sh
git clone https://github.com/leesj-dev/CrossBar.git
cd CrossBar
script/make_signing_identity.sh
script/build_dmg.sh --local
open dist/release/CrossBar-*.dmg
```

- `make_signing_identity.sh`는 로그인 키체인에 자체 서명 코드 서명 인증서 "CrossBar Self-Signed"를 만듭니다. 인증서는 한 번만 만들어지고 이후 빌드에서 계속 재사용되므로, 다시 빌드해도 macOS가 CrossBar의 키체인 접근 권한을 유지합니다.
- `build_dmg.sh --local`은 유니버설 앱을 빌드하고, 그 인증서로 서명한 뒤 DMG로 묶습니다.

첫 빌드에서는 tokscale-core와 Swift, Rust, npm 패키지를 내려받기 때문에 몇 분이 걸립니다. `--local`로 빌드한 앱은 업데이트를 확인하지 않으므로, 업데이트하려면 저장소를 pull한 뒤 같은 명령을 다시 실행합니다.

### 처음 사용하기

1. 메뉴 막대의 CrossBar 아이콘을 누르거나, **Settings → General → Global Shortcut**에 지정한 단축키를 누릅니다.
2. Usage 탭의 Cost 카드는 로컬 기록만으로 동작하므로, 로그인하지 않아도 바로 표시됩니다.
3. 사용 한도를 보려면 **Add Account**를 누르고 Claude, ChatGPT 또는 다른 제공자에 로그인합니다.

## 기능

### Usage 탭

- **Cost 카드**: Today, Yesterday, 30 Days의 사용량을 Cost, Cost/MTok, Tokens 중 하나로 보여 줍니다.
- **사용 한도 카드**: 제공자마다 하나씩 표시되며, 계정별 세션 한도와 주간 한도, 각 한도가 언제 초기화되는지를 보여 줍니다. 막대 위의 눈금은 일정한 속도로 사용했을 때의 위치이며, **Settings → Display**에서 켤 수 있습니다.
- **한도 초기화**: Claude, ChatGPT, Z.ai가 계정에 한도 초기화 기회를 제공하면 만료 시각과 함께 카드에 표시되며, 그 자리에서 바로 사용할 수 있습니다.
- **메뉴 막대**: **Settings → Display → Menu Bar Icons**에서 체크한 계정은 제공자 마크 옆에 세션 한도와 주간 한도를 표시합니다. 한 제공자에 계정이 여러 개 있으면, 마크에 계정 이름의 첫 글자가 붙습니다. 첫 글자가 같은 계정끼리는 두 글자가 붙습니다. **Merge Same Provider**를 켜면 같은 제공자의 계정을 마크 하나에 모아 표시합니다.

Claude, ChatGPT, Antigravity 중 하나라도 계정이 여러 개 있으면, 이 Mac에서 로그인된 계정의 이름 앞에 노트북 기호가 표시됩니다. Claude Desktop과 Claude CLI의 계정이 서로 다르면 노트북 대신 창(Claude Desktop)과 터미널(Claude CLI) 기호로 구분합니다. 기호에 포인터를 올리면 앱 이름이 나타납니다. 앱을 다른 계정으로 옮기는 방법은 [앱이 쓰는 계정 바꾸기](#앱이-쓰는-계정-바꾸기)를 참고하세요.

### Models 탭

- 지표와 기간(최근 24시간, 7일, 30일, 90일, 전체)을 고를 수 있습니다.
- 합계(토큰이나 요청 수를 누르면 모든 자릿수를 표시합니다)와 일평균, 일별 누적 막대 차트, 모델 목록을 보여 줍니다.
- 모델을 누르면 차트에서 숨기거나 다시 표시합니다. 날짜를 누르면 그날을 시간 단위로 보여 줍니다. 날짜 양옆의 화살표로 전날이나 다음 날로 넘어가고, **Back**이나 Esc를 누르면 일별 화면으로 돌아갑니다.

### Sessions 탭

- 최근 세션을 보여 주고, 아직 실행 중인 세션에는 표시를 붙입니다. **Show**에서 세션마다 표시할 항목(비용, 토큰, 마지막으로 사용한 모델)을 고릅니다. 토큰은 처음에 꺼져 있습니다.
- **Group**에서 세션을 프로젝트별 또는 제공자별로 묶을 수 있고, [다른 Mac](#다른-mac)을 연결하면 기기별로도 묶을 수 있습니다. 손잡이를 끌면 묶는 순서가 바뀝니다.
- Claude 앱이 SSH로 실행하는 세션은 실제로 실행되는 Mac이나 서버 아래에 표시됩니다.
- 하위 에이전트는 따로 표시하지 않으며, 하위 에이전트의 사용량은 그것을 실행한 세션에 합산합니다.
- 세션을 오른쪽 클릭하면 resume 명령을 복사하거나, 프로젝트 폴더를 Finder에서 볼 수 있습니다.
- Claude 세션 목록 동기화는 항상 켜져 있습니다. 하단에는 세션을 복사하는 중이거나, 결정이 필요하거나, 동기화가 멈췄을 때만 안내가 표시됩니다.

### Accounts 탭

- 이 Mac의 앱마다 쓰는 계정을 보여 주며, 계정을 누르면 다른 계정을 고를 수 있습니다. 동작 방식과 주의할 점은 [앱이 쓰는 계정 바꾸기](#앱이-쓰는-계정-바꾸기)에 있습니다.
- 연결한 [다른 Mac](#다른-mac)은 별도의 카드로 표시됩니다.
- **All Accounts**는 CrossBar에 있는 모든 계정을 보여 주고, **Add New Account**로 계정을 추가합니다. 계정 화면에서 **Enabled**를 끄면 그 계정을 일시 중지합니다. 이름, 위치, 설정, 로그인은 그대로 남고, 다시 켤 때까지 읽지도 보여 주지도 않습니다.

### Settings

General(Show Cost card, Launch at Login, Default Tab, Refresh Every, Global Shortcut, Theme, Time Format), Display, Alerts(Warning, Critical, Burning Fast, Use It or Lose It), Devices([웹 대시보드](#웹-대시보드)와 [다른 Mac](#다른-mac)), Advanced(업데이트, Privacy Mode, 한도 기록, 명령줄 도구, 로그 수준)로 구성되어 있습니다.

## 지원하는 도구

### 로컬 기록 (비용, Models, Sessions)

Claude Code, Codex, Antigravity, Copilot, OpenCode, Grok의 기록을 읽습니다.

Copilot 기록에는 Chronicles와 마찬가지로 tokscale-core가 건너뛰는 VS Code Chat 요청도 포함됩니다. 토큰 수 없이 저장된 요청은 Requests 합계에만 더해지며, 가격이 없는 사용량으로 집계됩니다.

Finder에서 실행한 앱은 셸에서 export한 `CLAUDE_CONFIG_DIR`이나 `CODEX_HOME`을 알 수 없기 때문에, `~/.claude`와 `~/.codex`를 읽습니다. 명령줄 도구는 이 환경 변수를 따릅니다.

### 사용 한도

Claude와 ChatGPT에 더해, OpenUsage 0.8.3에서 가져온 다음 제공자의 한도를 표시합니다.

| 제공자      | 로그인 방식                                                                      |
| ----------- | -------------------------------------------------------------------------------- |
| Amp         | 브라우저 로그인                                                                  |
| Antigravity | Antigravity CLI(`agy`)를 통한 Google 로그인                                      |
| Capy        | 읽기 전용 API 키 (달러, 리뷰 크레딧, 머신 시간 잔액)                                         |
| Copilot     | GitHub 로그인(github.com 또는 GHE.com 도메인), 또는 조직 이름과 결제 정보용 토큰 |
| Devin       | 브라우저 로그인                                                                  |
| Grok        | 브라우저 로그인                                                                  |
| Grok Build  | cursor.com에서 브라우저 로그인 (Cursor가 Grok Build로 바뀌었습니다)              |
| Muse Code   | 브라우저 로그인                                                                  |
| Ollama      | API 키                                                                           |
| OpenCode    | OpenCode Console 로그인 또는 Go API 키                                           |
| OpenRouter  | API 키 (Management 키는 계정 잔액을, 일반 키는 그 키의 한도를 보여 줍니다)       |
| Vercel      | Token Pass가 있는 팀의 로그인 또는 AI Gateway API 키               |
| Z.ai        | API 키                                                                           |

Antigravity를 사용하려면 `agy` 1.5.22 이상이 `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin` 중 한 곳에 있거나 mise로 설치되어 있어야 합니다. Antigravity 한도는 CrossBar를 열거나 Refresh를 선택하거나 ⌘R을 누를 때 읽습니다. 다른 기기에서 웹 대시보드를 열 때도 읽습니다. 백그라운드에서는 이 Mac에서 Antigravity를 새로 사용한 뒤에만 `agy`를 실행해 읽습니다.

API 키와 토큰은 키체인에 보관합니다. Antigravity 로그인 정보는 `agy`가 `~/Library/Application Support/io.github.leesj-dev.crossbar/` 아래의 비공개 폴더에 계정별로 보관합니다. Antigravity를 제외한 제공자들은 아직 실제 계정으로 확인하지 않았으며, OpenUsage가 예상하는 응답 형태를 기준으로 작성한 테스트로만 동작을 검증했습니다.

## 비용 계산 방식

표시되는 비용은 정가로 계산한 추정치이며, 실제로 청구된 금액이 아닙니다. 사용량 엔진 `crossbar-engine`([engine/](engine/README.md))이 기록을 읽고, [tokscale-core](https://github.com/junhoyeo/tokscale)로 모든 요청의 가격을 계산합니다.

- 단가는 LiteLLM, OpenRouter, models.dev에서 가져옵니다. 도구가 직접 기록한 비용이 있으면 그 값을 그대로 사용합니다.
- tokscale-core가 다루지 않는 단가 규칙은 출처와 함께 공용 crate `usage-core`의 `src/rules.rs`에 정리되어 있습니다.
- 가격을 알 수 없는 요청은 토큰에는 포함하지만 비용에는 포함하지 않습니다. Models 탭에서 날짜별, 모델별로 그런 요청이 몇 개인지 확인할 수 있습니다.
- 사용한 날짜와 관계없이 현재 단가를 적용합니다. 단가는 앱이 실행되는 동안 내려받아 `~/Library/Application Support/CrossBar/engine/`에 저장합니다. 처음 실행할 때 네트워크에 연결되어 있지 않으면, 단가를 내려받을 때까지 비용이 표시되지 않습니다.

## Claude 세션 목록 동기화

CrossBar가 실행되는 동안에는 Claude 데스크톱 앱이 계정별로 보관하는 세션 폴더를 지켜보면서, 모든 계정의 목록을 같게 맞춥니다.

- 한 계정에만 있는 세션은 다른 계정에도 만들어집니다. 사본끼리 내용이 다르면 가장 최근 것을 기준으로 맞춥니다.
- API 키로 로그인한 데스크톱 앱은 별도 데이터 폴더인 `Claude-3p`를 사용합니다. 이 폴더의 세션도 구독 계정과 함께 동기화됩니다. 다만 API 키로 실행하면 요금이 청구되므로 예약 작업과 백로그는 동기화하지 않습니다. Claude가 이 폴더를 사용하는 동안에는 기존 기록을 덮어쓰거나 삭제하지 않습니다.
- 한 계정에서 세션을 보관하거나 보관을 해제하면, 다른 계정에도 똑같이 적용됩니다.
- 세션을 완료로 표시하면("needs input"이나 "failed" 점을 지우면) 모든 계정에 유지됩니다. 계정이 바뀌면 Claude가 이 Mac의 세션에 남긴 그 표시를 잊어버리므로, CrossBar가 표시를 읽어 세션 기록에 적어 둡니다.
- 예약 작업과 제안 작업 백로그는 계정 사이에서 항목별로 합치고 작업마다 마지막 실행 시각을 남기므로, 한 계정에서 실행한 작업이 다른 계정에서 다시 실행되지 않습니다. 사이드바 그룹과 읽지 않음 표시는 계정마다 따로 유지합니다.
- 세션을 몇 개 삭제하면 다른 계정에서도 삭제됩니다. 이때 세션은 완전히 지워지지 않고 `session-sync/trash/`로 옮겨집니다. 한 계정에서 세션이 한꺼번에 5개를 넘게 사라지면 CrossBar가 삭제를 보류하고, Sessions 탭에서 Delete Everywhere(실행 전에 다시 확인합니다)나 Bring Back을 고를 수 있습니다.
- Claude가 실행 중일 때도 새 세션은 열려 있는 계정에 바로 추가됩니다. 다만 그 계정에 이미 있는 기록은 Claude가 종료될 때까지 덮어쓰거나 삭제하지 않습니다.
- 처음 변경하기 전에 세션 폴더를 `session-sync/backups/`에 복사합니다. 폴더 구조가 예상과 다르면 추측해서 진행하지 않고, 동기화를 멈춘 뒤 그 사실을 알립니다.
- 계정 사이에 세션을 복사하는 동안에는 Usage 탭의 Claude 제목 옆에서 화살표 아이콘이 돌고, Sessions 탭 하단에 동기화 중인 계정 수가 표시됩니다. 화살표 대신 시계 아이콘이 보이면 일부 변경이 Claude를 종료하거나 계정을 바꿀 때까지 보류된 상태입니다.

동기화 상태와 백업, 휴지통은 `~/Library/Application Support/CrossBar/session-sync/`에 있습니다.

제약 사항은 다음과 같습니다.

- CrossBar가 실행되는 동안에는 같은 폴더를 동기화하는 다른 도구나 CrossBar의 두 번째 사본을 함께 실행하지 마세요.
- SSH 환경은 아직 계정 사이에서 복사하지 않습니다. 다른 계정으로 복사된 SSH 세션을 쓰려면 그 계정에 환경을 직접 추가해야 할 수 있습니다.
- Codex 세션은 동기화하지 않습니다. Codex 데스크톱 앱이 이미 Mac에 있는 모든 계정의 세션을 보여 주기 때문입니다. Sessions 탭에서 복사하는 `codex resume <id>` 명령은 어느 계정의 세션이든 열 수 있습니다.

## 앱이 쓰는 계정 바꾸기

CrossBar는 이 Mac의 Claude Desktop, Claude CLI(터미널과 VS Code의 Claude Code), Codex, Antigravity가 로그인된 계정을 바꿀 수 있습니다. 앱은 하나씩 따로 바꿉니다. Claude 앱의 Code 탭은 앱 자체의 로그인으로 Claude Code를 실행하므로, Claude 앱과 터미널의 Claude Code는 서로 다른 계정을 쓸 수 있습니다.

> [!IMPORTANT]
> **Antigravity:** Google이 허용하지 않을 수 있는 기능이므로, 쓸지는 직접 판단하세요. [약관](https://antigravity.google/terms)에 계정 변경에 관한 내용은 없지만, Antigravity의 로그인 정보를 다른 소프트웨어에서 직접 사용하는 것은 금지되어 있으며 이를 이유로 Antigravity 이용이 정지될 수 있습니다. CrossBar는 이 로그인으로 Google에 아무것도 보내지 않습니다. 키체인에 사본을 보관했다가 선택한 계정의 것을 되돌려 놓을 뿐입니다. 사본은 계정을 바꾼 적이 없어도 CrossBar가 실행 중이면 만들어지고, CrossBar에서 계정을 삭제해도 남습니다. 사용 한도를 읽는 데는 이 기능이 필요하지 않습니다. 한도는 `agy`가 별도의 로그인으로 읽습니다.

계정은 **Accounts** 탭에서 바꿉니다. Return 키를 누르면 이 탭이 열리고, 다시 누르면 이전 탭으로 돌아갑니다.

- 맨 위의 카드는 사용 중인 Mac이며, 앱마다 한 줄씩 지금 쓰는 계정을 보여 줍니다. 계정을 누르면 다른 계정을 고를 수 있습니다. 메뉴에는 계정마다 남은 한도와 선택하면 일어나는 일이 표시되고, 지금 바꿀 수 없으면 그 이유가 표시됩니다.
- 앱을 종료했다가 다시 열어야 할 때만 먼저 확인을 받습니다. 이때 Claude 앱에서 실행 중인 Code 세션이 몇 개 멈추는지도 알려 줍니다.
- 계정 이름 앞에 **Sign In to**가 있으면 이 Mac에서 그 앱에 로그인한 적이 없는 계정이라는 뜻입니다. 아래에 **Sign-in expired**도 표시되면 보관한 로그인이 끝난 계정입니다. Claude Code와 Codex는 브라우저가 열리고, 거기서 로그인을 마칠 때까지 앱은 지금 계정을 그대로 씁니다. 브라우저에서 고른 계정이 아닌 다른 계정으로 로그인하면 아무것도 바뀌지 않습니다. Claude Code나 Codex의 세션이 실행 중이면 그 앱에는 로그인할 수 없습니다. Claude 앱과 Antigravity는 앱 자체의 로그인 화면으로 열립니다. 이때 앱이 지금 쓰는 로그인은 CrossBar가 보관하고, 앱은 이 Mac에서만 로그아웃합니다. 앱 아래의 **Cancel**을 누르면 앱은 로그인을 시작하기 전의 계정을 그대로 쓰거나 그 계정으로 돌아갑니다.
- **앱 자체의 Log Out은 쓰지 마세요.** 계정을 바꾸려고 `codex login`이나 `/login`을 직접 실행하지도 마세요. 지금의 로그인이 서버에서 끝나서 CrossBar가 보관한 사본까지 쓸 수 없게 될 수 있습니다. 대신 메뉴의 **Sign In to**를 쓰세요.
- **Show unused apps**를 누르면 최근에 쓰지 않았거나 로그인하지 않은 앱도 보입니다. CrossBar에 추가하지 않은 계정으로 로그인된 앱에는 그 계정의 이메일 주소가 표시되고, 로그인 정보에 주소가 없으면 `Account`와 키의 앞부분이 표시됩니다.
- 아래의 **All Accounts**는 CrossBar에 있는 모든 계정입니다. 끌어서 순서를 바꾸고, 오른쪽 클릭으로 이름을 바꾸고, 계정을 열어 표시할 항목을 고르거나 API 키를 바꾸거나 삭제합니다. 로그인에 문제가 생긴 계정에는 **Sign In Again…** 도 나타납니다. **Add New Account**로 계정을 추가합니다.

터미널에서는 `crossbar accounts`가 앱과 계정의 목록을 보여 주고, `crossbar accounts use claudeCode claude@1a2b3c4d`가 앱 하나의 계정을 바꿉니다. 동작 방식은 다음과 같습니다.

- CrossBar는 실행 중에 확인한 로그인과, 계정을 바꿀 때 교체되는 로그인의 사본을 보관합니다. 앱마다 이 Mac에서 한 번 로그인한 계정(**Sign In to**나 앱에서 직접 한 로그인)으로만 바꿀 수 있습니다. CrossBar가 사용자 없이 로그인하지는 않습니다.
- 브라우저 로그인은 앱 자체의 명령줄 프로그램(`claude auth login`, `codex login`)을 비어 있는 비공개 설정 폴더로 실행해서 합니다. 그래서 이전 로그인이 서버에서 끝나는 일이 없습니다. 이 폴더와 Claude Code가 이 폴더용으로 만든 키체인 항목은 끝나는 즉시 지웁니다. Codex의 프로그램은 데스크톱 앱에 들어 있고, Claude Code는 설치되어 있어야 합니다. 10분이 지나면 더 기다리지 않습니다.
- Claude Code, Codex, Antigravity의 사본은 macOS 키체인에 보관합니다. Claude 앱의 사본은 앱 자체의 키로 암호화된 상태 그대로 `~/Library/Application Support/CrossBar/SignIns`에 본인만 읽을 수 있는 파일로 두므로, 이 Mac에서만 쓸 수 있습니다. 이전 버전이 이 폴더에 둔 Claude Code와 Codex의 사본은 CrossBar를 열 때 키체인으로 옮기며, 다시 로그인할 필요는 없습니다.
- 바꾸다가 실패하면 이전 로그인을 되돌려 놓고, 되돌리지 못하면 그 사실을 알립니다. 바꾸는 중에 CrossBar를 종료하면 끝날 때까지 기다렸다가 종료합니다. 정전 등으로 중간에 끊긴 변경은 CrossBar를 다시 열 때 마무리하거나 되돌리며, 그 앱이 실행 중이면 먼저 종료해 달라고 Accounts 탭에 표시합니다.
- Claude Code는 키체인 항목 안의 Claude 로그인과 `~/.claude.json`의 `oauthAccount` 항목만 바뀌고, MCP 서버 토큰과 다른 설정은 그대로 남습니다. 터미널이나 VS Code에서 Claude Code 세션이 실행 중이면 이전 계정의 사본을 쓸 수 없게 될 수 있으므로 바꾸지 않습니다. 기본 설정 폴더만 지원하고 `CLAUDE_CONFIG_DIR`은 지원하지 않습니다.
- Claude 앱은 CrossBar가 종료한 뒤 로그인 설정과 claude.ai 쿠키를 교체하고, 다시 열어서 로그에 새 계정이 기록될 때까지 기다립니다. 앱에서 실행 중이던 Code 세션은 앱이 종료될 때 멈춥니다. 데이터 폴더가 다른 두 번째 Claude 창이 열려 있으면 바꾸지 않습니다.
- Claude 앱에서 Log Out을 누르면 그 계정의 세션이 서버에서 끝나므로, CrossBar가 보관한 사본도 더 이상 쓸 수 없습니다. CrossBar는 앱 로그에서 로그아웃을 알아채고 그 계정으로 바꾸는 선택지를 더 이상 보여 주지 않습니다. 그 계정을 앱에서 다시 쓰려면 앱에서 한 번 더 로그인하세요.
- **Add New Account**로 Claude 계정을 추가했는데 Claude 앱에 그 계정으로 로그인한 적이 없으면, CrossBar가 앱에도 로그인할지 묻습니다. 브라우저에서 한 로그인은 앱에 전달되지 않기 때문입니다. **Open Claude**를 누르면 앱의 현재 계정을 보관하고 이 Mac에서만 로그인을 지운 뒤 앱을 로그인 화면으로 다시 엽니다. **Not Now**를 누르면 사용량 조회용으로만 추가됩니다.
- Codex는 `auth.json`을 바이트 그대로 교체하고, Codex 데스크톱 앱은 종료했다가 다시 엽니다. Codex CLI, `codex exec`, 편집기 확장이 실행 중이면 이전 계정을 다시 써 넣을 수 있으므로 바꾸지 않습니다. `~/.codex`만 지원하고 `CODEX_HOME`은 지원하지 않습니다.
- Codex의 Log Out과 `codex login`은 지금의 로그인을 서버에서 끝냅니다. CrossBar를 거치지 않고 Codex의 계정이 바뀌거나 없어지면, 이전 계정의 사본은 더 이상 선택지로 보여 주지 않습니다. 계정을 바꿀 때는 앱을 종료하기 전에 사본이 아직 유효한지도 ChatGPT에 확인합니다. 사용 한도를 읽을 때와 같은 요청을 쓰며, 사본의 토큰은 갱신하지 않습니다. 유효하지 않다는 답이 분명하면 바꾸지 않고, 5초 안에 답이 없으면 그대로 진행합니다. 끝난 사본도 지우지는 않지만, 그 계정을 쓰려면 다시 로그인해야 합니다.
- Antigravity 앱과 `agy`는 로그인 하나를 함께 씁니다. 앱은 종료했다가 다시 열고, `agy`나 Antigravity 편집기가 실행 중이면 바꾸지 않습니다.

## 웹 대시보드

agentsmeter는 휴대폰이나 다른 기기의 브라우저에서 모든 계정의 사용 한도와 최근 몇 주간의 변화, 한도를 쓰는 속도, 모델별·도구별 토큰과 비용을 볼 수 있는 페이지입니다. 내 Tailscale 계정으로 로그인한 기기에서는 이 Mac의 앱이 쓰는 계정도 바꿀 수 있습니다. 기본으로 꺼져 있으며, 쓰려면 Mac과 그 기기 모두에 [Tailscale](https://tailscale.com)이 있어야 합니다. Tailscale의 DNS 설정에서 MagicDNS와 HTTPS Certificates도 켜야 합니다.

1. **Settings → Devices → Web Dashboard**를 켭니다. Tailscale로 페이지가 열리면 그 자리에 주소가 나타납니다.
2. 같은 Tailscale 계정으로 로그인한 휴대폰이나 다른 기기에서 그 주소를 엽니다. 이 Mac에서 보려면 **Open**을 누릅니다. 입력할 코드는 없습니다.

- 누가 접속했는지는 Tailscale이 알려 주며, CrossBar는 내 계정의 기기를 들여보냅니다. **Others Can View**를 켜면 공유 등으로 이 Mac에 접속할 수 있는 다른 Tailscale 사용자에게도 페이지를 보여 줍니다. 이 사용자는 한도, 계정 이름, 요금제, 토큰, 비용을 볼 수 있지만 계정은 바꿀 수 없습니다. [태그를 붙인 기기](https://tailscale.com/kb/1068/tags)에는 사용자가 없으므로 접속할 수 없습니다. CrossBar를 실행하는 Mac도 마찬가지입니다. 이 Mac에 태그를 붙이면 내 기기를 내 것으로 알아보지 못합니다.
- CrossBar는 Tailscale과 이 Mac의 다른 프로그램을 구분하지 못합니다. 이 Mac에 계정이 있는 사람이나 이 Mac에서 실행되는 프로그램은 직접 접속해 본인인 것처럼 대시보드를 보고 계정을 전환할 수 있습니다. 믿을 수 없는 사람과 함께 쓰는 Mac에서는 대시보드를 켜지 마세요. Mac에 다른 사용자가 있으면 **Settings → Devices**에도 안내가 나옵니다.
- [다른 Mac](#다른-mac)을 연결했다면 대시보드는 모든 Mac을 보여 주는 허브의 것을 씁니다. 허브에서 켜세요. 다른 Mac은 허브의 주소를 보여 주며, 연결을 끊기 전까지 자기 페이지를 열지 않습니다.
- 페이지는 CrossBar가 실행 중이고 Mac이 깨어 있는 동안 열립니다. 기능을 끄거나 CrossBar를 종료하면 닫힙니다.
- 계정을 바꿀 때는 [Accounts 탭](#앱이-쓰는-계정-바꾸기)과 같은 규칙을 따릅니다. 앱을 종료했다가 다시 열어야 하면 페이지에서 먼저 묻습니다. 로그인은 Mac에서만 할 수 있습니다.
- 한도를 쓰는 속도는 이 Mac과 [연결된 Mac](#다른-mac)의 비용으로 계산하므로, 연결하지 않은 Mac에서도 작업하는 동안에는 실제보다 낮게 나옵니다.
- Tokens는 이 Mac들의 지난 24시간, 7일, 30일 사용량을 합산합니다. 날짜를 누르면 그날의 시간별 사용량이 나옵니다.
- 한도 기록에서는 그 한도를 채운 토큰과 비용, 1%당 비용도 볼 수 있습니다. 로컬 기록에는 어느 계정을 썼는지 남지 않으므로, 계정이 하나인 제공자에서만 나옵니다.

**Settings → Advanced**의 **Record Limit History**는 페이지 없이 한도 기록만 남깁니다. 웹 대시보드나 다른 Mac이 이 기록을 사용하는 동안에는 항상 켜져 있습니다. 기록은 `~/Library/Application Support/io.github.leesj-dev.crossbar/Server/`에 저장됩니다.

## 다른 Mac

Mac을 서로 연결하면 모든 Mac의 앱이 어느 계정을 쓰는지 각 Mac과 웹 대시보드에서 보고 바꿀 수 있습니다. 그중 한 대가 허브이고, 나머지는 허브에 연결됩니다. 모든 Mac에 CrossBar와 [Tailscale](https://tailscale.com)이 있어야 하며, 허브에는 Tailscale의 DNS 설정에서 MagicDNS와 HTTPS Certificates가 켜져 있어야 합니다.

1. 첫 번째 Mac에서 **Settings → Devices → My Macs**의 **Add Mac…** 을 누르고 링크를 복사합니다. 링크는 10분 동안 한 번만 쓸 수 있습니다. 이 Mac이 허브가 됩니다.
2. 다른 Mac의 같은 곳에서 **Add Mac…** 을 누르고 링크를 붙여 넣습니다.

**My Macs**는 모든 Mac에서 똑같이 보이고, 어느 Mac에서든 다른 Mac을 추가할 수 있습니다. 나머지는 Mac 옆의 메뉴에 있습니다.

- **Rename…** 은 모든 Mac에서 보이는 이름을 바꿉니다.
- **Use as Hub…** 는 다른 Mac을 허브로 만듭니다. 가장 오래 켜 두는 Mac을 고르세요. 한도 기록이 새 허브로 복사되고, 다른 Mac은 스스로 새 허브에 연결됩니다. 지금 꺼져 있는 Mac도 30일 안에 CrossBar를 열면 연결되며, 그때 이전 허브가 켜져 있어야 합니다. 웹 대시보드를 쓰면 함께 옮겨 가면서 주소가 바뀌므로, 휴대폰 등에서는 새 주소를 열어야 합니다. 복사가 끝나기 전에 문제가 생기면 허브는 바뀌지 않습니다.
- 허브의 **Remove…** 와 다른 Mac의 **Disconnect…** 는 연결을 끊습니다.

- 연결하면 Accounts 탭에 Mac마다 카드가 생깁니다. 꺼져 있거나 잠자기 상태인 Mac은 마지막으로 본 시각과 함께 그때의 상태로 표시되며, 바꿀 수 없습니다.
- 계정을 쓰려면 그 Mac에서 로그인한 적이 있어야 합니다. 로그인 정보는 각 Mac 밖으로 나가지 않습니다.
- Mac끼리는 허브에서 CrossBar가 열려 있는 동안 서로를 볼 수 있습니다. 한 Mac 안에서 하는 일은 허브가 없어도 모두 동작합니다.
- 허브의 웹 대시보드는 모든 Mac의 계정을 보여 주며, 한도는 어느 Mac이든 가장 최근에 읽은 값을 표시합니다.
- Cost 카드와 Models 탭은 모든 Mac의 토큰과 비용을 합산합니다. 메뉴에서 **All Devices**, **This Mac**, 또는 다른 Mac을 고를 수 있습니다. 꺼져 있는 Mac은 마지막으로 보고한 값으로 계산하고, 한 Mac에서 다른 Mac으로 복사한 기록은 한 번만 셉니다.
- Sessions 탭은 모든 Mac의 최근 세션을 보여 주고, 아래로 스크롤하면 이전 세션도 보여 줍니다. 꺼져 있는 Mac의 세션은 전에 목록에 나온 만큼만 보입니다. 다른 Mac의 세션은 볼 수는 있지만 여기에서 열 수는 없습니다.

## 명령줄 도구

**Settings → Advanced → Command Line Tool → Install…** 을 누르면 명령줄 도구가 `crossbar`로 설치됩니다.

```text
crossbar [provider]
crossbar refresh [provider] [--timeout <seconds>]
crossbar usage [--json] [--timezone <IANA name>]
crossbar accounts [--json]
crossbar accounts use <app> <account> [--yes]
```

- `crossbar`는 앱이 마지막으로 가져온 사용 한도를 JSON으로 출력합니다. 계정마다 `accountKey`가 있으며, 같은 계정이면 어느 Mac에서나 값이 같습니다. 단, API 키로 추가한 계정처럼 로그인 정보로 계정을 구별할 수 없으면 Mac마다 다릅니다.
- `crossbar refresh`는 실행 중인 앱에 지금 새로고침하라고 요청합니다. 앱은 Refresh 버튼을 눌렀을 때와 같은 방식으로 새로고침하며, Antigravity도 `agy`를 거쳐 새로고침합니다. 명령은 계정마다 새 값이 들어올 때까지 기다렸다가(기본값은 최대 45초) `crossbar`와 같은 형식으로 출력합니다. 명령 자체는 로그인 정보를 읽지 않고 provider도 호출하지 않습니다. 새로고침이 진행되는 동안 다시 요청하면, 새로 읽지 않고 진행 중인 새로고침을 기다립니다.
- `provider`에는 계정 ID(`codex@1a2b3c4d`)나 provider 종류(`claude`, `antigravity`)를 넣습니다. 종류를 넣으면 그 종류의 모든 계정이 대상이 되고, 생략하면 모든 계정이 대상이 됩니다.
- 종료 코드는 다음과 같습니다. 0은 출력 완료, 2는 잘못된 인자나 알 수 없는 provider, 4는 아직 가져온 값이 없음, 5는 앱이 실행 중이 아님, 6은 timeout 전에 새 값을 받지 못했거나 새로고침이 실패한 계정이 있음을 뜻합니다. 5와 6에서도 마지막으로 가져온 값은 출력합니다.
- `crossbar usage`는 로컬 기록을 읽어 요약을 출력하고, `--json`을 붙이면 전체 보고서를 출력합니다. 앱이 마지막으로 가져온 단가로 계산하며, 네트워크와 키체인은 사용하지 않습니다. 이 Mac의 기록만 집계하며, 앱과 달리 Codex 자동 리뷰도 포함합니다.
- `crossbar accounts`는 이 Mac의 앱이 각각 어느 계정으로 로그인되어 있고 어느 계정으로 바꿀 수 있는지를 실행 중인 앱에 물어 출력합니다. CrossBar에 있는 모든 계정의 ID와 키도 함께 보여 줍니다. `--json`을 붙이면 같은 내용을 `crossbar.accounts.v1` 형식으로 출력합니다.
- `crossbar accounts use <app> <account>`는 앱 하나의 계정을 바꿉니다. 앱은 `claudeApp`, `claudeCode`, `codex`, `antigravity` 중 하나이고, 계정에는 ID나 키를 넣습니다. 열려 있는 앱은 종료했다가 다시 엽니다. 단, Claude Code는 세션이 실행 중이면 계정을 바꾸지 않습니다. 앱을 종료하면서 Claude 앱에서 실행 중인 Code 세션이 끝나게 되면 바꾸지 않고 세션 수를 알려 주며, `--yes`를 붙이면 그대로 진행합니다.
- 두 명령 모두 앱이 실행 중이어야 합니다. 종료 코드 5는 앱이 실행 중이 아니거나 응답하지 않음(`crossbar accounts`는 마지막으로 저장한 상태를 출력), 6은 변경이 아직 끝나지 않음, 7은 변경이 거부되었거나 실패했음을 뜻합니다. 이유는 표준 오류로 출력합니다.

## 개인정보

- 코딩 도구의 기록은 Mac 안에서만 읽으며, 업로드하지 않습니다.
- 단가를 가져올 때는 공개된 가격표만 내려받으며, 사용자에 대한 정보는 보내지 않습니다.
- 업데이트를 확인할 때는 GitHub에서 appcast를 내려받습니다. Sparkle의 시스템 프로필은 보내지 않습니다.
- 웹 대시보드는 기본으로 꺼져 있습니다. 켜면 내 기기가, **Others Can View**까지 켜면 다른 Tailscale 사용자의 기기도, Tailscale을 통해 이 Mac에서 한도, 계정 이름, 요금제를 암호화된 연결로 직접 읽습니다. 로그인 정보와 이메일 주소는 보내지 않습니다. 단, 계정 이름이 이메일 주소라면 그 이름은 그대로 보냅니다.
- Mac 연결은 기본으로 꺼져 있습니다. 연결한 Mac은 자신의 이름, 계정의 한도·이름·요금제, 앱이 어느 계정을 쓰는지, 세션 ID·모델·15분 단위로 나눈 토큰과 비용, 최근 세션의 제목·프로젝트 폴더·마지막 사용 시각·실행 여부·SSH 호스트를 Tailscale을 통해 암호화해서 허브로 보냅니다. 대화의 다른 내용은 보내지 않으며, 제목이 없는 세션은 첫 메시지의 앞부분으로 표시됩니다. 허브는 Mac이 연결되어 있는 동안 사용량과 세션을 보관하고, Mac과 계정의 이름, 앱이 쓰는 계정과 함께 다른 Mac에 전달합니다. 로그인 정보는 각 Mac에 남습니다.
- 계정 이름은 이메일 주소일 수 있습니다. 이름을 입력하지 않고 로그인하면, 제공자가 주소를 알려 주는 경우 로그인한 주소가 계정 이름이 되고, 연결한 Mac과 웹 대시보드를 보는 모든 사람에게도 그 이름이 전달됩니다. 주소를 보내지 않으려면 **All Accounts**에서 계정을 오른쪽 클릭해 이름을 바꾸세요.
- 계정 로그인 정보는 macOS 키체인에 보관합니다. 단, Antigravity 계정의 로그인 정보는 Antigravity CLI가 보관합니다. 계정을 바꾸기 위해 보관하는 Claude Code·Codex·Antigravity 로그인도 키체인에 둡니다. Claude 앱의 것은 앱 자체의 키로 암호화된 상태 그대로, 본인만 읽을 수 있는 파일에 둡니다.
- Privacy Mode는 화면을 공유하거나 녹화하는 동안 동작합니다. 이때 메뉴 막대에는 앱 아이콘만 보이고, 패널의 계정 이름은 흐려집니다. 패널의 한도와 비용은 그대로 보입니다. ⌘⇧3, ⌘⇧4 같은 정지 화면 캡처는 감지할 수 없으므로 모두 찍힙니다.

## 개발

개발용 빌드, 테스트 실행, 릴리스 절차는 [docs/development.md](docs/development.md)에 정리되어 있습니다.

## 라이선스

[MIT](LICENSE)

CrossBar는 다음 프로젝트를 바탕으로 만들어졌습니다.

- [OpenUsage](https://github.com/robinebers/openusage) (Robin Ebers, MIT): 제공자별 사용 한도를 읽는 코드를 가져왔습니다. CrossBar는 독립적인 프로젝트이며, OpenUsage와 제휴하거나 보증을 받지 않았습니다.
- [tokscale-core](https://github.com/junhoyeo/tokscale) (Junho Yeo, MIT): 로컬 기록을 해석하고 요청마다 가격을 계산합니다.
- [Chronicles](https://github.com/leesj-dev/Chronicles) (MIT): 같은 개발자가 만든 사용량 대시보드로, 로그 해석과 모델 이름 규칙, Models 차트를 가져왔습니다.
- [Sparkle](https://sparkle-project.org) (MIT): 업데이트를 설치합니다.

포함된 코드의 라이선스는 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)에 있고, 웹 대시보드와 서버의 라이선스는 [web/public/licenses.txt](web/public/licenses.txt)에 있습니다. 앱에는 두 파일이 모두 들어 있습니다.
