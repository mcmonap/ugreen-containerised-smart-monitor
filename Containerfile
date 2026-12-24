FROM alpine:latest

# Install monitoring and email utilities
RUN apk add --no-cache \
    bash \
    smartmontools \
    nvme-cli \
    mdadm \
    msmtp \
    ca-certificates \
    coreutils \
    jq \
    tzdata

# Configure UK timezone
ENV TZ=Europe/London

# Copy monitoring script
COPY smart-monitor.sh /usr/local/bin/smart-monitor.sh

# Make script executable
RUN chmod 0755 /usr/local/bin/smart-monitor.sh

# Default configuration
ENV INCLUDE_HDD=true \
    INCLUDE_NVME=true \
    INCLUDE_USB=false \
    INCLUDE_RAID=true \
    SMART_TEST_TYPE=long \
    POLL_INTERVAL=900 \
    STATE_DIR=/state \
    SMTP_HOST=smtp.host.com \
    SMTP_PORT=25 \
    MAIL_FROM=nas@home.com \
    MAIL_TO=admin@home.com

ENTRYPOINT ["/bin/bash", "/usr/local/bin/smart-monitor.sh"]
