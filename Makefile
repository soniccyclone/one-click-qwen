help:
	@echo "site   - build the GitHub Pages site into site/www"
	@echo "open   - build it and open it in the browser"
	@echo "test   - unit tests (needs sbcl and quicklisp)"
	@echo "oq     - build bin/oq"
	@echo "rehearsal - a whole session against stand-ins; rents nothing"
	@echo "image  - build the container image"
	@echo "clean  - remove built output"

site:
	sh site/build.sh

open: site
	xdg-open site/www/index.html

LISP = sbcl --non-interactive --eval '(push (truename ".") asdf:*central-registry*)'

test:
	$(LISP) --eval '(ql:quickload :one-click-qwen/tests :silent t)' --eval '(asdf:test-system :one-click-qwen)'

oq:
	$(LISP) --eval '(ql:quickload :one-click-qwen :silent t)' --eval '(asdf:make :one-click-qwen)'

rehearsal: oq
	sh tests/rehearsal.sh bin/oq

image:
	podman build -t ghcr.io/soniccyclone/one-click-qwen:latest .

clean:
	rm -rf site/www site/gen site/org/plans bin

.PHONY: help site open test oq rehearsal image clean
