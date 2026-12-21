# 마루 (Maru)

워크스페이스, 채널, 스레드 기반의 실시간 팀 메신저입니다.

- `backend/`: Rust (axum, sqlx), PostgreSQL 18, WebSocket
- `app/`: Flutter (웹, Android, iOS, macOS, Windows, Linux)

## 기능

- 가입, 로그인, 여러 워크스페이스, 초대 코드
- 공개/비공개 채널, 채널 둘러보기, 1:1 및 그룹 DM, 즐겨찾기
- 메시지 전송/편집/삭제, 스레드(채널에도 보내기), 이모지 반응, 고정, 저장
- `@이름`, `@채널` 멘션, `*굵게*` `_기울임_` `~취소선~` 코드, 링크
- 파일 첨부(25MB), 이미지 미리보기, 메시지 검색
- 안읽음/멘션 배지, 접속 상태, 입력 중 표시, 상태 메시지, 다크 모드
- Ctrl/Cmd+K 빠른 이동, Enter 전송, Shift+Enter 줄바꿈

## Docker로 실행

```bash
cp .env.example .env   # 두 값을 채웁니다 (openssl rand -hex 32)
docker compose up --build
```

http://localhost:3000 에서 접속합니다.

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

## 테스트

```bash
cd backend && cargo test
node --test backend/tests/e2e.mjs   # 서버 실행 중, Node 22+
cd app && flutter analyze && flutter test
```

## 운영 시 참고

- HTTPS 프록시 뒤에서 실행하세요. 로그인 시도 제한은 없으므로 프록시에서 설정해야 합니다.
- 실시간 허브가 프로세스 메모리에 있어 백엔드는 한 대로 실행해야 합니다.
