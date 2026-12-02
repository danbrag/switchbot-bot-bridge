FROM python:3.13-slim-bookworm@sha256:f0fa218d5b06f9b9235024fa061cde2cb141f726de52134471053d2d9b5324a3

ENV HOME=/tmp PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 BOT_COORDINATION_DB=/data/state/timing.sqlite3
WORKDIR /app
RUN pip install --no-cache-dir gunicorn==27.0.1 \
    && install -d -o 10001 -g 10001 -m 0750 /data/state \
    && install -o 10001 -g 10001 -m 0640 /dev/null /data/state/.keep
COPY coordination_server/api.py /app/coordination_server/api.py

VOLUME ["/data"]
USER 10001:10001
EXPOSE 8789
CMD ["gunicorn", "--bind=0.0.0.0:8789", "--workers=2", "--worker-class=gthread", "--threads=16", "--timeout=60", "--preload", "--forwarded-allow-ips=*", "--forwarder-headers=", "coordination_server.api:from_environment()"]
