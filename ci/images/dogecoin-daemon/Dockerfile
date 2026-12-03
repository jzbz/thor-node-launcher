FROM debian:12-slim AS installer

WORKDIR /work

RUN apt-get update \
  && apt-get -y install --no-install-recommends \
  ca-certificates=20250419~deb12u2 \
  gnupg=2.2.40-1.1+deb12u2 \
  wget=1.21.3-1+deb12u1 \
  jq=1.6-2.1+deb12u3

COPY version /version
COPY patricklodder-key.asc /work/patricklodder-key.asc

# Dogecoin release signing key: Patrick Lodder, vendored from
# contrib/gitian-keys in the dogecoin repository and fingerprint-pinned.
ARG RELEASE_SIGNING_FINGERPRINT=DC6EF4A8BF9F1B1E4DE1EE522D3A345B98D0DC1F
# Verified with gpgv against a dearmored keyring (no keybox/agent state between layers).
RUN gpg --batch --show-keys --with-colons patricklodder-key.asc > keys.txt && \
  [ "$(grep -c '^pub:' keys.txt)" = "1" ] && \
  grep -q "^fpr:::::::::${RELEASE_SIGNING_FINGERPRINT}:$" keys.txt && \
  gpg --batch --dearmor -o release-key.gpg patricklodder-key.asc

# The release's signed SHA256SUMS must list the archive, and with this checksum.
ARG ARCHIVE_SHA256=4f227117b411a7c98622c970986e27bcfc3f547a72bef65e7d9e82989175d4f8
RUN VERSION="$(sed 's/-.*//' /version)" && \
  BASE_URL="https://github.com/dogecoin/dogecoin/releases/download/v${VERSION}" && \
  ARCHIVE="dogecoin-${VERSION}-x86_64-linux-gnu.tar.gz" && \
  wget --progress=dot:giga "${BASE_URL}/${ARCHIVE}" && \
  wget --progress=dot:giga "${BASE_URL}/SHA256SUMS.asc" && \
  gpgv --keyring /work/release-key.gpg --output SHA256SUMS SHA256SUMS.asc && \
  grep " ${ARCHIVE}$" SHA256SUMS | sha256sum -c - && \
  echo "${ARCHIVE_SHA256}  ${ARCHIVE}" | sha256sum -c - && \
  mkdir dogecoin && \
  tar xzvf "${ARCHIVE}" --strip-components=1 -C dogecoin

FROM debian:12-slim

COPY --from=installer /work/dogecoin/bin/* /usr/local/bin/
COPY --from=installer /work/dogecoin/lib/* /usr/local/lib/
COPY --from=installer /work/dogecoin/share/* /usr/local/share/

COPY --from=installer /usr/bin/wget /usr/local/bin/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libpsl.so.5  /lib/x86_64-linux-gnu/

COPY --from=installer /usr/bin/jq /usr/local/bin/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libjq.so.1 /usr/lib/x86_64-linux-gnu/
COPY --from=installer /usr/lib/x86_64-linux-gnu/libonig.so.5 /usr/lib/x86_64-linux-gnu

COPY ./scripts /scripts

RUN useradd --create-home dogecoin
USER dogecoin

EXPOSE 22555 22556 44555 44556 18332 18444
VOLUME ["/home/dogecoin/.dogecoin"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["dogecoind"]
