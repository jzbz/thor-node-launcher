FROM ubuntu:noble

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install --yes --no-install-recommends \
    aria2=1.* \
    ca-certificates=20* \
    curl=8.* \
    jq=1.* \
    gpg=2.* \
    wget=1.* \
    && rm -rf /var/lib/apt/lists/*

# Pin the Corretto repository key (RSA-4096) by checksum rather than trusting the HTTPS fetch.
RUN wget --progress=dot:giga -O /tmp/corretto.key https://apt.corretto.aws/corretto.key && \
    echo "6db32832d82839d368181ae730df7d642b0bff161277f0ab6023359d347cca6b  /tmp/corretto.key" | sha256sum -c && \
    gpg --dearmor -o /usr/share/keyrings/corretto-keyring.gpg /tmp/corretto.key && \
    rm /tmp/corretto.key && \
    echo "deb [signed-by=/usr/share/keyrings/corretto-keyring.gpg] https://apt.corretto.aws stable main" > /etc/apt/sources.list.d/corretto.list && \
    apt-get update && apt-get install --yes --no-install-recommends \
    java-1.8.0-amazon-corretto-jdk=1:8.442.* \
    && rm -rf /var/lib/apt/lists/*

COPY *.conf /root/
COPY entrypoint.sh /usr/local/bin
COPY version /version
COPY tron-release.asc /root/tron-release.asc

WORKDIR /root

# java-tron release signing key (build@tron.network). The pinned fingerprint is
# the signing subkey published in the java-tron README (primary key
# 07B23298AEA4E006BD9A42DE785FB96D2C7C3CA5); it expires 2027-01-03, so refresh
# tron-release.asc, and the pin if the subkey changed, when bumping to a
# release signed after that. Verified with gpgv against a dearmored keyring
# (no keybox/agent state between layers).
ARG RELEASE_SIGNING_FINGERPRINT=1254F859D2B1BD9F66E7107DF859BCB44A28290B
RUN gpg --batch --show-keys --with-colons tron-release.asc > keys.txt && \
    [ "$(grep -c '^pub:' keys.txt)" = "1" ] && \
    grep -q "^fpr:::::::::${RELEASE_SIGNING_FINGERPRINT}:$" keys.txt && \
    gpg --batch --dearmor -o tron-release.gpg tron-release.asc && \
    rm keys.txt

ARG FULLNODE_SHA256=709423e8d14ccba391daeef7aa78bb5f41a1b69559cc867346beacbd6aae39c9
RUN VERSION=$(sed 's/-.*//' /version) && \
    BASE_URL="https://github.com/tronprotocol/java-tron/releases/download/GreatVoyage-v${VERSION}" && \
    wget --progress=dot:giga "${BASE_URL}/FullNode.jar" && \
    wget --progress=dot:giga "${BASE_URL}/FullNode.jar.sig" && \
    echo "${FULLNODE_SHA256}  FullNode.jar" | sha256sum -c - && \
    gpgv --keyring /root/tron-release.gpg FullNode.jar.sig FullNode.jar && \
    rm FullNode.jar.sig

CMD [ "entrypoint.sh" ]
