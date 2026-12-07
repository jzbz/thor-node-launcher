FROM debian:12-slim AS installer

# install dependencies
RUN apt-get update && \
  apt-get -y install --no-install-recommends \
  ca-certificates=20* \
  git=1:2.39.* \
  gnupg=2.2.* \
  wget=1.21*


# import builder keys
WORKDIR /keys
RUN git init && \
  git remote add origin https://github.com/bitcoin-core/guix.sigs.git && \
  git fetch --depth 1 origin 4141b62baef2d8314f0e1a6d8006dcb110f15282 && \
  git checkout FETCH_HEAD && \
  for file in builder-keys/*; do gpg --import "$file"; done

# pull and verify binaries
# The release is pinned by checksum, not only by its builder (partly RSA) signatures or the HTTPS download:
# update it with the version file. See docs/RSA-2048-Advisory.md.
ENV BITCOIN_SHA256=864a06a5106e437a1b87b3c048cd7f14ee6140555262aae9d0e9e3b7bea87568
COPY version /version
WORKDIR /work
RUN VERSION="$(sed 's/-.*//' /version)" && \
  wget --progress=dot:giga "https://bitcoincore.org/bin/bitcoin-core-${VERSION}/bitcoin-${VERSION}-x86_64-linux-gnu.tar.gz" && \
  wget --progress=dot:giga "https://bitcoincore.org/bin/bitcoin-core-${VERSION}/SHA256SUMS" && \
  wget --progress=dot:giga "https://bitcoincore.org/bin/bitcoin-core-${VERSION}/SHA256SUMS.asc"
RUN VERSION="$(sed 's/-.*//' /version)" && \
  gpg --verify SHA256SUMS.asc SHA256SUMS && \
  grep "bitcoin-${VERSION}-x86_64-linux-gnu.tar.gz" SHA256SUMS | sha256sum -c && \
  echo "${BITCOIN_SHA256}  bitcoin-${VERSION}-x86_64-linux-gnu.tar.gz" | sha256sum -c && \
  mkdir bitcoin && \
  tar xzvf "bitcoin-${VERSION}-x86_64-linux-gnu.tar.gz" --strip-components=1 -C bitcoin

FROM debian:12-slim

COPY --from=installer /work/bitcoin/bin/* /usr/local/bin/
COPY --from=installer /work/bitcoin/share/* /usr/local/share/

# Installed, not copied from the installer stage: wget needs several shared libraries.
RUN apt-get update \
  && apt-get -y install --no-install-recommends ca-certificates=20* wget=1.21* jq=1.6* \
  && rm -rf /var/lib/apt/lists/*

COPY ./scripts /scripts

RUN useradd --create-home bitcoin
USER bitcoin

EXPOSE 8332 8333 18332 18333 18443 18444
VOLUME ["/home/bitcoin/.bitcoin"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["bitcoind"]
