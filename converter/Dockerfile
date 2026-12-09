FROM python:3.12-alpine

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py .

RUN adduser -D -u 1001 appuser
USER 1001

# 6443: the only port (besides 443) the payload-processing NetworkPolicy
# allows ExtProc egress on — same reason the old OpenMeter relay used it.
EXPOSE 6443
CMD ["gunicorn", "-b", "0.0.0.0:6443", "--workers", "2", "--threads", "4", "app:app"]
