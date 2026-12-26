# FastAPI + PostgreSQL 개발/운영 분리 & Pull 자동 배포 템플릿 (v1.2)

**GitHub Free 플랜 + 비공개 저장소** 기준입니다. 자세한 설명은 [`../VIBE-CODING-DEV-ENV-GUIDE.md`](../VIBE-CODING-DEV-ENV-GUIDE.md)를 참고하세요.

```text
PR        → alembic head 검사 · upgrade/downgrade/upgrade · pytest        (GitHub 에 비밀값 없음)
main push → 테스트 → 이미지 빌드·실기동 smoke test
운영 서버 → deployer.sh (1분 타이머): main 새 커밋 + 그 SHA 의 CI 성공 (+ manual 승인)
            → 서버에서 빌드 → deploy.sh: 잠금 → 역할 보장 → 백업 → migrate → 교체
            → /health 버전 확인 → 실패 시 이전 이미지로 자동 롤백
```

## 새 프로젝트 (미니 PC)

```bash
new-project chatbot --start    # ../new-project.sh: 폴더 + 템플릿 + 겹치지 않는 포트 + Remote Control 세션
```

## 개발

```bash
make dev-up      # 빌드 + 기동 + 마이그레이션
make test        # 테스트 전용 DB(<DB>_test) 초기화 후 pytest. 개발 DB 무변경
make dev-reset   # 이 프로젝트 DB 볼륨만 초기화 + 시드
make revision m="설명"
```

## 운영 서버 (1회 준비, /srv/myapp)

`sudo ../setup-prodserver.sh --app myapp --repo owner/repo`가 아래 과정을 모두 처리합니다. 수동으로 할 때:

1. `deploy/deployer.sh`, `deploy/lib.sh`, `deploy/git-askpass.sh`를 복사합니다. 나머지 파일은 첫 배포 때 커밋에서 자동으로 설치됩니다.
2. `.deployer.env`(`GITHUB_REPO`, `DEPLOY_APPROVAL=auto|manual`)와 `.github-token`(이 저장소 하나에 Contents·Actions **읽기 전용** fine-grained PAT)을 만듭니다.
3. `.env.db`, `.env.migrate`, `.env.app`을 작성하고 `chmod 600`. 작성 예시는 `deploy/.env.prod.example`에 있습니다.
4. `deploy/systemd/*.service`와 `*.timer`를 등록합니다. 로그는 `journalctl -u myapp-deployer -f`로 확인합니다.

GitHub Actions secrets는 **필요 없습니다.** 넣지도 마세요. Free 플랜의 비공개 저장소에서는 secrets를 브랜치별로 제한할 수 없기 때문입니다.

## 운영 명령

```bash
./deployer.sh status                  # 운영 중 / main 최신 / CI / 승인 / 일시정지
./deployer.sh approve latest          # manual 모드 승인
./rollback.sh <SHA> [backups/….gz]    # 롤백 (자동 배포 일시정지됨)
./deployer.sh resume                  # 자동 배포 재개
```
