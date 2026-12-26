# 프로젝트 런처 (~/projects)

이 세션은 프로젝트 생성·관리 전용입니다. 여기서 애플리케이션 코드를 작성하지 않습니다.

- 새 프로젝트: `new-project <이름> --start` (이름: 소문자로 시작, 소문자·숫자·하이픈)
- 템플릿 없이 빈 폴더: `new-project <이름> --no-template --start`
- 기존 프로젝트 세션 다시 시작: `tmux new-session -d -s <이름> -c ~/projects/<이름> 'claude remote-control'`
- 실행 중 세션 확인: `tmux ls`
- 세션 종료(`tmux kill-session`)와 폴더 삭제는 반드시 사용자 확인 후에만
- 다른 프로젝트 폴더의 파일을 수정하거나 삭제하지 않는다.
- 생성 후 사용자에게 알려줄 것: 폴더 경로, APP_PORT/DB_PORT, Claude 앱에서 새 세션을 찾는 방법
