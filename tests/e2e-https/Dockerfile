FROM python:3.12-slim
# the test runner runs as a user of its own, with the uid and gid of the user the
# images of the family run as, so it reads what they write into a shared volume
RUN groupadd --gid 1000 tester && useradd --system --uid 100 --gid 1000 --no-create-home --shell /usr/sbin/nologin tester
WORKDIR /tests
RUN chown tester:tester /tests
COPY requirements.txt ./
RUN pip install --no-cache-dir --root-user-action=ignore -r requirements.txt
COPY --chown=tester:tester . .
COPY --from=e2e --chown=tester:tester proxy_header.py .
USER tester
