import os

import streamlit as st
from dotenv import load_dotenv
from langchain_core.messages import AIMessage, HumanMessage, SystemMessage
from langchain_core.output_parsers import StrOutputParser
from langchain_openai import ChatOpenAI

# API KEY 정보로드
load_dotenv()

DEFAULT_SYSTEM_PROMPT = (
    "당신은 친절한 AI 어시스턴트입니다. 사용자의 질문에 한국어로 간결하게 답변해 주세요."
)

st.set_page_config(page_title="Chatbot", page_icon="💬")
st.title("Chatbot 💬")

# 대화기록: 화면 출력과 LLM 입력에 함께 사용합니다.
if "messages" not in st.session_state:
    st.session_state["messages"] = []

with st.sidebar:
    if st.button("대화 초기화"):
        st.session_state["messages"] = []

    model_name = st.selectbox("LLM 선택", ["gpt-4o-mini", "gpt-4o"])
    temperature = st.slider("Temperature", 0.0, 1.0, 0.0, 0.1)
    system_prompt = st.text_area(
        "시스템 프롬프트", value=DEFAULT_SYSTEM_PROMPT, height=150
    )


def stream_answer(question):
    """시스템 프롬프트 + 이전 대화 + 새 질문을 LLM 에 전달하고 답변을 스트리밍합니다."""
    # 템플릿을 거치지 않으므로 프롬프트에 중괄호({})가 있어도 안전합니다.
    messages = [
        SystemMessage(content=system_prompt),
        *st.session_state["messages"],
        HumanMessage(content=question),
    ]
    chain = ChatOpenAI(model=model_name, temperature=temperature) | StrOutputParser()
    return chain.stream(messages)


# 이전 대화 출력
for message in st.session_state["messages"]:
    st.chat_message(message.type).write(message.content)

if not os.getenv("OPENAI_API_KEY"):
    st.warning("OPENAI_API_KEY 가 없습니다. .env 파일에 설정한 뒤 다시 실행해 주세요.")
    st.stop()

if user_input := st.chat_input("궁금한 내용을 물어보세요!"):
    st.chat_message("human").write(user_input)

    with st.chat_message("ai"):
        try:
            answer = st.write_stream(stream_answer(user_input))
        except Exception as e:
            st.error(f"답변 생성 중 오류가 발생했습니다: {e}")
            st.stop()

    # 답변이 끝까지 생성된 경우에만 대화기록에 저장합니다.
    st.session_state["messages"] += [
        HumanMessage(content=user_input),
        AIMessage(content=answer),
    ]
