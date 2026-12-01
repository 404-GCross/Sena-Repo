FROM python:3.15-slim-trixie@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e

WORKDIR /app

RUN sed -i 's|http://deb.debian.org|https://deb.debian.org|g' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get -y upgrade \
    && apt-get install -y --no-install-recommends p7zip-full \
    && dpkg --compare-versions "$(dpkg-query -W -f='${Version}' libzstd1)" ge '1.5.7+dfsg-1+deb13u1' \
    && rm -rf /var/lib/apt/lists/*

# Install dependencies
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && python -m pip check \
    && python -m pip uninstall -y wheel setuptools pip

# Copy source
COPY . .

# Create volume mount points
RUN mkdir -p /games /data /steam_patch \
    && chmod 0755 /app/senacli.py \
    && ln -sf /app/senacli.py /usr/local/bin/senacli

EXPOSE 11451

ARG SENA_VERSION=0.1.0
ENV SENA_VERSION=$SENA_VERSION

ENV SENA_GAMES_PATH=/games
ENV SENA_DATA_PATH=/data
ENV SENA_PATCH_DIR=/steam_patch

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:11451/api/health')" || exit 1

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "11451", "--loop", "asyncio"]
