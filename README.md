# 마루 (Maru)

워크스페이스, 채널, 스레드 기반의 실시간 팀 메신저입니다.

- `backend/`: Rust (axum, sqlx), PostgreSQL 18, WebSocket
- `app/`: Flutter (웹, Android, iOS, macOS, Windows, Linux)

## 기능

- 가입, 로그인(이메일 인증, 비밀번호 재설정, Google), 로그인 시도 제한
- 여러 워크스페이스, 초대 코드(재발급), 소유자/관리자/멤버 역할, 멤버 내보내기
- 공개/비공개 채널, 1:1 및 그룹 DM, 즐겨찾기, 스레드, 반응, 고정, 저장
- `@이름`, `@채널` 멘션, `*굵게*` `_기울임_` `~취소선~` 코드, 링크 미리보기
- 파일 첨부(25MB): 선택, 끌어다 놓기, 붙여넣기, 업로드 진행률
- 이모지 전체(한국어/영어 검색), 워크스페이스 커스텀 이모지, 프로필 사진
- 검색(보낸 사람, 대화, 기간, 파일)과 해당 메시지로 이동
- 채널별 알림, 방해 금지 시간, 알림 잠시 끄기, 시스템 알림, 휴대폰 푸시
- 예약 전송, 리마인더, 투표, 음성 메시지(최대 5분)
- 채널 문서: 여럿이 함께 편집, 자동 저장과 병합, 이전 내용 되돌리기
- AI(선택): 질문으로 검색(근거 메시지 링크), 안 읽은 대화와 스레드 요약, 할 일 찾기, 번역
- 데이터 내보내기(소유자, DM 제외), 계정 삭제
- 받는 웹훅(GitHub 이벤트 지원), 봇으로 보내는 웹훅
- 음성/영상 통화, 화면 공유(공유는 데스크톱과 웹, 휴대폰은 보기만)
- Ctrl/Cmd+K 빠른 이동, Enter 전송, Shift+Enter 줄바꿈, 다크 모드

## Docker로 실행

```bash
cp .env.example .env   # 두 값을 채웁니다 (openssl rand -hex 32)
docker compose up --build
```

http://localhost:3000 에서 접속합니다.

## 선택 기능 켜기

`.env`에 값을 넣으면 켜지고, 비워 두면 앱에서 해당 메뉴가 숨겨집니다.

