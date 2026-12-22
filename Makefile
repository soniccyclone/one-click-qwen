help:
	@echo "site   - build the GitHub Pages site into site/www"
	@echo "open   - build it and open it in the browser"
	@echo "clean  - remove built output"

site:
	sh site/build.sh

open: site
	xdg-open site/www/index.html

clean:
	rm -rf site/www site/gen site/org/plans site/org/readme.inc

.PHONY: help site open clean
