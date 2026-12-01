;; -*- mode: eask; lexical-binding: t -*-

(package "org-roam-lbug"
         "0.1.0"
         "LadybugDB knowledge graph mirror of org-roam")

(website-url "https://github.com/SemyonSinchenko/org-roam-ladybug")
(keywords "outlines" "hypermedia" "tools")

(package-file "org-roam-lbug.el")
(files "org-roam-lbug*.el")

(script "test" "eask test ert test/*.el")

(source "gnu")
(source "nongnu")
(source "melpa")

(depends-on "emacs" "30.1")
(depends-on "org-roam" "2.3.0")

;; gptel is an optional integration: only `org-roam-lbug-gptel' needs it.
(development
 (depends-on "gptel"))

(setq network-security-level 'low)  ; see https://github.com/jcs090218/setup-emacs-windows/issues/156#issuecomment-932956432
