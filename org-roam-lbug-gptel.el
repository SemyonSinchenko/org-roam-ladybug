;;; org-roam-lbug-gptel.el --- gptel tools over the org-roam graph -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; Registers the `org-roam-lbug-tools' specs as gptel tools (category
;; "org-roam") and an `org-roam' preset bundling them with a system
;; message.  In a gptel buffer, start a prompt with @org-roam, or add
;; the tools via `gptel-menu'.
;;
;;   (with-eval-after-load 'gptel
;;     (require 'org-roam-lbug-gptel)
;;     (org-roam-lbug-gptel-register))

;;; Code:

(require 'gptel)
(require 'org-roam-lbug-tools)

(defcustom org-roam-lbug-gptel-category "org-roam"
  "Tool category of the graph tools in gptel."
  :type 'string
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-gptel-system-prompt
  "You answer questions using the user's personal knowledge base: org-roam notes \
mirrored into a graph database. Notes are mostly article summaries linked to hub notes \
(is_hub = true) that group them by topic.

Tools:
- roam_search: find notes by keywords. Start here for topical questions.
- roam_node: read a note's full text, its links and backlinks.
- roam_query: read-only Cypher for structure (counts, hubs, dates, paths, missing links).

Ground every claim in tool results and name the notes you used by title. If a query \
fails, read the error, fix the Cypher and retry. If a tool result contains a WARNING \
that the graph is out of sync, tell the user that the answer may be outdated."
  "System message of the `org-roam' gptel preset."
  :type 'string
  :group 'org-roam-lbug)

(defun org-roam-lbug-gptel--make (spec)
  "Register SPEC (see `org-roam-lbug-tools-specs') as a gptel tool."
  (gptel-make-tool :name (plist-get spec :name)
                   :function (plist-get spec :function)
                   :description (plist-get spec :description)
                   :args (plist-get spec :args)
                   :category org-roam-lbug-gptel-category
                   :include nil))

;;;###autoload
(defun org-roam-lbug-gptel-register ()
  "Register the graph tools with gptel and define the `org-roam' preset.
Call again after changing `org-roam-lbug-tools-allow-sync'."
  (interactive)
  (let ((tools (mapcar #'org-roam-lbug-gptel--make (org-roam-lbug-tools-specs))))
    (gptel-make-preset 'org-roam
      :description "Answer from my org-roam knowledge graph (LadybugDB)"
      :system org-roam-lbug-gptel-system-prompt
      :tools (mapcar #'gptel-tool-name tools))
    tools))

(provide 'org-roam-lbug-gptel)
;;; org-roam-lbug-gptel.el ends here
