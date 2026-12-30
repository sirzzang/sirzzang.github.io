# MLflow 서버와 서빙 파드가 같이 쓰는 이미지. 호스트 가상환경과 같은 requirements.txt로 설치한다
FROM python:3.11-slim
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt
