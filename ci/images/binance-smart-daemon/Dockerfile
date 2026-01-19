FROM debian:13-slim

COPY version /version
WORKDIR /home/bsc

RUN TAG="v$(sed 's/-.*//' /version)" && \
  apt-get update && \
  apt-get install -y --no-install-recommends ca-certificates=20250419 openssl=3.5.4-1~deb13u1 wget=1.25.0-2 unzip=6.0-29 && \
  rm -rf /var/lib/apt/lists/* && \
  useradd --create-home bsc && \
  wget --progress=dot:giga "https://github.com/bnb-chain/bsc/releases/download/$TAG/geth_linux" && \
  wget --progress=dot:giga "https://github.com/bnb-chain/bsc/releases/download/$TAG/mainnet.zip" && \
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
