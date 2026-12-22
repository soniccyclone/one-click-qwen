# one-click-qwen: the oq command as a container image.
#
#   podman build -t oq .
#   podman run --rm oq wrapper > ~/.local/bin/oq && chmod +x ~/.local/bin/oq
#
# Stage 1 builds the single binary with SBCL. Stage 2 is a small runtime with the ssh client.

FROM docker.io/library/debian:trixie-slim AS build
RUN apt-get update \
 && apt-get install -y --no-install-recommends sbcl curl ca-certificates libssl-dev make openssh-client \
 && rm -rf /var/lib/apt/lists/*
# Dependencies come from one dated Quicklisp release, so every build resolves the same versions.
ARG QUICKLISP_DIST=2026-01-01
WORKDIR /build
RUN curl -fsSLo quicklisp.lisp https://beta.quicklisp.org/quicklisp.lisp \
 && sbcl --non-interactive --load quicklisp.lisp \
      --eval "(quicklisp-quickstart:install :path \"/opt/quicklisp/\" :dist-url \"http://beta.quicklisp.org/dist/quicklisp/${QUICKLISP_DIST}/distinfo.txt\")"
COPY one-click-qwen.asd /build/src/
COPY src /build/src/src
COPY tests /build/src/tests
COPY engines /build/src/engines
COPY pod /build/src/pod
COPY share /build/src/share
RUN cd /build/src \
 && sbcl --non-interactive --load /opt/quicklisp/setup.lisp \
      --eval '(push (truename ".") asdf:*central-registry*)' \
      --eval '(ql:quickload (list :one-click-qwen :one-click-qwen/tests) :silent t)' \
      --eval '(unless (fiveam:run! (quote oq/tests::oq)) (uiop:quit 1))' \
      --eval '(asdf:make :one-click-qwen)'

FROM docker.io/library/debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends openssh-client ca-certificates libssl3t64 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --create-home --uid 1000 oq \
 && mkdir -p /data && chown oq:oq /data
COPY --from=build /build/src/bin/oq /usr/local/bin/oq
COPY engines /opt/oq/engines
COPY pod /opt/oq/pod
COPY share /opt/oq/share
ENV OQ_DATA=/data OQ_SHARE=/opt/oq/ OQ_BIND=0.0.0.0
USER oq
VOLUME ["/data"]
EXPOSE 8004
ENTRYPOINT ["/usr/local/bin/oq"]
