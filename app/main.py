import os
import socket
from fastapi import FastAPI

app = FastAPI(title="Hardened DevSecOps API", version="1.0.0")


@app.get("/healthz")
def healthz():
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    return {"status": "ready"}


@app.get("/security-check")
def security_check():
    root_writable = os.access("/", os.W_OK)
    return {
        "hostname": socket.gethostname(),
        "uid": os.getuid(),
        "gid": os.getgid(),
        "root_fs_writable": root_writable,
        "app_version": os.getenv("APP_VERSION", "1.0.0"),
    }
