# 바이브 코딩 개발 환경 키트 (v1.2)

언제 어디서든 Claude Code로 개발하고(미니 PC + 폰), 개발 DB에서 테스트한 뒤, 운영 서버에 안전하게 배포하기 위한 키트입니다.
**GitHub Free 플랜 + 비공개 저장소** 기준입니다.

| 경로 | 내용 |
|---|---|
| `VIBE-CODING-DEV-ENV-GUIDE.md` | 전체 가이드 (설계, 설치, 운영, 장애 대응, 부록에 전체 소스) |
| `setup-minipc.sh` | 미니 PC 설치 스크립트 (Ubuntu 24.04) |
| `setup-prodserver.sh` | 운영 서버 설치 스크립트 (Ubuntu 24.04): 배포 계정, 비밀값 생성, 토큰 확인, 타이머, Caddy |
| `minipc/` | 런처 세션 규칙(`CLAUDE.md`, 권한 설정), systemd user 서비스 |
| `new-project.sh` | 새 프로젝트 생성 + Remote Control 세션 시작 (`~/bin/new-project`로 설치됨) |
| `fastapi-docker-deploy/` | 프로젝트 템플릿: FastAPI + PostgreSQL, 개발/운영 Compose, CI, Pull 배포 |

## 빠른 시작

```bash
# 1) 미니 PC (Ubuntu 24.04, 관리자 계정)
sudo ./setup-minipc.sh
#    → 출력되는 "남은 단계"를 따라: Claude 로그인, gh 로그인, claude-launcher 활성화

# 2) 폰: Claude 앱 → Code → 'launcher' 세션 → "새 프로젝트 chatbot 만들어줘"

# 3) 운영 서버 (Ubuntu 24.04)
sudo ./setup-prodserver.sh --app chatbot --repo your-name/chatbot --approval manual --domain chatbot.example.com
```
