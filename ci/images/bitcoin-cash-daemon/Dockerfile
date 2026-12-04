FROM debian:13-slim AS installer

WORKDIR /work

RUN apt-get update \
  && apt-get -y install --no-install-recommends \
  'ca-certificates=20250419*' \
  'gnupg=2.4.7-21+deb13u*' \
  wget=1.25.0-2 \
  'jq=1.7.1-6+deb13u*' \
  'libatomic1=14.2.0-19*'

ENV BITCOIN_SHA256=23bbe9ff749136a9b832a2a59023ce76a5391322c1ea2f4f24b5b91f035081bc
COPY version /version

# trunk-ignore(hadolint/DL4006): sh does not support -o pipefail
RUN set -ex && \
  VERSION="$(sed 's/-.*//' /version)" && \
  BITCOIN_URL=https://github.com/bitcoin-cash-node/bitcoin-cash-node/releases/download/v$VERSION/bitcoin-cash-node-$VERSION-x86_64-linux-gnu.tar.gz && \
  wget -qO bitcoin.tar.gz "$BITCOIN_URL" && \
  sha256sum bitcoin.tar.gz && \
  echo "$BITCOIN_SHA256  bitcoin.tar.gz" | sha256sum -c - && \
  mkdir -p /work/bitcoin && \
  tar -xzvf bitcoin.tar.gz -C /work/bitcoin --strip-components=1 --exclude=*-qt


FROM debian:13-slim

COPY --from=installer /work/bitcoin/bin/* /usr/local/bin/
COPY --from=installer /work/bitcoin/lib/* /usr/local/lib/
COPY --from=installer /work/bitcoin/share/* /usr/local/share/

COPY --from=installer /usr/bin/wget /usr/local/bin/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libpsl.so.5  /lib/x86_64-linux-gnu/

COPY --from=installer /usr/bin/jq /usr/local/bin/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libjq.so.1 /usr/lib/x86_64-linux-gnu/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libonig.so.5 /usr/lib/x86_64-linux-gnu/

# bitcoind >= 29.2.0 links libatomic.so.1, which debian:13-slim does not ship.
COPY --from=installer /usr/lib/x86_64-linux-gnu/libatomic.so.1 /usr/lib/x86_64-linux-gnu/

# Fail the build if a binary cannot load its shared libraries.
RUN bitcoind -version && bitcoin-cli -version && jq --version

COPY ./scripts /scripts

RUN useradd --create-home bitcoin
USER bitcoin

EXPOSE 8332 8333 18332 18333 18443 18444
VOLUME ["/home/bitcoin/.bitcoin"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["bitcoind"]
