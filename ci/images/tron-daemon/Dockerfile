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

RUN wget --progress=dot:giga -O - https://apt.corretto.aws/corretto.key |\
    gpg --dearmor -o /usr/share/keyrings/corretto-keyring.gpg && \
    echo "deb [signed-by=/usr/share/keyrings/corretto-keyring.gpg] https://apt.corretto.aws stable main" > /etc/apt/sources.list.d/corretto.list && \
    apt-get update && apt-get install --yes --no-install-recommends \
    java-1.8.0-amazon-corretto-jdk=1:8.442.* \
    && rm -rf /var/lib/apt/lists/*

COPY *.conf /root/
COPY entrypoint.sh /usr/local/bin
COPY version /version

WORKDIR /root

RUN VERSION=$(sed 's/-.*//' /version) && \
    wget --progress=dot:giga "https://github.com/tronprotocol/java-tron/releases/download/GreatVoyage-v${VERSION}/FullNode.jar"

CMD [ "entrypoint.sh" ]
