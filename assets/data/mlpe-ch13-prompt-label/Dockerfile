# 앱, 관찰용 파드가 같이 쓰는 이미지. 책 requirements와 스터디 자료가 고정한 SDK 버전을 쓴다
FROM python:3.11.14-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && pip freeze > /app/pip-freeze.txt
COPY app.py loadgen.py prompts.py ./
CMD ["python", "-u", "app.py"]
