FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd -r appuser && useradd -r -g appuser -s /sbin/nologin appuser

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY *.py ./
RUN chown -R appuser:appuser /app

USER appuser
EXPOSE 8000
# 起動するアプリ（billing / portal / linked）は docker-compose.yml の command で選ぶ
CMD ["uvicorn", "billing:app", "--host", "0.0.0.0", "--port", "8000"]
