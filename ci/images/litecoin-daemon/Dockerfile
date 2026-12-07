FROM alpine:3.12.1

ENV GLIBC_VERSION=2.28-r0
ENV JQ_VERSION=1.6-r1
ENV LITECOIN_DATA=/home/litecoin/.litecoin

WORKDIR /opt/litecoin

# The glibc packages are signed with an RSA-2048 key, which is vendored (not fetched) and
# backed by pinned package checksums. See docs/RSA-2048-Advisory.md.
COPY sgerrand.rsa.pub /etc/apk/keys/sgerrand.rsa.pub
RUN wget https://github.com/sgerrand/alpine-pkg-glibc/releases/download/${GLIBC_VERSION}/glibc-${GLIBC_VERSION}.apk \
	&& wget https://github.com/sgerrand/alpine-pkg-glibc/releases/download/${GLIBC_VERSION}/glibc-bin-${GLIBC_VERSION}.apk \
	&& echo "f0a00f56fdee9dc888bafec0bf8f54fb188e99b5346032251abb79ef9c99f079  glibc-${GLIBC_VERSION}.apk" | sha256sum -c - \
	&& echo "b9a0d8359b12a9768f6378156f160d40f8e432e78e0b2aabc9d0a81e216e7f49  glibc-bin-${GLIBC_VERSION}.apk" | sha256sum -c -

RUN apk update \
	&& apk --no-cache add ca-certificates gnupg bash su-exec \
	&& apk --no-cache add glibc-${GLIBC_VERSION}.apk \
	&& apk --no-cache add glibc-bin-${GLIBC_VERSION}.apk \
	&& apk --no-cache add jq=${JQ_VERSION}

# NOTE: The signing key expired on 4/26/22 and is not returned by keyservers.
COPY davidburkett38-key.pgp .
RUN gpg --no-tty --import davidburkett38-key.pgp

# The release is pinned by checksum, not only by its (RSA) signature or the HTTPS download:
# update it with the version file. See docs/RSA-2048-Advisory.md.
ENV LITECOIN_SHA256=43200c9f9d65ebc126ea5833ca9429e144c4b3273da6bb9f4e89fd7450ab1be9
COPY version /version
RUN VERSION="$(sed 's/-.*//' /version)" && \
  wget "https://download.litecoin.org/litecoin-${VERSION}/linux/litecoin-${VERSION}-x86_64-linux-gnu.tar.gz" \
	&& wget "https://download.litecoin.org/litecoin-${VERSION}/SHA256SUMS.asc" \
	&& gpg --verify SHA256SUMS.asc \
	&& grep "litecoin-${VERSION}-x86_64-linux-gnu.tar.gz" SHA256SUMS.asc | sha256sum -c - \
	&& echo "${LITECOIN_SHA256}  litecoin-${VERSION}-x86_64-linux-gnu.tar.gz" | sha256sum -c - \
	&& tar --strip=2 -xzf *.tar.gz -C /usr/local/bin \
	&& rm *.tar.gz SHA256SUMS.asc

RUN adduser -S litecoin
COPY ./scripts /scripts

EXPOSE 9332 9333 19332 19333 19443 19444
VOLUME ["/home/litecoin/.litecoin"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["litecoind"]
