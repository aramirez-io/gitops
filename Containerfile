FROM registry.access.redhat.com/ubi9/python-311:latest

USER 0
RUN dnf -y upgrade && dnf clean all && rm -rf /var/cache/dnf/*

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

USER 1001
WORKDIR /opt/app-root/src

COPY --chown=1001:0 app/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && \
    pip uninstall -y setuptools

COPY --chown=1001:0 app/main.py .

RUN chmod g=u ./requirements.txt ./main.py

# Ensure group 0 (OpenShift arbitrary UIDs) has read/execute access
USER 0
RUN chgrp -R 0 /opt/app-root/src && chmod -R g=u /opt/app-root/src
USER 1001

EXPOSE 8080

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8080"]