FROM alpine:latest
RUN apk add --no-cache openssl
RUN mkdir -p /etc/letsencrypt/live/secure
RUN openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj /CN=secure \
    -addext subjectAltName=DNS:secure \
    -keyout /etc/letsencrypt/live/secure/privkey.pem \
    -out /etc/letsencrypt/live/secure/fullchain.pem
# the proxy runs unprivileged and reads the key of this throwaway certificate
RUN chmod 644 /etc/letsencrypt/live/secure/privkey.pem
# TLS refuses DH parameters below 2048 bits; -dsaparam makes them in seconds
RUN openssl dhparam -dsaparam -out /etc/letsencrypt/dhparam.pem 2048
USER 65534:65534
CMD ["true"]
