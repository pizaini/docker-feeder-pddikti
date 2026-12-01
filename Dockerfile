FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive
WORKDIR /app

RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        tzdata \
        curl \
        wget \
        unzip \
        jq \
        p7zip-full \
        nginx \
        supervisor \
        docker.io \
        docker-compose && \
    ln -fs /usr/share/zoneinfo/Asia/Jakarta /etc/localtime && \
    dpkg-reconfigure --frontend noninteractive tzdata && \
    curl -fsSL https://deb.nodesource.com/setup_20.x | bash - && \
    apt-get install -y --no-install-recommends nodejs && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

RUN groupadd -g 1000 www && \
    useradd -u 1000 -ms /bin/bash -g www www && \
    mkdir -p /var/log/supervisor /app/scratch /app/update-host && \
    chown -R www:www /var/log/supervisor /app

COPY --chown=www:www app/server-linux /app/server-linux
COPY --chown=www:www app/feeder.conf.json /app/feeder.conf.json
COPY --chown=www:www app/public/ /app/public/
COPY --chown=www:www app/scratch/ /app/scratch/
COPY --chown=www:www updater-docker/ /app/updater-docker/
COPY nginx/nginx.conf /etc/nginx/nginx.conf
COPY etc/supervisor/supervisord.conf /etc/supervisor/supervisord.conf

RUN chmod 750 /app/server-linux && \
    chmod +x /app/updater-docker/update.sh 2>/dev/null || true && \
    chown -R www:www /app

EXPOSE 8100

CMD ["/usr/bin/supervisord", "-n", "-c", "/etc/supervisor/supervisord.conf"]
