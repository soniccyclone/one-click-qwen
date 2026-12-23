;;; build.el --- org-publish site/org -> site/www. Run via build.sh.  -*- lexical-binding: t -*-
(require 'package)
(package-initialize)
(require 'htmlize)                      ; fail here, loudly, if it is missing
(require 'ox-publish)
(setq org-publish-use-timestamps-flag nil
      org-html-htmlize-output-type 'css ; batch Emacs has no colour theme; the theme's CSS colours code
      org-html-validation-link nil
      org-export-with-broken-links 'mark)
(setq org-publish-project-alist
      '(("pages" :base-directory "./org" :base-extension "org" :recursive t
         :publishing-directory "./www" :publishing-function org-html-publish-to-html)
        ("site" :components ("pages"))))
(org-publish-all t)
