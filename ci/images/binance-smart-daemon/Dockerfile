FROM debian:13-slim

COPY version /version
WORKDIR /home/bsc

# Checksums of the v1.8.2 release assets as recorded by GitHub at upload.
# mainnet.zip has not changed since v1.7.7 and keeps that checksum.
ARG GETH_SHA256=3009f9580dcca1f88123f908d004de487f594b8c6b370830e473c17da0b8e6ee
ARG MAINNET_ZIP_SHA256=522cb9902437df2368008b28bebb6b5c35ec026bf2ec41af40117ff507f53fa7

RUN TAG="v$(sed 's/-.*//' /version)" && \
  apt-get update && \
  apt-get install -y --no-install-recommends ca-certificates=20* openssl=3.5.* wget=1.25* unzip=6.0* && \
  rm -rf /var/lib/apt/lists/* && \
  useradd --create-home bsc && \
  wget --progress=dot:giga "https://github.com/bnb-chain/bsc/releases/download/$TAG/geth_linux" && \
  wget --progress=dot:giga "https://github.com/bnb-chain/bsc/releases/download/$TAG/mainnet.zip" && \
  echo "${GETH_SHA256}  geth_linux" | sha256sum -c - && \
  echo "${MAINNET_ZIP_SHA256}  mainnet.zip" | sha256sum -c - && \
  unzip mainnet.zip && \
  mv mainnet config && \
  rm mainnet.zip && \
  sed -i '/\[Node\.LogConfig\]/,$ d' config/config.toml && \
  sed -i '/HTTPHost/c\HTTPHost = "0.0.0.0"' config/config.toml && \
  sed -i '/HTTPVirtualHosts/c\HTTPVirtualHosts = ["*"]' config/config.toml && \
  sed -i '/HTTPModules/c\HTTPModules = ["eth","net","engine","web3","miner","personal","txpool","debug"]' config/config.toml && \
  chmod +x geth_linux && \
  mv geth_linux /usr/local/bin/geth && \
  chown -R bsc:bsc /home/bsc

USER bsc

ENTRYPOINT ["geth", "--config", "/home/bsc/config/config.toml", "--datadir", "/home/bsc/data"]
