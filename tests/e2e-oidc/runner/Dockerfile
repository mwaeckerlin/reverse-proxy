FROM mcr.microsoft.com/playwright/python:v1.60.0-noble
WORKDIR /tests
# Ubuntu noble marks its python as externally managed (PEP 668), so the
# packages of the suite live in a virtual environment of their own; the base
# image ships no ensurepip, which python3-venv brings.
RUN apt-get update \
    && apt-get install -y --no-install-recommends python3-venv \
    && rm -rf /var/lib/apt/lists/*
RUN python3 -m venv /opt/venv
ENV PATH="/opt/venv/bin:${PATH}"
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY . .
USER pwuser
