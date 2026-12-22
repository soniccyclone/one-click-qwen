#!/bin/sh
# Build the GitHub Pages site into site/www. Fails loudly rather than publishing a partial site.
#   org/index.org          hand-written: a Home tab that includes the README, and a Plans tab
#   org/readme.inc         generated: ../README.org with its image paths made relative to the site
#   gen/plans-list.org     generated: one link per plans/*.org, newest first
#   org/plans/<name>.org   generated: each plan, with its theme and diagram paths pointed at this repo
# Adding a plan to plans/ is all it takes to get it on the site.
set -eu
cd "$(dirname "$0")"
SITE=$(pwd)
ROOT=$(cd .. && pwd)

rm -rf gen www org/plans
mkdir -p gen org/plans

# The README is included as is. Only its image paths change: in the repo they are
# relative to the repo root, on the site to site/org. Not named .org, so it is not
# published as a page of its own.
sed 's|\[\[file:site/org/|[[file:|g' "$ROOT/README.org" > org/readme.inc

esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

# Raw HTML, not org links: org rewrites relative links inside an #+INCLUDE'd file
# against the included file's directory, which would point these at gen/.
printf '#+begin_export html\n<ul class="plans">\n' > gen/plans-list.org
count=0
for plan in $(ls -r "$ROOT"/plans/*.org 2>/dev/null); do
  name=$(basename "$plan" .org)
  title=$(sed -n 's/^#+TITLE: *//p' "$plan" | head -1 | esc)
  date=$(sed -n 's/^#+DATE: *//p' "$plan" | head -1 | esc)
  [ -n "$title" ] || title=$name
  printf '<li><span class="date">%s</span><a href="plans/%s.html">%s</a></li>\n' "$date" "$name" "$title" >> gen/plans-list.org

  # Plans are written with the org-plan skill, whose theme and diagram renderer live
  # under ~/.claude. Point both at the copies in this repo so the build needs nothing else.
  {
    sed -e "s|^#+SETUPFILE: .*|#+SETUPFILE: $SITE/theme/bigblow.setup|" \
        -e "s|^#+INCLUDE: \"[^\"]*/diagrams/sequence.html\"|#+INCLUDE: \"$SITE/diagrams/sequence.html\"|" "$plan"
    printf '\n* Back to the site\n- [[../index.html][Home]]\n- [[../index.html#plans][All plans]]\n- [[https://github.com/soniccyclone/one-click-qwen/blob/master/plans/%s.org][Source file]]\n' "$name"
  } > "org/plans/$name.org"
  count=$((count + 1))
done
printf '</ul>\n#+end_export\n' >> gen/plans-list.org
[ "$count" -gt 0 ] || { echo "build: no plans found in $ROOT/plans" >&2; exit 1; }
if grep -n '~/\.claude\|/home/' org/plans/*.org | grep -v "$SITE" | grep -E 'SETUPFILE|INCLUDE'; then
  echo "build: a plan still points outside the repo (above)" >&2; exit 1
fi

# No personal init file: the build must behave the same here as in the publish action.
# htmlize comes from the default package directory in both places.
emacs --batch -l build.el > gen/build.log 2>&1 || { cat gen/build.log >&2; exit 1; }
if grep -iE '^(Error|Debugger entered|Symbol.s function definition is void)' gen/build.log; then
  echo "build: emacs reported an error above" >&2; exit 1
fi
test -f www/index.html || { echo "build: no index.html produced" >&2; exit 1; }
grep -qi 'under construction' www/index.html || { echo "build: README.org did not make it into the front page" >&2; exit 1; }
for src in $(grep -o 'src="[^"h][^"]*"' www/index.html | sed 's/src="//; s/"$//'); do
  test -f "www/$src" || { echo "build: front page image missing: $src" >&2; exit 1; }
done
echo "build: $(find www -name '*.html' | wc -l | tr -d ' ') pages in site/www ($count plans)"
