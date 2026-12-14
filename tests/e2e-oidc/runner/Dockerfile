# pytest with Playwright, Chromium and Firefox, run as an unprivileged user
FROM python:slim
ENV PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
# pip installs as root into the image, which python:slim lets it warn about
ENV PIP_ROOT_USER_ACTION=ignore
WORKDIR /tests
# the node of playwright's driver needs libatomic, which python:slim does not carry
RUN apt-get update && apt-get install -y --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/*
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
RUN playwright install --with-deps chromium firefox
RUN useradd --create-home tester
COPY . .
USER tester
