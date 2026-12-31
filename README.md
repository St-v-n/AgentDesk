# AgentDesk

왼쪽에서 Claude Code·Codex와 대화하고, 오른쪽에서 변경 사항·파일·웹 페이지를 보는 macOS 앱. (macOS 15 이상)

## 설치

사용하려면 Claude Code나 Codex가 필요하다. 앱의 설정(⌘,) → 계정에서 설치하고 로그인할 수 있다.

### 앱 다운로드 (Apple Silicon)

1. [Releases](https://github.com/St-v-n/AgentDesk/releases/latest)에서 `AgentDesk-버전-arm64.zip`을 받아 푼다.
2. `AgentDesk.app`을 응용 프로그램 폴더로 옮기고 연다.
3. Apple 공증을 받지 않은 앱이라 처음에는 차단된다. 시스템 설정 → 개인정보 보호 및 보안 → **그래도 열기**를 누른다.

### 소스에서 빌드 (Xcode 26 이상)

    git clone https://github.com/St-v-n/AgentDesk.git
    cd AgentDesk
    ./install.sh        # 빌드해서 /Applications에 설치 (업데이트도 같은 명령)

개발할 때:

    ./build-app.sh      # 설치하지 않고 dist/AgentDesk.app만 생성
    swift test          # DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer 필요

## 사용

켜면 바로 Claude Code 프롬프트가 나온다. 에이전트는 모델처럼 언제든 바꿀 수 있고 대화는 이어진다.

- `codex` / `claude` / `codex "할 일"`: 에이전트 전환 · `/model 이름`: 모델 변경
- `cd 경로` / `!cd 경로`: 대화를 유지한 채 프로젝트 폴더 이동 · `!명령`: 셸 명령 실행 · `/help`: 전체 명령
- 작업 중에 입력하면 추가 지시로 전달된다. Claude Code는 진행 중인 작업에 바로 반영하고, Codex는 끝난 뒤 이어서 보낸다.
- 첨부: `+`, 붙여넣기, 끌어다 놓기. 이미지는 앱 폴더에 사본을 두고, 그 밖의 파일은 경로만 전달한다.
- 되돌리기: 변경 탭에서 파일별·전체, 내 말풍선에서 그 요청 전으로. 직전 되돌리기는 취소할 수 있다. `.gitignore` 대상은 추적하지 않는다.
- 코드 탭에서 파일을 직접 고치고 ⌘S로 저장한다. 직접 고치거나 되돌린 사실은 다음 요청 때 에이전트에게 알린다.
- 보고 있지 않은 세션이 끝나거나 승인을 기다리면 macOS 알림을 보낸다.
- 줄 코멘트: 변경 탭에서 줄 번호를 눌러 남기면 다음 요청에 함께 보낸다.
- 커밋·푸시·PR: 변경 탭의 `커밋…`. 이 세션에서 바뀐 파일만 미리 골라 둔다. PR은 `gh`를 쓴다.
- worktree 세션(⇧⌘N): 같은 저장소의 다른 브랜치를 `~/.agentdesk/worktrees`에 꺼내 따로 작업한다. 정리는 세션 우클릭 → `worktree 폴더 제거…`.
- 터미널 탭(⌘4): 세션마다 하나. 선택한 내용을 입력창으로 보낼 수 있다.
- 입력창의 `컨텍스트 N%`: 사용량, 계정 한도, 대화 압축(Claude Code만).
- 왼쪽 위에서 제목·폴더·대화 내용 검색. 이름 변경은 세션 우클릭.
- 설정(⌘,) → 계정: Claude Code·Codex·GitHub 설치, 로그인, 로그아웃. 공식 CLI를 앱 안에서 실행할 뿐 비밀번호와 토큰은 다루지 않는다. 일반: 새 세션의 기본 에이전트·모델·권한, 알림.
- 파일 메뉴 → GitHub에서 가져오기: 내 저장소를 골라 내려받고 새 세션으로 연다.
- 웹 탭: ⌘T 새 탭, ⌘W 닫기, 링크 ⌘클릭으로 새 탭. 대화의 링크도 새 탭으로 열린다.

## 구조

- `Command`: 앱이 처리하는 명령 해석. `Handoff`: 전환한 에이전트가 못 본 대화를 글로 전달.
- `ClaudeBackend` / `CodexBackend`: 설치된 CLI를 실행하고 JSON 이벤트를 `AgentEvent`로 바꾼다.
- 새 에이전트 추가: `AgentKind`에 case를 더하고 `AgentBackend`를 구현한다.
- `ChangeTracker`: 앱 폴더의 별도 git 저장소에 스냅샷을 남겨 비교한다. 프로젝트의 git은 건드리지 않는다.
- 세션을 닫으면 기록은 남고, 닫은 세션에서 완전 삭제하면 앱 기록·스냅샷과 Claude/Codex의 세션 원본(`AgentRecords`)까지 지운다.
- 대화 기록과 스냅샷: `~/Library/Application Support/AgentDesk` (`AGENTDESK_HOME`으로 변경 가능)
- 외부 의존성: 터미널 화면에 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)(MIT)만 쓴다.

## 라이선스

[MIT](LICENSE). Anthropic, OpenAI, GitHub와 관계없는 비공식 앱이며, 각 이름은 해당 회사의 상표다.
