;;; org-roam-lbug-export.el --- Org export rules for the graph -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Semyon Sinchenko
;; SPDX-License-Identifier: WTFPL

;;; Commentary:

;; What Org export would drop from a buffer is left out of the graph
;; too: node bodies skip it, and links inside it are not graph edges.
;;
;; Exclusion follows Org's own rules:
;;  - `org-export--skip-p', the predicate export itself prunes with:
;;    COMMENT and :noexport: subtrees, select tags, comments and comment
;;    blocks, drawers, archived trees, tasks... honouring #+OPTIONS,
;;    #+EXCLUDE_TAGS/#+SELECT_TAGS and the org-export-with-* variables;
;;  - export blocks and snippets for other backends (#+begin_export latex,
;;    @@html:...@@), which every backend but their own drops;
;;  - Babel's :exports header (none: block and results, results: block),
;;    read without evaluating anything.

;;; Code:

(require 'ox)
(require 'ox-org)
(require 'ob-core)

(defcustom org-roam-lbug-export-backend 'org
  "Export backend whose options decide what is exported."
  :type 'symbol
  :group 'org-roam-lbug)

(defcustom org-roam-lbug-export-keep-blocks '("org")
  "Export block and snippet types kept in the graph, case-insensitive.
Blocks for other backends (latex, html, ...) are left out, as an export
to plain text or Org would leave them out."
  :type '(repeat string)
  :group 'org-roam-lbug)

(defun org-roam-lbug-export--babel (datum)
  "Babel :exports of the src block DATUM and the range of its results.
Return (EXPORTS . RESULTS-RANGE-OR-NIL), or nil.  Nothing is evaluated."
  (save-excursion
    (goto-char (org-element-begin datum))
    (when-let* ((info (ignore-errors (org-babel-get-src-block-info 'no-eval datum))))
      (cons (cdr (assq :exports (nth 2 info)))
            (when-let* ((pos (and (eq (org-element-type datum) 'src-block)
                                  (ignore-errors (org-babel-where-is-src-block-result)))))
              (goto-char pos)
              (let ((el (org-element-at-point)))
                (cons (org-element-begin el) (org-element-end el))))))))

(defun org-roam-lbug-export--keep-type-p (type)
  "Non-nil if export block or snippet TYPE is kept."
  (and type (member-ignore-case type org-roam-lbug-export-keep-blocks)))

(defun org-roam-lbug-export-excluded-ranges ()
  "Ranges (BEG . END) of the current Org buffer that export would drop."
  (org-with-wide-buffer
   (let* ((backend (org-export-get-backend org-roam-lbug-export-backend))
          (tree (org-element-parse-buffer))
          (info (org-combine-plists (org-export-get-environment backend)
                                    (list :back-end backend :parse-tree tree)))
          (selected (org-export--selected-trees tree info))
          (excluded (cl-mapcan (lambda (tag) (org-tags-expand tag t))
                               (plist-get info :exclude-tags)))
          (ranges nil))
     (cl-labels
         ((range (d) (push (cons (org-element-begin d) (org-element-end d)) ranges))
          (drop-p (d)
            (pcase (org-element-type d)
              ((or 'comment 'comment-block) t)
              ('export-block
               (not (org-roam-lbug-export--keep-type-p (org-element-property :type d))))
              ('export-snippet
               (not (org-roam-lbug-export--keep-type-p (org-element-property :back-end d))))
              ((or 'src-block 'inline-src-block)
               (when org-export-use-babel
                 (pcase (org-roam-lbug-export--babel d)
                   (`("none" . ,results)
                    (when results (push results ranges))
                    t)
                   (`("results" . ,_) t))))
              ((or 'table-row 'table-cell) nil)
              (_ (ignore-errors (org-export--skip-p d info selected excluded)))))
          (walk (d)
            (unless (stringp d)
              (if (and (not (eq (org-element-type d) 'org-data)) (drop-p d))
                  (range d)
                (mapc #'walk (org-element-contents d))))))
       ;; With a select tag, the text before the first headline goes too.
       (when selected
         (let ((first (car (org-element-contents tree))))
           (when (eq (org-element-type first) 'section)
             (range first))))
       (walk tree))
     (sort ranges (lambda (a b) (< (car a) (car b)))))))

(defun org-roam-lbug-export-excluded-p (pos ranges)
  "Non-nil if POS lies in one of RANGES."
  (cl-some (lambda (r) (and (>= pos (car r)) (< pos (cdr r)))) ranges))

(provide 'org-roam-lbug-export)
;;; org-roam-lbug-export.el ends here
