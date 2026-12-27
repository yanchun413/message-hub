FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 HUB_DATA=/data HUB_RELEASES=/releases
WORKDIR /app
COPY server/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && useradd --create-home --uid 10251 hub && mkdir /data && chown hub:hub /data
COPY server /app/server
COPY web /app/web
USER hub
CMD ["python","-m","uvicorn","server.main:app","--host","0.0.0.0","--port","28762","--no-access-log","--ws-max-size","65536"]
