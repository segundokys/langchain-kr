# Chatbot

이전 대화를 기억하는 Streamlit 챗봇입니다. (LangChain + OpenAI)

- 답변 스트리밍 출력
- 멀티턴 대화 및 대화 초기화
- 사이드바에서 모델, temperature, 시스템 프롬프트 변경

## 실행 방법

저장소 루트의 패키지가 설치되어 있다면 추가 설치는 필요 없습니다.
챗봇만 실행하려면 아래 패키지만 설치해도 됩니다.

```bash
pip install "streamlit>=1.32.2" "langchain-openai>=0.2,<0.3" python-dotenv
```

저장소 루트 또는 이 폴더의 `.env` 파일에 API 키를 설정합니다.

```
OPENAI_API_KEY=sk-...
```

```bash
cd 20-Projects/02-Chatbot
streamlit run main.py
```

대화기록은 브라우저 세션에만 보관되며, 새로고침하면 사라집니다.
