FROM alpine:3.12.1

ENV GLIBC_VERSION=2.28-r0
ENV JQ_VERSION=1.6-r1
ENV LITECOIN_DATA=/home/litecoin/.litecoin

WORKDIR /opt/litecoin

RUN wget -q -O /etc/apk/keys/sgerrand.rsa.pub https://alpine-pkgs.sgerrand.com/sgerrand.rsa.pub \
	&& wget https://github.com/sgerrand/alpine-pkg-glibc/releases/download/${GLIBC_VERSION}/glibc-${GLIBC_VERSION}.apk \
	&& wget https://github.com/sgerrand/alpine-pkg-glibc/releases/download/${GLIBC_VERSION}/glibc-bin-${GLIBC_VERSION}.apk

RUN apk update \
	&& apk --no-cache add ca-certificates gnupg bash su-exec \
	&& apk --no-cache add glibc-${GLIBC_VERSION}.apk \
	&& apk --no-cache add glibc-bin-${GLIBC_VERSION}.apk \
	&& apk --no-cache add jq=${JQ_VERSION}

# NOTE: The signing key expired on 4/26/22 and is not returned by keyservers.
COPY davidburkett38-key.pgp .
RUN gpg --no-tty --import davidburkett38-key.pgp

COPY version /version
RUN VERSION="$(sed 's/-.*//' /version)" && \
  wget "https://download.litecoin.org/litecoin-${VERSION}/linux/litecoin-${VERSION}-x86_64-linux-gnu.tar.gz" \
	&& wget "https://download.litecoin.org/litecoin-${VERSION}/SHA256SUMS.asc" \
	&& gpg --verify SHA256SUMS.asc \
	&& grep "litecoin-${VERSION}-x86_64-linux-gnu.tar.gz" SHA256SUMS.asc | sha256sum -c - \
	&& tar --strip=2 -xzf *.tar.gz -C /usr/local/bin \
	&& rm *.tar.gz SHA256SUMS.asc

RUN adduser -S litecoin
COPY ./scripts /scripts

EXPOSE 9332 9333 19332 19333 19443 19444
VOLUME ["/home/litecoin/.litecoin"]

ENTRYPOINT ["/scripts/entrypoint.sh"]
CMD ["litecoind"]
