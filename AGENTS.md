# Tile Launcher — 에이전트 지침

이 파일은 짧게 유지한다. 진행 상태·작업 로그를 여기에 쌓지 않는다. 결정은 `docs/sdd/decisions.md`, 변경 이력은 git 커밋과 `CHANGELOG.md`에 남긴다.

## 먼저 읽을 것

명세와 결정 기록은 비공개 레포 `colaH16/sdd`의 `projects/tile-launcher`에 있고 `docs/sdd`로 연결해 쓴다. `docs/sdd`가 없으면 추측해서 개발하지 말고 사용자에게 연결을 요청한다.

1. `docs/sdd/constitution.md` — 바뀌지 않는 원칙 (user + hard)
2. `docs/sdd/working-agreement.md` — 사용자와 함께 일하는 방식 (아래 "작업 약속"이 그 복사본)
3. `docs/sdd/spec.md` — 무엇을, 왜. 완료 조건(Given/When/Then)
4. `docs/sdd/plan.md` — 어떻게. 항목마다 출처 표시. 7절 빌드·배포·운영, 8절 할 일(TODO)
5. `docs/sdd/verification.md` — 검증 방법. 매번 돌릴 명령, spec 시나리오(AC 번호) 추적표, 실기 확인 양식
6. `docs/sdd/decisions.md` — 결정 기록. 작업과 관련된 D-번호의 출처·강도를 확인한다

## 작업 약속

`docs/sdd/working-agreement.md`의 복사본이다. 바꿀 때는 그 파일을 먼저 고치고 여기도 같이 고친다. Claude Code는 `CLAUDE.md`의 `@AGENTS.md`로 이 파일을 불러온다.

- 한국어로 대화한다.
- 답할 때는 먼저 요약을 보여준다. (D-077)
- 물을 때는 답하는 데 필요한 정보(배경, 선택지, 영향)를 함께 준다. (D-078)
- 선택지가 있는 결정은 비교표(장단점, 성능, 부작용, 기능상 문제)를 먼저 보여주고, 결정은 사용자가 한다. 추천은 해도 되지만 혼자 정하고 진행하지 않는다. (D-080)
- 사용자가 정한 것, 수락한 제안, 에이전트의 제안·기본값, 검증 결과를 구분해서 적는다. 답이 없다고 승인으로 보지 않는다. (D-068)
- 결정이 생기면 그때 바로 `decisions.md`에 출처·강도와 함께 기록한다. 요청 로그는 쓰지 않는다. (D-067)
- 작업 전에 `decisions.md`에서 관련 결정의 출처·강도를 확인한다. hard는 바꾸기 전에 반드시 묻고, soft는 이유와 비교표를 들고 제안한 뒤 바꿀 수 있다. (D-081, D-082)
- 재량·위임으로 정한 soft 결정은 제약이 아니다. 더 나은 방법이 있으면 비교표와 함께 바꾸자고 제안한다. (D-083)
- 새 결정에는 반드시 출처를 적는다. 사용자가 요청하거나 고르지 않은 것을 `user`로 쓰지 않는다. (D-084)
- 사용자가 기존 결정을 바꾸자고 하면 바로 따르지 않는다. 기록된 근거와 비교해서 원래 방식이 낫다면 반대 의견을 말한다. (D-085)
- **명세의 내용과 강도를 사용자가 확정한 다음에 코딩한다.** 동작을 바꾸려면 명세 요약, 완료 조건, 강도 제안을 한 번에 보여주고 둘 다 확정받는다. 만드는 중에 명세에 없던 동작이 필요해지면 그 부분만 멈추고 다시 확정받는다. 동작이 그대로인 내부 정리와 확정된 명세에 맞추는 수정은 예외다. (D-092)
- 동작을 바꾸는 변경은 `spec.md`를 먼저 고친 다음 코드를 고친다. (D-086)
- 한 단계씩 진행하고, 단계가 끝나면 사용자 지시를 기다린다. 기다릴 때는 누구를 기다리는지 말한다. (D-072)
- 작업 중 새 지시가 와도 하던 일과 충돌하지 않으면 멈추거나 바꾸지 않는다. (D-079)
- 큰 변경은 Claude와 Codex가 교차 리뷰한다. 공유 파일은 한쪽만 편집한다. (D-071)
- 검증은 `docs/sdd/verification.md`를 따른다. 자동 테스트에는 확인하는 spec 시나리오의 AC 번호를 주석으로 단다. (D-089)
- Computer Use처럼 화면을 조작하는 검사는 매번 먼저 묻는다. (D-028-1)
- 시험 빌드를 줄 때는 빌드 번호·변경점과 "어디를 어떻게 조작하면 어떤 결과가 정상인지"를 안내한다. (D-070)

## 현재 상태

- 최신 정식 공개: v2.3.2(88), 2026-12-26. GitHub Release와 Homebrew 정식·`@dev`가 같은 공증 ZIP을 가리킨다. 다음 릴리스 노트 범위의 기준은 v2.3.2다. 기록은 [docs/reviews/2.3.2-release.md](docs/reviews/2.3.2-release.md).
- TODO-001~003은 2.3.1로 끝났다(사용자 실기 통과, verification.md 3.1절). TODO-004는 2.3.2로 공개했다. 실기는 Option을 누른 채 등록된 Safari를 클릭하는 경우만 확인했고 나머지 조합은 미확인이다.
- 이 Mac에서는 iCloud 밖 clone(`~/dev/tile-launcher`)에서 작업·push하고, 끝나면 iCloud 레포에서 `git fetch`한다(D-088). iCloud 레포의 로컬 `main`·파일은 fetch로 바뀌지 않으므로 뒤처질 수 있다.

## 빌드·배포 요약

자세한 것은 plan.md 7절과 [docs/release-guide.md](docs/release-guide.md).

- iCloud 동기화 폴더(이 레포) 안에서 빌드하지 않는다. 개발 빌드는 `~/Library/Developer/TileLauncher/build`, 실험·미리보기는 `~/Downloads/tempbuild`. (D-020)
- `Foo 2.swift` 같은 iCloud 충돌 사본은 빌드에 넣지 않는다.
- 서명·공증·push·릴리스는 기존 Keychain 공증 프로필, SSH 키, `gh` 로그인을 재사용한다. (D-074)
- 정식(GitHub·`tile-launcher` cask)은 사용자가 직접 확인한 뒤에만 갱신한다. `tile-launcher@dev`는 그 전에 갱신해도 된다. (D-070)

## 지난 기록

- 2026-11-16까지의 요청 기록(`docs/request-log.md`, R01~R394), 요구사항(`docs/requirements.md`), 이전 AGENTS.md는 삭제했다. git `e99cb78`에서 볼 수 있다. decisions.md의 R번호는 그 기록을 가리킨다.
- 지난 인계 문서는 `docs/handoff/`에 있다.