| 기능 | 준비할 것 | 설정 |
| --- | --- | --- |
| 이메일 인증, 비밀번호 재설정 | SMTP 계정 | `SMTP_URL=smtps://user:pass@host`, `MAIL_FROM=마루 <no-reply@내도메인>` |
| Google 로그인 | Google Cloud의 OAuth 클라이언트(웹) | `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`, 리디렉션 URI `<PUBLIC_URL>/api/auth/google/callback` |
| 통화 | 열린 포트 7880, 7881/tcp, 7882/udp | `LIVEKIT_*` 값을 정하고(`LIVEKIT_API_URL=http://livekit:7880`) `docker compose --profile calls up` |
| 휴대폰 푸시 | Firebase 프로젝트 | 아래 참고 |
| AI | [Claude Console](https://platform.claude.com)의 API 키(사용량만큼 과금) | `ANTHROPIC_API_KEY`, 이어서 앱의 워크스페이스 메뉴에서 관리자가 `AI 기능 켜기` |

메일을 켜기 전에 가입한 계정도 다음 로그인 때 이메일 인증을 거칩니다.

통화는 브라우저 정책상 HTTPS(또는 localhost)에서만 마이크를 쓸 수 있습니다. 이때 `LIVEKIT_URL`도 `wss://`여야 하므로 7880 포트를 HTTPS 프록시로 노출하세요.

AI를 켜기 전에 알아 둘 점:

- 키를 넣어도 워크스페이스마다 관리자가 켜기 전에는 꺼져 있습니다.
- 누군가 AI 기능을 쓸 때 필요한 메시지가 Anthropic 서버로 전송됩니다. 요청한 사람이 볼 수 있는 대화만 쓰입니다.
- 기본 모델은 30일 데이터 보관이 필요합니다. 보관을 끈(ZDR) 조직이라면 `AI_MODEL`로 다른 모델을 지정하세요.
- 기본 모델이 안전상의 이유로 답을 거절하면 다른 Claude 모델이 이어서 답합니다.
- 한 사람이 하루에 쓸 수 있는 횟수는 `AI_DAILY_LIMIT`(기본 50)입니다.

푸시 설정:

1. Firebase에서 서비스 계정 키(JSON)를 받아 `secrets/fcm.json`에 두고 `FCM_SERVICE_ACCOUNT=/secrets/fcm.json`으로 설정합니다.
2. Firebase에 앱(`app.maru.maru`)을 등록하고, 그 값으로 앱을 빌드합니다. `APP_ID`는 Android와 iOS가 다릅니다.

   ```bash
   flutter build apk --dart-define=FIREBASE_API_KEY=... --dart-define=FIREBASE_APP_ID=... --dart-define=FIREBASE_SENDER_ID=... --dart-define=FIREBASE_PROJECT_ID=...
   ```

3. iPhone은 추가로 Apple 개발자 계정이 필요합니다. Xcode에서 Push Notifications 기능을 켜고, APNs 키를 Firebase에 등록합니다.

## 개발 환경

PostgreSQL 18이 필요합니다(`uuidv7()` 사용). DB만 Docker로 띄우려면 `docker compose up -d db`.

```bash
cd backend
export DATABASE_URL=postgres://maru:<비밀번호>@localhost:5432/maru
export JWT_SECRET=$(openssl rand -hex 32)
cargo run                      # :8080, 마이그레이션은 시작할 때 자동 적용
```

```bash
cd app
flutter run -d chrome          # 또는 연결된 기기
```

앱은 기본으로 `http://localhost:8080`에 연결합니다. 다른 서버는
`--dart-define=API_URL=https://...`로 지정합니다(Android 에뮬레이터는 `http://10.0.2.2:8080`).
웹 릴리스 빌드는 자신을 제공한 주소의 `/api`, `/ws`를 사용합니다.

## 설치형 앱 빌드

설치형 앱은 로그인 화면에서 서버 주소를 입력합니다. `--dart-define=API_URL=...`로 기본값을 넣을 수 있습니다.

| 대상 | 명령 | 빌드할 컴퓨터 |
| --- | --- | --- |
| Android | `flutter build apk` | 아무 OS (JDK 21) |
| iOS | `flutter build ipa` | Mac + Apple 개발자 계정 |
| macOS | `flutter build macos` | Mac |
| Windows | `flutter build windows` | Windows |
| Linux | `flutter build linux` | Linux (`libgtk-3-dev`, `ninja-build`, `clang`, `cmake`, `libgstreamer1.0-dev`, `libgstreamer-plugins-base1.0-dev`) |

Linux에서 음성 메시지를 쓰려면 실행하는 컴퓨터에 `gstreamer1.0-plugins-good`(재생)과 `pulseaudio-utils`(녹음)가 필요합니다.

GitHub의 Actions 탭에서 `Build apps`를 실행하면 모든 플랫폼을 빌드해 결과물을 내려받을 수 있습니다.
스토어 배포용 서명은 설정되어 있지 않습니다.

## 테스트

```bash
cd backend && cargo test
DATABASE_URL=postgres://... backend/tests/e2e.sh   # 빈 DB, Node 22+, psql
cd app && flutter analyze && flutter test
cd app && flutter test integration_test -d 기기 --dart-define=SERVER=http://...   # 메일 설정이 없는 실제 서버에 붙여 앱 전체를 확인
```

## 운영 시 참고

- HTTPS 프록시 뒤에서 실행하세요. 로그인 제한은 IP도 보므로, 앞에 프록시를 두면 `app/nginx.conf`에 `set_real_ip_from`과 `real_ip_header`를 설정해야 모든 사용자가 같은 IP로 묶이지 않습니다.
- 백엔드를 직접 노출할 때는 `TRUST_PROXY`를 켜지 마세요.
- 백엔드는 여러 대로 늘릴 수 있습니다. 같은 DB와 `JWT_SECRET`, 공유 업로드 폴더(`UPLOAD_DIR`)를 쓰면 실시간 이벤트가 PostgreSQL을 통해 전달됩니다.
- `app/nginx.conf`가 보안 헤더(CSP 등)를 붙입니다. 다른 웹 서버를 쓰면 같은 헤더를 설정하세요.
- 의존성 취약점은 `backend`에서 `cargo audit`로 확인합니다.
- 이모지 데이터는 [emojibase](https://emojibase.dev)(MIT)입니다.
